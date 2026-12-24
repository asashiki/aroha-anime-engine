# Aroha 视频增强热插拔插件与跨平台 Apple 硬件加速层

本目录包含 [Aroha 播放器](https://github.com/asashiki/aroha) 的 Swift 画质模块和 Apple 平台渲染引擎。两层可分别移植，见[移植指南](../PORTING.md)。

**版本关系：** 播放器从自己的仓库编译 Swift 代码，并链接单独构建的 `Libmpv.xcframework`。引擎仓库合并补丁后，已经发布的 App 不会自动更新。自 [Aroha v2.0.8](https://github.com/asashiki/aroha/tree/v2.0.8)（`d5dba86`）起，官方发布已切换至本目录的 `aroha_sr.h` 单模型按需懒预热与自标定帧率路由版本，取代了 v2.0.7 使用的旧版双模型并发预热、固定帧率判断 `libmpv`；离线补帧代码、回归套件与四个预置模型也与本目录保持一致。播放器通过 `aroha/Tools/verify-release-engine.sh` 将发版基线硬钉死在 `engine_revision=a6a1ed5`（完整提交 `a6a1ed51d6bd0bbf616f81953991fd4c8c6a0130`）与对应的 `Libmpv` 二进制 SHA-256 哈希。

## 1. 上层：Aroha 热插拔 Swift 插件（[`aroha-video-plugin/`](aroha-video-plugin/)）

实时补帧与离线预处理分别走不同路径。离线处理和回归样例同步自 [Aroha v2.0.7](https://github.com/asashiki/aroha/tree/v2.0.7)（与 [v2.0.8](https://github.com/asashiki/aroha/tree/v2.0.8) 保持一致），包含 [@Carlorine 的 HEVC、切镜和节奏修复](https://github.com/asashiki/aroha/pull/21)及后续的时间戳修正。独立目录保留自己的界面布局。

- `QualityViews.swift` 提供画质、滤镜和补帧设置。调试面板显示滤镜帧率估算、音画偏差、迟帧和丢帧计数。滤镜帧率无法证明屏幕实际呈现的帧数。
- `QualityRecipes.swift` 和 `QualityPlugin.swift` 根据片源选择画质配方，按作品保存偏好。临时降档不会改写这些偏好。
- `PreInterpPlugin.swift` / `PreInterpStore.swift` / `PreInterpWorker.swift`：后台离线高精度 60fps 预补帧引擎，包含**切镜 `.random` 清记忆、暗场 5 帧前瞻切镜检测、换镜黑帧亮度守门员（`plausibleGroup`）**三道防线。
- `PreInterpRegression.swift`：独立可运行的回归自检套件（核验切镜防闪回、黑帧拦截与 48kHz 音频采样点 `[0, 0]` 零漂移）。

### 实时补帧与同步保护

“跟随屏幕”把屏幕刷新率作为上限。加速播放时，插件先将刷新率除以播放倍速，再判断低延迟双倍补帧是否适用。以 60 Hz 屏幕上的 24 fps 片源为例，常速优先选择 48 fps，1.5× 下双倍补帧需要每秒处理 72 帧，超出屏幕上限，因此使用原帧。4K、HDR 和已离线预补帧的片源跳过实时补帧。

插件每秒采样一次。连续两次出现单秒丢帧至少 3 帧、迟帧至少 4 帧或音画偏差超过 120 ms，就尝试降低一个档位。先减少补帧，再按需暂时关闭着色器。暂停、跳转和计数器重置会清除此前的采样基线。连续稳定 20 秒后先恢复一级，后续恢复等待逐步延长到 120 秒。关闭调试面板不影响这套保护。

## 2. 下层：跨 Apple 平台 ANE 推理核心与 `libmpv` 补丁（[`mpv-apple-engine/`](mpv-apple-engine/)）

- **`aroha_neural.h` & `aroha_sr.h`（零 `mpv` 依赖，同时支持 `macOS 14+` / `iOS 17+` / `tvOS 17+`）**：
  - 零拷贝 `CVPixelBuffer`（8-bit `NV12` / 10-bit `P010`，BT.601 & BT.709）Core ML ANE 二次元超分推理层；
  - 支持自动匹配任意 `<风格>_<宽>x<高>.mlmodelc` 与标准 16:9 `<风格>_<高>.mlmodelc` 模型；
  - **单模型按需懒预热（`aroha_sr_open`）**：取代旧版同时预热双模型的做法，仅在首次请求指定配方（`style=1` `M5` 或 `style=2` `ArtCNN`）时，在独立的 `QOS_CLASS_USER_INTERACTIVE` 串行队列上加载并执行 2 次预热推理以测得无 ANE 争抢的 `warm_ms`，避免并发争抢导致耗时虚高而误回退 GPU；同分辨率下切到另一配方再切回时复用已预热槽位（`slot[style-1]`），仅在分辨率变化时重建，并对非法 `style`、空 `src` / `pending` 指针做好边界防护；单帧推理超时 `60 ms` 自动跳过，连续超时 3 次禁用该槽位；
  - **内置设备自标定耗时探针（`aroha_neural_fits_fps` / `aroha_sr_ready_for_fps`）**：后台热身时自动实测当前设备的真实 ANE 单帧推理耗时，动态对比 `1000 / 目标帧率` 预算决定走 ANE 还是回退 GPU，天然适配从老款 M1、iPhone/iPad 到顶配 Mac 的算力差异。
- **`vf_vtinterp.m` & `patches/9001-aroha-vf-vtinterp.patch`**：
  - 苹果原生硬件实时补帧滤镜。修复 MKV `41/42 ms` 整数时间戳导致低延迟硬件 **0% 命中**的痛点（显式 `cadence=2` + 9 位小数 NTSC 时钟网格锁定，提速 3.1 倍）；内置 `0.67 ms` `16×16` 分块保微动静帧检测；识别精确跳转前的 `seek_preroll` 隐藏废帧直接跳过补帧（跳转响应快 10.9 倍）。
- **`patches/9002-aroha-reuse-artcnn.patch`**：
  - 解封全部 22 款内置静态着色器及 8-bit `NV12` / 10-bit `P010` 片源的**同一解码缓冲静帧零重算复用**，并将设备自标定 ANE 路由器接入 `vo_avfoundation`。

## 3. 集成前检查

从仓库根目录运行。第一条只依赖 Python 3 和 Git，检查独立源码与补丁内嵌的源码是否一致。其余测试需支持相应硬件的 Mac；离线测试还需要 FFmpeg 和 ffprobe。

```bash
python3 tools/check-integration.py
bash tools/ane-warmup/check.sh
swiftc -O plugin/aroha-video-plugin/{PreInterpWorker,PreInterpRegression}.swift -o /tmp/check-preinterp
/tmp/check-preinterp
```

也可以运行以下脚本。缺少所选模式的依赖时，脚本报错退出，不会把跳过的检查计为通过。

```bash
bash tools/run-regression-gate.sh --ci
bash tools/run-regression-gate.sh --hardware
bash tools/run-regression-gate.sh --all --player /path/to/aroha
```

- `--ci`：检查补丁、模型文件和 Python 语法，编译原生工具及离线补帧测试，不运行硬件推理。需要 macOS 26+ SDK、Python 3、pkg-config 和 FFmpeg 开发库。GitHub 的 macOS 15 ARM64 虚拟机使用 Xcode 26.3。
- `--hardware`：在运行 macOS 26 或更高版本的 Apple Silicon 真机上执行预热、模型精度与离线补帧回归。需要 macOS 26+ SDK、Python 3、NumPy（或 uv）、ffmpeg 和 ffprobe。耗时仅供观察，不作为跨设备的通过标准。
- `--all`：依次执行以上两组。加上可选的 `--player` 后会比对播放器仓库中的模型与离线补帧代码，并使用该仓库的补帧测试。检查发版二进制和实播仍需执行下方步骤。

提交到 main、向 main 提交 PR 以及每周一的默认任务只运行 `--ci`。要在自托管 Mac 上执行 `--all`，需先配置带 `self-hosted`、`macOS`、`ARM64` 标签的运行器，再手动选择 self-hosted，或将仓库变量 `ENABLE_SELF_HOSTED_ANE` 设为 `true` 开启每周真机运行。

播放器使用的构建链基于 [mpv-build 101582a](https://github.com/edde746/mpv-build/tree/101582ab6a0d162e57e8eac29dd00eadf42a18c3) 和 mpv 0.41.0。先应用基础 Apple 补丁，再按顺序应用本目录的 9001、9002。已使用旧版补丁的工作区需替换补丁并重新生成源树。在链接 Core ML 的目标中重建 libmpv 和 XCFramework，再构建 App。仅替换独立头文件不会更新已链接的库。

可按阶段传入下面的路径，检查实际打过补丁的源树、播放器仓库和挂载的安装包：

```bash
python3 tools/check-integration.py --mpv-source /path/to/patched-mpv \
  --player /path/to/aroha --app /Volumes/Aroha/Aroha.app
```

文件相同不能证明 App 链接了新库。`aroha`（`v2.0.8` 起）在打包流程 `Tools/package-release.sh` 与独立校验脚本 `Tools/verify-release-engine.sh` 中执行跨仓对齐与版本锁定检查（默认要求同级存在 `../aroha-anime-engine` 与 `../aroha-mpv-build`）：

```bash
# 在 aroha 仓库根目录运行，对已构建或已挂载的 Aroha.app 做发版引擎核验
bash Tools/verify-release-engine.sh /Volumes/Aroha/Aroha.app
```

`aroha/Tools/verify-release-engine.sh` 依次校验以下项目：

1. **引擎提交锁定**：核对 `../aroha-anime-engine` 中 `plugin/mpv-apple-engine`、`plugin/aroha-video-plugin/PreInterp{Worker,Regression}.swift`、`models/prebuilt` 与 `tools/check-integration.py` 相对 `engine_revision`（`v2.0.8` 锁定为 `a6a1ed51d6bd0bbf616f81953991fd4c8c6a0130`，即 `a6a1ed5`）无未同步差异。
2. **补丁与源树一致性**：逐字节比对 `9001-*.patch` / `9002-*.patch` 与 `../aroha-mpv-build/patches/mpv/pool/` 中的补丁，并调用 `tools/check-integration.py --player . --app "$app" --mpv-source ../aroha-mpv-build/dist/libmpv-v0.41.0` 核验源码、补丁树、离线补帧文件与 4 个 `.mlmodelc` 模型。
3. **`Libmpv` 二进制 SHA-256 锁定与缓存核对**：校验 `../aroha-mpv-build/dist/release/xcframework/Libmpv.xcframework/macos-arm64_x86_64/Libmpv.framework/Libmpv` 的 SHA-256 等于脚本中锁定的 `archive_sha`（`v2.0.8` 为 `7d84a58e7e6072a1663c939b44d50d81f19018ea6f5f91eccfb9b82fd2d743bd`），且与 Xcode Release 缓存产物 `.dd/Build/Products/Release/Libmpv.framework/Libmpv` 逐字节一致。
4. **Link Map 与可执行文件核对**：检查 `.dd/Build/Intermediates.noindex/Aroha.build/Release/Aroha.build/Aroha-arm64.map` 中同时包含来自上述已校验 `Libmpv` 的 `video_out_vo_avfoundation.m.o` 与 `video_filter_vf_vtinterp.m.o` 链接记录（对应 `vo_avfoundation.m.o` 和 `vf_vtinterp.m.o`），并确认待发布的 `Aroha.app/Contents/MacOS/Aroha` 与本次已校验的 Release 可执行文件一致。

### 跨仓升级与锁版本步骤

当本仓库更新补丁、模型或离线补帧代码并准备合入播放器发版时：

1. 先在本仓库跑通 `python3 tools/check-integration.py`、`bash tools/ane-warmup/check.sh` 与 `PreInterpRegression.swift` 回归测试并提交目标 revision。
2. 将更新后的 `9001`/`9002` 补丁同步到同级 `../aroha-mpv-build/patches/mpv/pool/`，重新生成 `mpv 0.41.0` 源树并重建 `Libmpv.xcframework`。
3. 如有模型或离线补帧改动，同步到 `aroha` 仓库的 `Resources/Neural/`、`Sources/ArohaPlugins/Video/PreInterpWorker.swift` 与 `Tools/PreInterpRegression.swift`。
4. 更新 `aroha/Tools/verify-release-engine.sh` 中的 `engine_revision` 与新编 `Libmpv` 的 `archive_sha`，重新构建 Release 并运行 `Tools/verify-release-engine.sh`（或 `Tools/package-release.sh`）。
5. 挂载安装包后，结合 `aroha/Tools/check-release-playback.py` 对隔离副本实播 720p 自动档、1080p 纯净放大并切换配方再切回，分别观察 `aroha-sr`、补帧模式和丢帧。预热期间短暂的 `pending` 与持续回退 `glsl` 需要分开记录。
