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

### 在 Xcode 预览设备页

构建原生库后，在 Xcode 选择 FlashLink 的 Debug 配置和 iOS 模拟器，打开 [DevicePreviews.swift](FlashLink/DevicePreviews.swift) 的 Canvas。可查看 iPhone 已配对、iPad 双栏、iPad 深色窄窗、首次连接和附近电脑。预览使用模拟设备和确认码，不读钥匙串、不访问网络。发现、配对、音视频和输入仍需真机验证。

## 添加和连接 Windows 电脑

1. 在 Windows 电脑上启动 FlashLink 被控端。两端接入彼此可访问的局域网。首次使用时允许 FlashLink 访问本地网络。
2. 点「添加电脑」或右上角的加号。「附近电脑」会查找同一局域网中支持 Bonjour 的 FlashLink 被控端。选择电脑，核对名称和地址。如果没有看到目标电脑，选「手动输入」，填写电脑的私网 IPv4 地址并点「查找电脑」。
3. 确认电脑名称和地址，点「配对并连接」。逐组核对两端显示的完整确认码，一致时在目标电脑上选择「允许连接」，不一致时取消。收到发现回复只表示找到候选电脑。
4. 下次在「我的设备」选择电脑，点「进入桌面」，也可点设备行右侧的播放按钮。宽窗口左侧选设备、右侧查看详情。窄窗或辅助功能大字号下使用单栏。
5. 电脑换 IP 后，从卡片的更多菜单选「使用新地址查找」，选择「已配对 · 地址已变化」的电脑或手动输入新 IP。同一电脑通过身份核验并首次上屏后，卡片才更新地址。若 Windows 撤销了授权，请先选「忘记这台电脑」，再重新配对。忘记可离线操作，只删除本机对应记录和私钥。Windows 上的授权项由电脑端管理。

### 附近电脑与手动输入

- 自动发现需要同时更新 Windows 被控端和 iOS 控制端。Windows 开启「本机被控」并启动引擎后，在专用网络的物理 Wi-Fi 或以太网接口上通过系统 DNS-SD 发布 `_flashlink._udp.local.`。服务名随机生成，不包含配对凭据。切换网络或关闭被控时撤销注册。不会自动修改网络类别或防火墙。
- 每次打开「附近电脑」或点「重新查找」，浏览器就绪后收集 2 秒的服务，最多检查 12 个候选、同时最多 4 个。只向原网卡直连私网内的 UDP 47980 发送 FlashLink 请求，不遍历网段。显示的是本轮回复并按主机指纹去重的电脑。选择前不会读取设备私钥或启动配对。
- 点「停止」、切换查找方式、关闭页面或进入后台会取消查找。页面从后台返回时重新查找。若拒绝本地网络权限，点「打开系统设置」允许访问后再试。
- 旧版 Windows 主机、系统禁用 mDNS 或路由器隔离 Bonjour 时，可手动输入地址。手动查找只向指定地址的 UDP 47980 发请求，支持 10.0.0.0/8、172.16.0.0/12 和 192.168.0.0/16。若单播也失败，请检查两端网络连通性、Wi-Fi 客户端隔离和 Windows 防火墙。

### 刷新设备

点「刷新」或在设备列表下拉，只检查已配对电脑保存的地址。相同 IP 共用一次单播查找，最多并行检查 4 个地址。刷新不扫描网段、不发起登录或配对，也不修改保存的地址。状态只反映本次检查，切到后台后清除。UDP 回复未经认证，连接时仍会核验证书和授权。

| 卡片状态 | 含义与操作 |
| --- | --- |
| 已配对 | 本机已保存配对，当前没有刷新结果。 |
| 已响应 | 回复中的主机指纹与保存的指纹一致，可尝试进入桌面。 |
| 未响应 | 本次没有收到有效回复。设备仍会保留，可直接尝试连接。 |
| 身份变化 | 回复与原电脑不匹配，暂停从旧地址连接。核对电脑后点「重新查找」。 |
| 无权限 | 打开系统设置，允许 FlashLink 访问本地网络后再刷新。 |

### 画质与声音

设备页的偏好适用于所有电脑，下次连接时发送给主机。当前请求 H.264，以下为目标参数。

| 串流画质 | 分辨率 | 帧率 | 码率 |
| --- | --- | --- | --- |
| 流畅 | 1280×720 | 30 fps | 5 Mbps |
| 均衡（默认） | 1920×1080 | 60 fps | 15 Mbps |
| 清晰 | 1920×1080 | 60 fps | 30 Mbps |

「电脑同时播放声音」默认开启，关闭后请求仅在 iPhone 或 iPad 播放。恢复已有桌面时，若电脑上还有其他活动串流，Windows 会沿用原来的电脑声音设置。串流面板的「仅本机静音」只控制当前移动端播放。

## 操作与恢复

