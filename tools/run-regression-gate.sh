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
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aroha-gate.XXXXXXXX")"
trap 'rm -rf "$tmp"' EXIT
export CLANG_MODULE_CACHE_PATH="$tmp/clang-modcache"
mkdir -p "$CLANG_MODULE_CACHE_PATH"

sdk_major() { xcrun --show-sdk-version | cut -d. -f1; }
os_major() { sw_vers -productVersion | cut -d. -f1; }

preinterp_sources() {
  if [[ -n "$player" ]]; then
    preinterp_worker="$player/Sources/ArohaPlugins/Video/PreInterpWorker.swift"
    preinterp_reg="$player/Tools/PreInterpRegression.swift"
  else
    preinterp_worker="plugin/aroha-video-plugin/PreInterpWorker.swift"
    preinterp_reg="plugin/aroha-video-plugin/PreInterpRegression.swift"
  fi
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
  xcrun swiftc -parse-as-library -O tools/glsl-to-coreml/Check.swift -o "$tmp/Check"
  xcrun clang -fobjc-arc -O2 -Wall -Wextra \
    -framework Foundation -framework QuartzCore -framework IOKit -lIOReport \
    tools/apple-gpu-wattmeter/sample.m -o "$tmp/sample"
  if command -v pkg-config >/dev/null 2>&1 && pkg-config --exists libavformat libavcodec libavutil; then
    # shellcheck disable=SC2046
    xcrun clang++ -std=c++17 -O3 -Wall -Wextra tools/anime-motion-scanner/survey.cpp \
      $(pkg-config --cflags --libs libavformat libavcodec libavutil) -o "$tmp/survey"
  else
    echo "SKIP: survey.cpp (no ffmpeg dev libs)"
  fi
  local sdk; sdk="$(sdk_major)"
  if (( sdk >= 26 )); then
    preinterp_sources
    xcrun swiftc -O "$preinterp_worker" "$preinterp_reg" -o "$tmp/check-preinterp"
  else
    echo "SKIP: PreInterpRegression compile (macOS SDK $sdk < 26)"
  fi
  echo "OK: ci gate passed"
}

run_hardware() {
  if [[ "$(uname -m)" != arm64 || "$(uname -s)" != Darwin ]]; then
    echo "FAIL: --hardware requires Apple Silicon macOS" >&2; exit 1
  fi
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
  local os sdk; os="$(os_major)"; sdk="$(sdk_major)"
  if (( os < 26 || sdk < 26 )); then
    echo "SKIP: PreInterpRegression (macOS $os / SDK $sdk < 26)"
  elif ! command -v ffmpeg >/dev/null 2>&1 || ! command -v ffprobe >/dev/null 2>&1; then
    echo "SKIP: PreInterpRegression (ffmpeg/ffprobe not on PATH)"
  else
    preinterp_sources
    [[ -x "$tmp/check-preinterp" ]] || xcrun swiftc -O "$preinterp_worker" "$preinterp_reg" -o "$tmp/check-preinterp"
    "$tmp/check-preinterp" < /dev/null
  fi
  echo "OK: hardware gate passed"
}

case "$mode" in
  ci) run_ci ;;
  hardware) run_hardware ;;
  all) run_ci; run_hardware ;;
esac
