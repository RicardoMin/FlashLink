# FlashLink macOS 被控端（macOS 14.2+）

对应 Roadmap Issue：[#96](https://github.com/RicardoMin/FlashLink/issues/96)

## 架构概览

- **`crates/host-core`**：Windows 与 macOS 共享的纯 Rust 核心层（局域网 UDP 发现、双向 TLS 授权与控制通道、Sunshine 本机管理 API、`rustls` 证书固定、音频路由状态机、壁纸封面编码与协议、WAN P2P 信令协调与 `ui_protocol` NDJSON 协议）。
- **`crates/host-macos`**：macOS 14.2+ 平台适配层（Rust + Objective-C++ 原生桥接）：
  - `src/native/permissions.mm`：macOS 版本校验（>= 14.2）、屏幕录制 & 辅助功能 TCC 权限检测与申请、本机名称读取；
  - `src/native/desktop_session.mm`：锁屏 / 控制台状态监测（锁屏自动暂停，解锁自动恢复）；
  - `src/native/power.mm`：`IOPMAssertion` 防止远程主机空闲休眠；
  - `src/native/audio_hal.mm`：CoreAudio HAL 输出设备枚举、静音与断开音量恢复（对接 `host-core::audio_policy`）；
  - `src/process_guard.rs`：POSIX 进程组隔离（关闭时清理 Sunshine 和 `wan_bridge`）；
  - `src/ui_bridge.rs`：复用与 Windows 端一致的本机回环 NDJSON 协议，供 `apps/flashlink_host` 控制面板接入。

## 快速运行（阶段一 MVP）

1. 检查系统版本与 TCC 权限（屏幕录制 / 辅助功能）：
   ```sh
   cargo run -p flashlink-host-macos -- --check-permissions
   # 若缺少权限，可触发系统授权提示：
   cargo run -p flashlink-host-macos -- --request-permissions
   ```
2. 准备串流引擎（二选一）：
   - 从固定版本源码构建 Sunshine：`bash crates/host-macos/build-sunshine.sh`
   - 或直接指定已有 Sunshine：`cargo run -p flashlink-host-macos -- --sunshine /opt/homebrew/bin/sunshine`
3. （可选）编译 macOS 跨网 P2P 桥接组件（含 `libplum` UPnP/NAT-PMP 映射）：
   ```sh
   bash crates/host-macos/build-wan-bridge.sh
   ```
4. 启动 macOS 被控端并使用 Android 端发现配对连接：
   ```sh
   cargo run -p flashlink-host-macos
   ```
   终端中会打印局域网地址、端口与配对确认码，核对一致后输入 `y` 即可完成配对并进入桌面。

## 阶段一限制

- CLI 可以用 `q`、Ctrl+C 或 SIGTERM 正常退出。若串流引擎启动或运行失败，CLI 会打印原因并返回非零退出码。
- 现阶段使用的是固定版本的上游 Sunshine；基本配对、视频、系统声音和输入是第一阶段的验收项。此引擎不提供 FlashLink 扩展的 `active_sessions`，因而不会启用依赖活动会话归属的显示器切换和增强音频策略。
- 请保持 Mac 唤醒、屏幕解锁。当前只阻止空闲休眠；不支持防窥、合盖或无屏串流，也未提供面向用户的签名安装包。