点悬浮闪电打开串流控制，拖动可调整位置。面板可切换触控方式、调出系统键盘和快捷键栏、复位视图、静音、查看诊断或退出。设备页提供「操作指南」，退出后可展开「上次串流」查看统计与释放状态。

| 操作 | 直接触控 | 触控板 |
| --- | --- | --- |
| 单指点按 | 点击指尖对应的桌面位置 | 点击当前鼠标位置 |
| 单指滑动 | 优先使用 Windows 触摸，主机不支持时模拟鼠标左键拖动 | 相对移动光标，长按后拖动 |
| 右键 | 在目标处长按 | 双指轻点 |
| 双指平移 | 原比例时滚动，放大后平移画面 | 同左 |
| 双指捏合 | 围绕双指中心缩放 | 同左 |
| 三指轻点 | 打开或结束文字输入 | 同左 |
| 三指滑动 | 无拖动操作 | 按住左键拖动，任一手指抬起即松开 |

触控板模式下，点悬浮闪电可将指针速度调到 0.3× 至 6.0×，点回转箭头恢复 1.0×。设置保存在本机，作用于屏幕上的单指移动和三指拖动。外接指针不受影响。长按为 500 毫秒，三指轻点需从第一指按下到最后一指抬起不超过 300 毫秒。如果系统接管了三指手势，可从串流控制打开「输入文字」，或用单指长按拖动。

iPad 外接鼠标或触控板使用系统指针，独立于手指的「触控板」模式。当前映射移动、主键和副键、拖动及横纵滚动。只在前台活动窗口的画面内开始操作，黑边按下再进入画面不会触发点击。手指和指针不能同时控制光标。暂未映射中键和侧键。

### 外接键盘和本机输入法

外接键盘默认控制前台活动窗口里的 Windows 桌面。根据物理键位发送按下与松开，字符由 Windows 当前键盘布局决定。Ctrl 仍对应 Ctrl，⌥ 对应 Alt，⌘ 对应 Win。可从「串流控制」关闭「外接键盘控制电脑」，设置保存在本机。系统保留的组合键可能由 iOS 或 iPadOS 处理。

需要用本机输入法选字时，点「输入文字」或三指轻点。此时外接键盘也交由本机输入法处理，确认后的中文、英文和表情按文本发送。快捷键栏可发送 Ctrl、Alt、Shift、Win 组合键。点快捷键栏的收起按钮、画面上的「结束文字输入」或再次三指轻点可结束输入。打开控制面板、窗口失焦或等待重连时会释放按键并退出文字输入。

### 断线后恢复桌面

设备页发起的局域网会话在首次显示桌面后，若发生可恢复的网络中断，会保留当前电脑和本次画质、电脑声音设置，自动尝试原地址。断线期间遮住桌面并暂停操作。界面显示重连进度和剩余时间，可以点「退出串流」、按 Esc 或使用旁白退出手势返回设备页。

- 直连恢复窗口为 15 秒，包含播放器清理、重新验证、建流和等待首帧的时间。Rust 按 0.75、1.5、3、4 秒的间隔安排重试，后续间隔保持 4 秒。时间不足以再试一次时只等待到期。短暂恢复不会重置时限，连续稳定播放满 15 秒后再断线才获得新窗口。
- 每次重新读取保存的配对，核对主机证书、电脑身份与授权，申请新的桌面会话参数。重连不会主动发起配对。首次连接未显示桌面、正常退出、主机主动结束、身份变化、授权撤销或本机解码错误时不自动重试。
- 切到后台会取消查找和连接准备，暂停媒体和主动重试，后台时间计入恢复窗口。返回前台后，存活的会话等待新画面，已中断的会话按剩余时间继续。首次启动或未断线的前台恢复仍保留 25 秒画面等待上限。自动重连始终使用原截止时间。
- 超时后回设备页查看原因，点「进入桌面」可重新连接。自动重连不会更换地址，电脑换 IP 后需从「添加电脑」重新查找。当前没有跨网、自动换路、会话内防窥和画质调整。

## 代码边界

