#!/bin/bash
# Lightweight CI (VM-safe) and Apple Silicon hardware regression gate.
set -euo pipefail

mode="ci"
player=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --ci) mode="ci"; shift ;;
    --hardware) mode="hardware"; shift ;;
    --all) mode="all"; shift ;;
    --player)
      [[ $# -ge 2 ]] || { echo "Missing value for --player" >&2; exit 2; }
      player="$(cd "$2" && pwd)"; shift 2 ;;
    -h|--help) echo "Usage: $0 [--ci|--hardware|--all] [--player <path>]"; exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done

cd "$(dirname "$0")/.."
fail() { echo "FAIL: $*" >&2; exit 1; }

# A VM can compile the VideoToolbox code with a new SDK on an older OS.
# A hardware run must also be able to execute it. Never count a skip as a pass.
if [[ "$mode" != ci ]]; then
  [[ "$(uname -s)" == Darwin && "$(uname -m)" == arm64 ]] || fail "hardware tests require Apple Silicon macOS"
  os="$(sw_vers -productVersion)"
  (( ${os%%.*} >= 26 )) || fail "PreInterpRegression requires macOS 26+ (found $os)"
  for tool in ffmpeg ffprobe; do
    command -v "$tool" >/dev/null || fail "PreInterpRegression requires $tool on PATH"
  done
fi
sdk="$(xcrun --sdk macosx --show-sdk-version)" || fail "macOS SDK not found"
(( ${sdk%%.*} >= 26 )) || fail "PreInterpRegression requires macOS SDK 26+ (found $sdk)"
SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
export SDKROOT
if [[ "$mode" != hardware ]]; then
  command -v pkg-config >/dev/null && pkg-config --exists libavformat libavcodec libavutil \
    || fail "survey.cpp requires pkg-config and FFmpeg development libraries"
fi

tmp="$(mktemp -d "${TMPDIR:-/tmp}/aroha-gate.XXXXXXXX")"
trap 'rm -rf "$tmp"' EXIT
export CLANG_MODULE_CACHE_PATH="$tmp/clang-modcache"
mkdir -p "$CLANG_MODULE_CACHE_PATH"

compile_preinterp() {
  local preinterp_worker preinterp_reg
  if [[ -n "$player" ]]; then
    preinterp_worker="$player/Sources/ArohaPlugins/Video/PreInterpWorker.swift"
    preinterp_reg="$player/Tools/PreInterpRegression.swift"
  else
    preinterp_worker="plugin/aroha-video-plugin/PreInterpWorker.swift"
    preinterp_reg="plugin/aroha-video-plugin/PreInterpRegression.swift"
  fi
  xcrun swiftc -O "$preinterp_worker" "$preinterp_reg" -o "$tmp/check-preinterp"
}

run_ci() {
  echo "==> [ci] integration parity"
  if [[ -n "$player" ]]; then
    python3 tools/check-integration.py --player "$player"
  else
    python3 tools/check-integration.py
  fi

  echo "==> [ci] prebuilt model sanity"
  for model in M5_720.mlmodelc M5_1080.mlmodelc ArtCNN_720.mlmodelc ArtCNN_1080.mlmodelc; do
    for rel in analytics/coremldata.bin coremldata.bin metadata.json model.mil weights/weight.bin; do
      [[ -s "models/prebuilt/$model/$rel" ]] || { echo "FAIL: missing or empty models/prebuilt/$model/$rel" >&2; exit 1; }
    done
  done
  echo "OK: 4 prebuilt .mlmodelc bundles present"

  echo "==> [ci] python syntax"
  python3 - "$tmp" <<'PY'
import pathlib, py_compile, sys
out = pathlib.Path(sys.argv[1]) / "pyc"
out.mkdir(exist_ok=True)
files = sorted(pathlib.Path("tools").rglob("*.py"))
for i, p in enumerate(files):
    py_compile.compile(str(p), cfile=str(out / f"{i}_{p.name}c"), doraise=True)
print(f"OK: compiled {len(files)} python files")
PY

  echo "==> [ci] native compile checks"
  xcrun clang -O2 -Wall -Wextra -Werror -fno-objc-arc -fblocks -mmacosx-version-min=15 \
    -framework Foundation -framework CoreML -framework CoreVideo \
    -Iplugin/mpv-apple-engine tools/ane-warmup/Warmup.m -o "$tmp/Warm"
  xcrun swiftc -target arm64-apple-macosx15.0 -parse-as-library -O tools/glsl-to-coreml/Check.swift -o "$tmp/Check"
  xcrun clang -fobjc-arc -O2 -Wall -Wextra \
    -framework Foundation -framework QuartzCore -framework IOKit -lIOReport \
    tools/apple-gpu-wattmeter/sample.m -o "$tmp/sample"
  # shellcheck disable=SC2046
  xcrun clang++ -std=c++17 -O3 -Wall -Wextra tools/anime-motion-scanner/survey.cpp \
    $(pkg-config --cflags --libs libavformat libavcodec libavutil) -o "$tmp/survey"
  compile_preinterp
  echo "OK: ci gate passed"
}

run_hardware() {
  echo "==> [hardware] ANE warm-up, slot reuse, and FPS routing"
  bash tools/ane-warmup/check.sh

  echo "==> [hardware] Core ML ANE compute plan and GLSL pixel accuracy"
  if python3 -c 'import numpy' >/dev/null 2>&1; then
    python3 tools/glsl-to-coreml/verify.py
  elif command -v uv >/dev/null 2>&1; then
    if uv run --offline --no-project --with numpy python3 -c 'import numpy' >/dev/null 2>&1; then
      uv run --offline --no-project --with numpy python3 tools/glsl-to-coreml/verify.py
    else
      uv run --no-project --with numpy python3 tools/glsl-to-coreml/verify.py
    fi
  else
    echo "FAIL: numpy not found; install numpy or uv to run tools/glsl-to-coreml/verify.py" >&2; exit 1
  fi

  echo "==> [hardware] PreInterpRegression"
  [[ -x "$tmp/check-preinterp" ]] || compile_preinterp
  "$tmp/check-preinterp" < /dev/null
  echo "OK: hardware gate passed"
}

case "$mode" in
  ci) run_ci ;;
  hardware) run_hardware ;;
  all) run_ci; run_hardware ;;
esac
