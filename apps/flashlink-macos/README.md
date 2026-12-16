# FlashLink macOS 控制端

## 局域网试用

打开 `.artifacts/FlashLink.app`，允许访问本地网络，从设备列表点击「连接」。首次连接时，对照 Mac 和 Windows 上的验证码，在 Windows 批准。配对成功后，内置 Moonlight 会打开 `Desktop` 窗口。关闭播放器即可结束本次连接，再次点击「连接」可复用配对。

## 开发与打包

SwiftUI 和核心测试需要 macOS 13+ 与 Swift 5.9+。完整的 `.app` 随 Qt 构建环境确定最低系统版本。本机用 Homebrew Qt 6.12.1 生成的 Apple Silicon 构建要求 macOS 14.4+。

```sh
brew install qtbase qtdeclarative qtshadertools qtsvg qttools
swift run FlashLinkMacCoreTests
./package-app.sh
open .artifacts/FlashLink.app
```

`package-app.sh` 按需调用 `build-moonlight.sh`，从固定的 Moonlight Qt 提交构建播放器，校验预编译依赖的 SHA-256，并应用局域网适配补丁。下载和构建缓存位于 `.moonlight/`。应用和内置播放器使用本地 ad-hoc 签名。

Swift 经 TCP `B−8` 核对主机 TLS 证书并提交 `FLASHLINK_PAIR/1` 授权请求。Moonlight 使用相同 token 作为 GameStream 配对名的一部分，并核对 GameStream 主机证书的 SHA-256 指纹。客户端证书与配对记录保存在 `~/Library/Application Support/FlashLink/Moonlight/`，供配对与后续串流共用。

## 验收状态

本机验证已覆盖 UDP 发现、TLS 授权与指纹不匹配、内置播放器 GameStream 配对、认证后的 `Desktop` 启动请求，以及主机撤销后重新发起配对。真实 Windows 与 Mac 之间的画面、声音、键鼠和断线后的连接仍待验收。
