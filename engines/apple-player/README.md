# FlashLink Apple 共享原生串流播放器（PR 1 · 最小播放器）

本目录实现 [Issue #147](https://github.com/RicardoMin/FlashLink/issues/147) 的共享 Apple 原生串流播放器 Swift Package（`FlashLinkApplePlayer`），面向 **iOS 16+、iPadOS 16+ 和 macOS 13+**，直接复用仓库内 [engines/client-core](../client-core/README.md) 及其配套 ENet 与单一头文件 `Limelight.h`，不向 Flutter 或 Rust 业务层传递每帧媒体数据。

## 模块边界（PR 1）

| 组件 | 职责 |
| --- | --- |
| `CFlashLinkClientCore` | 薄 C 桥接层：直接包含 `engines/client-core/src/Limelight.h`，将全局 C 回调（含可变参 `logMessage`）安全转发到单会话桥接状态，避免复制并漂移头文件 |
| `FlashLinkApplePlayer` | 共享核心：单活动会话门禁、尝试编号（`attemptId`）过滤、`LiInterruptConnection` / 串行 `LiStopConnection` 生命周期、Annex B 解析、VideoToolbox H.264/HEVC 硬解、呈现抽象（首版 `AVSampleBufferDisplayLayer`）、建流/解码/呈现三个时间点记录与失败分类 |
| `FlashLinkApplePlayerDemo` | 最小测试入口（macOS CLI + 可选预览窗口），支持 `--self-test` 离线 H.264 硬解与呈现自检，或传入已授权会话参数直连 Windows 主机 |
| `AppleStreamPlayerTestView` | 跨 iOS / iPadOS / macOS 的 SwiftUI 测试视图，供 Xcode 真机壳工程直接引用并验证首帧 |

> PR 1 专注构建、视频解码与呈现、以及严格生命周期约定；Opus 音频与触控/键鼠输入映射（PR 2）、前后台与中断压测（PR 3）、macOS 复用对比（PR 4）将按步骤迭代。

## 目标架构、依赖与许可矩阵

| 平台切片 | 架构 | 最低系统 | 加密后端（`client-core`） | 音频解码（PR 2） | 工具链要求 |
| --- | --- | --- | --- | --- | --- |
| iOS / iPadOS 真机 (`ios-arm64`) | `arm64` | iOS 16.0 | Mbed TLS 3.6.8（静态链接） | libopus 1.5.2（静态链接） | Xcode（`iphoneos` SDK）+ CMake |
| iOS / iPadOS 模拟器 (`ios-sim-*`) | `arm64`, `x86_64` | iOS 16.0 | Mbed TLS 3.6.8（静态链接） | libopus 1.5.2（静态链接） | Xcode（`iphonesimulator` SDK）+ CMake |
| macOS (`macos-*`) | `arm64`, `x86_64` | macOS 13.0 | Mbed TLS 3.6.8（推荐）或本地 OpenSSL（`--crypto openssl`） | libopus 1.5.2（或本地 Homebrew `opus`） | CommandLineTools 或 Xcode |

### 第三方依赖与许可

| 依赖 | 固定版本 / 来源 | 许可证 | 说明 |
| --- | --- | --- | --- |
| `engines/client-core` (`moonlight-common-c`) | 仓库内源码（见 [UPSTREAM.md](../client-core/UPSTREAM.md)） | GPL-3.0-only | 与 Android / Windows 播放器共用 |
| `engines/client-core/enet` | 配套固定提交（见 [UPSTREAM.md](../client-core/UPSTREAM.md)） | MIT | IPv6 与重传逻辑与核心绑定 |
| `engines/client-core/reedsolomon` | 随核心源码 | 见 `engines/client-core/reedsolomon/LICENSE` | 视频 FEC 纠错 |
| Mbed TLS | `3.6.8` (`82e69999f91126589a28b70dd75b69fbcabe2711`，与 `tools/win-player` 一致) | Apache-2.0 OR GPL-2.0-or-later | Apple 全平台推荐加密后端，构建产物自动收集 `mbedtls.txt` 至 `target/apple-player/prebuilt/licenses/` |
| OpenSSL（仅 macOS 本地开发可选） | Homebrew `openssl@3` / `openssl@4` | Apache-2.0 | 与 GPL-3.0-only 兼容；仅用于无 CMake 时的 macOS 本地快速迭代，不用于 iOS 发布 |
| libopus（PR 2 接入） | `v1.5.2`（与 `tools/win-player` 一致） | BSD-3-Clause | 静态编译接入 Opus 多声道解码 |

## 干净检出后的构建命令

### 1. 编译 `engines/client-core` 静态库（并运行 C 核心测试）

在仓库根目录执行：

```bash
# macOS 本机构建（自动检测 CMake+MbedTLS，若无 CMake 则使用直接 clang + 本地 OpenSSL / 离线 MbedTLS）
engines/apple-player/scripts/build-client-core.sh --target host --run-core-tests
```

在安装完整 Xcode 和 CMake 的 Mac 上，构建 iOS 真机、模拟器和 macOS 全部切片，并可选打包 XCFramework：

```bash
# 使用 Mbed TLS 3.6.8 构建 iOS 真机切片（支持通过 FLASHLINK_MBEDTLS_DIR 指定离线源码）
engines/apple-player/scripts/build-client-core.sh --target ios-arm64 --crypto mbedtls

# 构建全平台切片并打包 XCFramework（可选）
engines/apple-player/scripts/build-client-core.sh --target all-apple --crypto mbedtls --xcframework
```

构建产物位于 `target/apple-player/prebuilt/<target>/libflashlink-client-core-all.a`，对应许可文件位于 `target/apple-player/prebuilt/licenses/`。

### 2. 编译与测试 Swift Package（macOS）

```bash
cd engines/apple-player
swift test
```

### 3. 运行最小测试入口

#### 离线 H.264 硬解与呈现自检（无需 Windows 主机）

使用 VideoToolbox 在本地编码一串真实 H.264 关键帧与 P 帧（含分辨率变化），送入共享播放器管线验证 Annex B 解析、VideoToolbox 解码和 `AVSampleBufferDisplayLayer` 呈现时间点：

```bash
cd engines/apple-player
swift run FlashLinkApplePlayerDemo --self-test
```

#### 使用已授权会话参数连接 Windows 主机（局域网首帧验证）

当外部会话逻辑（或 `#146` / `#142`）已通过 `/launch` 或 `/resume` 获取 `rtspSessionUrl`、`rikey`、`rikeyid` 等参数时，可直接传入并观察建流、首帧解码、首帧呈现三个时间点与错误分类：

```bash
cd engines/apple-player
swift run FlashLinkApplePlayerDemo \
  --address 192.168.1.100 \
  --app-version 7.1.431.0 \
  --rtsp-url rtsp://192.168.1.100:48010 \
  --rikey 0123456789abcdef0123456789abcdef \
  --rikeyid 1 \
  --width 1920 --height 1080 --fps 60 --bitrate 20000 \
  --codec h264 \
  --attempt-id 1
```

可选参数：`--port-offset <n>`（桥接端口偏移）、`--window`（在 macOS 上弹出原生窗口实时显示画面）、`--timeout <seconds>`。

### 4. 在 iPhone / iPad 真机运行（Xcode）

1. 在装有 Xcode 与 CMake 的 Mac 上先构建真机静态库：
   ```bash
   engines/apple-player/scripts/build-client-core.sh --target ios-arm64 --crypto mbedtls
   ```
2. 新建或打开 iOS App 工程（iOS 16+），添加本地 Swift Package `engines/apple-player`。
3. 工程 Build Settings 中添加 `FLASHLINK_APPLE_CLIENT_CORE_LIB_DIR=<repo>/target/apple-player/prebuilt/ios-arm64`（或在构建出 `FlashLinkClientCore.xcframework` 后直接链接）。
4. 将根视图设为 `AppleStreamPlayerTestView()`，部署到 iPhone / iPad 真机并输入已授权会话参数点击「连接」。

## 首版呈现方案说明（`AVSampleBufferDisplayLayer` vs Metal）

PR 1 默认采用 `AVSampleBufferDisplayLayer`（通过 `AppleVideoPresenting` 协议抽象）：

- **优势**：直接承接 `CVPixelBuffer` 封装的 `CMSampleBuffer`（支持零额外着色器与系统原生合成、自动适配 HDR/色域管理与低实现成本），通过 `kCMSampleAttachmentKey_DisplayImmediately` 降低首帧与实时串流呈现延迟。
- **扩展点**：`AppleVideoPresenting` 仅依赖解码后的 `DecodedVideoFrame`（含 `CVPixelBuffer`、`formatGeneration`、尺寸与呈现时间戳），后续可在同一管线上插入 `MetalVideoPresenter`（`CVMetalTextureCache` + `MTKView`）并基于同一测试流对比呈现延迟、能耗、自定义缩放滤镜与覆盖层需求。
