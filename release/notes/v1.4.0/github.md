## FlashLink v1.4.0

这次更新让 Android 手机和平板可以直接跨网配对 Windows 电脑。Windows 控制台和 Android 设备页也换了新布局，两端共用的连接核心统一了选路、授权和断线恢复流程。

**请把控制端和被控端都更新到最新版。** 使用自建信令的用户请同步更新协调端，并确保两端选择同一台服务器。

### Android 首次跨网配对

1. 在 Windows「本机被控」开启「允许其他设备连接本机」，点「生成配对码」。
2. 在 Android「我的设备」点「使用跨网配对码」。点输入格唤起系统键盘，或直接粘贴 8 位配对码。配对码仅用一次，2 分钟内有效。
3. 核对两端显示的完整确认码，一致后在电脑上点「允许连接」。下次直接点已配对的电脑即可。

配对前可以导入自建信令的 `client.json`。授权前失败可在当前页重新输入，已保存的配对无需重复授权。

### Windows

- 「本机被控」自动使用本机主屏壁纸，分别显示本机服务连接状态和当前串流状态。局域网地址、跨网配对、防窥开关一页可见，重启和停止引擎移入「…」菜单。
- 「远程桌面」优先展示同网在线的已配对电脑。「已授权设备」保留设备 ID，撤销授权前可再次核对。主题色在「设置」的「外观」中修改。
- 串流时展开「连接诊断」，可以查看实际连接路径、首次连接或重连后的首帧耗时。首帧耗时衡量进入桌面的等待时间。
- 修复本机服务断开后仍显示旧配对码和授权请求的问题，改进信令异常提示和部分 H.264 视频壁纸的动态封面生成。

### Android

- 虚拟键盘的 Ctrl、Shift、Alt、Win 和 Fn 默认按住生效，松手释放。键盘设置中可开启「单手组合键」，恢复轻点组合、双击锁定。
- 「我的设备」简化了设备卡片，地址移至详情。已配对电脑即使在局域网显示离线，仍可点卡片尝试跨网连接。
- 手动查找 IP 时可以取消，减少重复连接、定时刷新造成的列表闪动和封面加载开销。
- 改善高刷新率设备的帧节奏、触控板点击响应、短时音频积压和弱网下的码率恢复。保留原有横屏串流操控面板。

### 连接与恢复

- Windows 和 Android 的跨网隧道统一使用 QUIC，支持 ICE 直连和可选的个人 TURN 中继。官方信令协助建立连接，不转发串流画面、音频或操作。
- 断线后，跨网隧道最多自动重连 65 秒，局域网或指定地址直连最多 15 秒。同一局域网内仍可离线直连。

### 下载

| 设备 | 选择附件 |
| --- | --- |
| Windows 10 / 11 x64 安装版 | [FlashLink-Windows-x64.exe](https://github.com/RicardoMin/FlashLink/releases/download/v1.4.0/FlashLink-Windows-x64.exe) |
| Windows 10 / 11 x64 便携版 | [FlashLink-Windows-x64.zip](https://github.com/RicardoMin/FlashLink/releases/download/v1.4.0/FlashLink-Windows-x64.zip)，完整解压后运行 `FlashLink.exe` |
| Android 7.0 及以上 arm64 | [FlashLink-Android-arm64.apk](https://github.com/RicardoMin/FlashLink/releases/download/v1.4.0/FlashLink-Android-arm64.apk) |
| Linux x64 自建服务端（可选） | [FlashLink-Server-linux-x64.tar.gz](https://github.com/RicardoMin/FlashLink/releases/download/v1.4.0/FlashLink-Server-linux-x64.tar.gz) |

Windows 构建 331 恢复了「本机被控」页的无边渐变壁纸，收紧页头高度，保留壁纸上下画面。Android 构建 332 更新了虚拟键盘的组合键操作。两端都可在应用内检查更新。`flashlink-update.json` 无需手动下载。

[使用说明](https://github.com/RicardoMin/FlashLink/blob/v1.4.0/docs/usage.md) · [自建服务器](https://github.com/RicardoMin/FlashLink/blob/v1.4.0/tools/wan-probe/README.md) · [与 v1.3.0 比较](https://github.com/RicardoMin/FlashLink/compare/v1.3.0...v1.4.0)
