# FlashLink iOS / iPadOS 控制端

[Issue #97](https://github.com/RicardoMin/FlashLink/issues/97) 的局域网开发版，面向 iPhone 与 iPad（iOS / iPadOS 16 起）。当前提供 Xcode 工程和测试入口，签名安装、首次授权成功、连续音视频和实际操作手感需要在两类真机上分别验证。

## 在 Apple Silicon Mac 构建

使用 Xcode 16 或更新版本、CMake 和 Rust。在仓库根目录先构建共享原生库，再打开 Xcode 工程。若以前生成过 XCFramework，更新代码后重新构建，确保包含新版 Rust LAN 接口。

```bash
rustup target add aarch64-apple-ios aarch64-apple-ios-sim
engines/apple-player/scripts/build-client-core.sh \
  --target macos-arm64 --target ios-arm64 --target ios-sim-arm64 \
  --crypto mbedtls --xcframework --run-core-tests
swift test --package-path engines/apple-player
xcodebuild build -project apps/ios/FlashLink.xcodeproj -scheme FlashLink \
  -configuration Debug -destination 'generic/platform=iOS Simulator' \
  ARCHS=arm64 CODE_SIGNING_ALLOWED=NO
xcodebuild build -project apps/ios/FlashLink.xcodeproj -scheme FlashLink \
  -configuration Release -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO
```

以上两次 xcodebuild 只验证编译链接。真机安装时打开 [FlashLink.xcodeproj](FlashLink.xcodeproj)，选中 FlashLink target，在 Signing & Capabilities 中选择团队并配置可用的 Bundle ID，选择设备后运行。工程默认使用 `io.github.ricardomin.flashlink`，没有写入团队、证书或描述文件。更换应用标识可能使测试设备无法读取原有钥匙串项目。正式分发前还需准备无透明通道的商店图标、签名和 TestFlight 配置。

## 连接 Windows

1. 在 Windows 电脑上启动 FlashLink 被控端。两端接入彼此可访问的局域网。首次使用时允许 FlashLink 访问本地网络。
2. 输入电脑的私网 IPv4 地址并点「查找电脑」。目前只向指定地址的 UDP 47980 端口发送单播请求，支持 10/8、172.16/12 和 192.168/16。排查连接时同时检查 Wi-Fi 客户端隔离和 Windows 防火墙。
3. 确认电脑名称和地址，点「配对并连接」。逐组核对两端显示的完整确认码，在目标电脑上选择「允许连接」。代码不一致时取消。收到发现回复只表示找到候选电脑。
4. 再次打开时点已配对电脑即可连接。地址变化后手动查找新地址，首次成功上屏后更新对应卡片。授权被撤销时停止连接。重新授权需要显式忘记并配对。忘记会删除本机该电脑的配对和私钥，Windows 上的授权项由电脑端管理。
5. 点悬浮闪电打开串流控制，拖动可调整位置。可切换触控方式、调出系统键盘和快捷键栏、复位画面、仅将本机静音、查看诊断或退出。

| 操作 | 直接触控 | 触控板 |
| --- | --- | --- |
| 单指点按 | 点击指尖对应的桌面位置 | 点击当前鼠标位置 |
| 单指滑动 | 优先使用 Windows 触摸，主机不支持时模拟鼠标左键拖动 | 相对移动光标，长按后拖动 |
| 右键 | 在目标处长按 | 双指轻点 |
| 双指平移 | 原比例时滚动，放大后平移画面 | 同左 |
| 双指捏合 | 围绕双指中心缩放 | 同左 |

默认向主机申请 H.264、1920×1080、60 fps、15 Mbps，保留电脑本地音频并在移动端播放。此版本只处理一次局域网会话。断流后回到设备页，点卡片重新协商。自动发现、跨网、自动换路、会话内防窥与画质调整仍待接入。

## 代码边界

- [SwiftUI 入口](FlashLink/FlashLinkApp.swift) 与 [串流界面](FlashLink/StreamView.swift) 管理设备卡片、窗口尺寸与前后台。紧凑窗口单栏，宽窗口并排展示设备与连接详情。
- [单播发现](../../engines/apple-player/Sources/FlashLinkApplePlayer/AppleLANDiscovery.swift) 将带随机数的回复交给 Rust 解析。[钥匙串适配](../../engines/apple-player/Sources/FlashLinkApplePlayer/AppleLANConnector.swift) 为每台电脑独立生成客户端身份，把私钥材料和对应记录原子写入仅本机、解锁后可用的 Keychain 项。新配对需要用户主动发起。已配对连接不会自动替换凭据。列表仅查询属性。
- [Rust 入口](../../crates/client/src/lan_ffi.rs) 在后台线程调用与 Windows 共用的 [GameStream](../../crates/client/src/gamestream.rs) 和 [配对状态机](../../crates/client/src/pairing.rs)。授权提交后先保存，再做最终确认。重连核验固定主机证书、电脑 UUID 和授权状态，仅启动或恢复 Desktop。其他应用占用时返回忙碌。
- [播放器协调](../../engines/apple-player/Sources/FlashLinkApplePlayer/AppleLANPlayback.swift) 从准备到退出共用同一请求和尝试编号。一次性会话使用 `.once` 和 `lan`，每次重新申请串流参数。上屏后才开放输入。切后台时暂停媒体，恢复时等待新画面。播放器清理完成后释放会话。媒体管线见 [共享 Apple 播放器](../../engines/apple-player/README.md)。

## 验收记录

Rust 本机回环测试可在 Windows 上运行。它覆盖真实 TLS 连接、首次授权被拒、已配对后启动与恢复、身份不匹配、撤销和取消。它没有运行真实 Windows 串流引擎或 Apple 媒体栈。

```bash
cargo test --locked -p flashlink-client --features gamestream
```

每种机型分别记录版本、系统、网络、Windows 构建和测试时间。下表留待实测。报告中不要粘贴私钥、确认码、启动 JSON 或输入加密密钥。

| 验收场景 | iPhone | iPad |
| --- | --- | --- |
| 权限拒绝有说明，恢复后查找成功，错误 IP 可以取消或重试 | 待测 | 待测 |
| 首次授权同码，拒绝不落盘，同意后杀进程再启动可点卡片连接 | 待测 | 待测 |
| 电脑撤销、地址被其他电脑占用、离线忘记和重新配对 | 待测 | 待测 |
| 记录建流、解码、入队和实际首帧上屏耗时，连续播放 10 分钟，检查声音与丢帧 | 待测 | 待测 |
| 点击四角、拖动窗口、右键、滚动、捏合、复位、中文输入、Ctrl 组合键 | 待测 | 待测 |
| 旋转、安全区、窗口缩放、切后台再恢复，手势与按键无残留 | 待测 | 待测 |
| 无视频、断网、启动时取消、主动退出，连续进出 10 次，播放器与回调计数归零 | 待测 | 待测 |