- [SwiftUI 入口](FlashLink/FlashLinkApp.swift) 协调[设备页](FlashLink/DeviceHome.swift)、[添加与配对](FlashLink/ConnectionSheets.swift)和[串流界面](FlashLink/StreamView.swift)。[设备状态检查](../../engines/apple-player/Sources/FlashLinkApplePlayer/AppleLANReachability.swift)只返回本轮结果，取消时丢弃未完成的检查。
- [Windows 服务发布](../../crates/host-windows/src/bonjour.rs)提供候选入口。[附近电脑](../../engines/apple-player/Sources/FlashLinkApplePlayer/AppleLANNearby.swift)通过 NWBrowser 浏览指定的 Bonjour 服务，在 UDP 连接就绪后检查地址、端口及[原网卡子网](../../engines/apple-player/Sources/FlashLinkApplePlayer/AppleLANLocalLink.swift)。[单播发现](../../engines/apple-player/Sources/FlashLinkApplePlayer/AppleLANDiscovery.swift)将带随机数的回复交给 Rust 解析。权限边界见 [Apple TN3179](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy)。
- [钥匙串适配](../../engines/apple-player/Sources/FlashLinkApplePlayer/AppleLANConnector.swift)为每台电脑独立生成客户端身份，把私钥材料和对应记录原子写入仅本机、解锁后可用的 Keychain 项。新配对需要用户主动发起。已配对连接不会自动替换凭据。列表仅查询属性。
- [Rust 入口](../../crates/client/src/lan_ffi.rs) 在后台线程调用与 Windows 共用的 [GameStream](../../crates/client/src/gamestream.rs) 和 [配对状态机](../../crates/client/src/pairing.rs)。授权提交后先保存，再做最终确认。重连核验固定主机证书、电脑 UUID 和授权状态，仅启动或恢复 Desktop。其他应用占用时返回忙碌。
- [播放器协调](../../engines/apple-player/Sources/FlashLinkApplePlayer/AppleLANPlayback.swift) 对设备页连接使用 `.direct` 和 `lan`。旧播放器完全停止后才按 Rust 返回的重试时间调度。整个会话保持同一请求，每次重连获取新的尝试编号，拒绝过期回调。仅提供启动参数的 `start` 入口仍使用 `.once`，不会重复使用一次性凭据。媒体管线见 [共享 Apple 播放器](../../engines/apple-player/README.md)。

## 验收记录

Rust 本机回环测试可在 Windows 上运行。它覆盖真实 TLS 连接、首次授权被拒、已配对后启动与恢复、身份不匹配、撤销和取消。它没有运行真实 Windows 串流引擎或 Apple 媒体栈。

```bash
cargo test --locked -p flashlink-client --features gamestream
```

每种机型分别记录版本、系统、网络、Windows 构建和测试时间。下表留待实测。报告中不要粘贴私钥、确认码、启动 JSON 或输入加密密钥。

| 验收场景 | iPhone | iPad |
| --- | --- | --- |
| 权限拒绝有说明，恢复后查找成功，错误 IP 可以取消或重试 | 待测 | 待测 |
| Windows 专用网络上自动显示电脑，公用网络不发布，关闭被控或切换网络后旧服务不再产生可连接结果 | 待测 | 待测 |
| 双网卡电脑去重、同名不同指纹分列，旧版主机和禁用 Bonjour 时仍可手动查找 | 待测 | 待测 |
| 查找中停止、切手动、退后台，旧结果不覆盖新列表，点选前没有配对请求 | 待测 | 待测 |
| 多设备刷新、超时、取消、原 IP 被其他电脑占用，卡片保留且不误连 | 待测 | 待测 |
| 设备选择、大字号及深色模式，旋转不重复连接，宽窗与窄窗布局适配 | 待测 | 待测 |
| 首次授权同码，拒绝不落盘，同意后杀进程再启动可点卡片连接 | 待测 | 待测 |
| 同一电脑换 IP 后首次上屏才更新，电脑撤销、离线忘记和重新配对 | 待测 | 待测 |
| 三档画质逐一重连，对照请求和实际画面，检查电脑同时发声、本机静音及多串流恢复 | 待测 | 待测 |
| 记录建流、解码、入队和实际首帧上屏耗时，连续播放 10 分钟，检查声音与丢帧 | 待测 | 待测 |
| 点击四角、拖动窗口、右键、滚动、捏合、复位、中文输入、Ctrl 组合键 | 待测 | 待测 |
| 两种模式三指轻点，三指拖动中途抬指或被系统打断，确认无误点和按键残留 | 待测 | 待测 |
| 调速后慢移与拖动，缩放前后比较，退出再进入检查速度保留，复位到 1.0× | 待测 | 待测 |
| 外接键盘 Ctrl+C、方向键、左右 Shift、同时按住多键，切菜单、切窗、重连后检查释放 | 待测 | 待测 |
| 文字输入时拼音选字、退格、表情和多行粘贴只发送一次，收起后恢复外接键盘偏好 | 待测 | 待测 |
| 外接鼠标和触控板移动、左右键、横纵滚动、黑边与缩放拖动，失焦后无卡键 | — | 待测 |
| 旋转、安全区、窗口缩放、切后台再恢复，手势与按键无残留 | 待测 | 待测 |
| 短时断网后恢复，验证静音、画质和地址保持，旧画面不可操作，新首帧后恢复输入 | 待测 | 待测 |
| 恢复中退出、撤销授权、切后台超过 15 秒，确认停止重试、无配对弹窗，可再次手动连接 | 待测 | 待测 |
| 恢复后短时间再次断网，剩余时限不重置。稳定播放 15 秒后再断网，获得完整时限 | 待测 | 待测 |
| 无视频、断网、启动时取消、主动退出，连续进出 10 次，播放器与回调计数归零 | 待测 | 待测 |
