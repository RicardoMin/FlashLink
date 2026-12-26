# Android 跨网首次配对与 7.1 音频回显

同一份带兼容桥的调试 APK 在旧协调端上自动选中旧桥，在新协调端和无桥主机上选中 QUIC。两组同为 ICE 直连，1308 字节音频往返 P95 分别为 **9.384 ms 和 1.085 ms**。去掉 Android 兼容桥后，直连和强制个人 TURN 也都能完成临时配对、建立新的已配对连接并接收撤销。

## 本机结果

Windows x64 Release 主机探针、Android 11 x86_64 专用模拟器（2 个虚拟 CPU、2 GB 内存）、调试 APK 和 Release 隧道库。HTTPS 协调端、STUN 和按需启动的个人 TURN 测试服务均在本机。各行是一次完整运行，时间单位为毫秒。

| APK | 协调端 | 实际路径与承载 | 音频字节 | 两次配对就绪 | 已配对就绪 | 音频 P95 | 控制 P95 | 撤销 |
| --- | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 带桥 | #186 | 直连旧桥 | 1308 | 3569 / 3569 | 506 | 9.384 | 9.003 | 未测 |
| 带桥 | 新 | 直连 QUIC | 1308 | 2449 / 3465 | 217 | 1.085 | 0.936 | 610 |
| 无桥 | 新 | 直连 QUIC | 1320 | 2455 / 3472 | 211 | 1.073 | 0.825 | 708 |
| 无桥 | 新 | 个人 TURN 上的 QUIC | 1400 | 2590 / 2586 | 333 | 1.540 | 1.021 | 407 |
| 无桥 | 新 | 直连 QUIC，更新主机后复测 | 1308 | 2457 / 2483 | 164 | 1.132 | 0.996 | 610 |

最后一行使用收紧恢复配对 HTTP 权限及名单读取失败处理后的探针。旧协调端组用同时支持两种承载的主机，其余组用无桥主机。协调端版本和主机配置有差异，数据仅用于核对实际选路和本机开销，无法单独归因于移除兼容桥。临时配对包含信令轮询等待，不能用音频回显的差距推断用户等待时间。

## 测量范围

- [测试脚本](../apps/android/test_quic_tunnel.py)启动空授权名单的主机，连续获取两枚新码。[Android 探针](../apps/android/src/androidTest/java/com/limelight/FlashLinkQuicTunnelTest.java)用正式签名流程建立临时通道。第一轮主机关闭配对，第二轮 Android 通过固定证书的授权侧车请求配对，主机探针将测试证书写入名单以模拟同意。配对就绪时间从调用 `openPairing` 到通道就绪，不含生成配对码、用户操作或批准时间。
- 两个临时会话都检查 HTTP 和 HTTPS 对应端口的 TCP 回显，并拒绝把临时路由交给播放器。QUIC 还检查临时通道没有 RTSP 监听，三个媒体和控制 UDP 端口均可绑定。退出临时通道后，客户端用全新的已配对签名会话建连。就绪时间从进入选路到隧道可用。
- 使用应用的 7.1 声道设置。每路依次发送 100 个合成 UDP 包，逐包等待并核对回显内容，视频 1100 字节，控制 80 字节，音频大小见表。P95 为模拟器时钟记录的第 95 个有序往返耗时。QUIC 各组均协商到分片能力，MTU 为 1200 字节，可用数据报为 1162 字节，双端三路收发计数均为 100，未记录丢包。强制个人 TURN 组未触发普通客户端 STUN 探测。
- QUIC 组还校验持续心跳、撤销后的连接状态与心跳失效。撤销列为探针通知主机撤销到客户端观察到撤销的耗时，包含控制脚本和轮询延迟。各组均先检查错误协调端证书指纹遭拒。
- 早期测试脚本曾在第二次授权时提前关闭控制连接，补了双方确认。旧服务场景原先误要求 #186 拒绝已支持的普通 ICE，已区分普通 ICE 与 7.1 能力。主机统一配对诊断事件名后，首次复测的脚本在回显和撤销通过后仍误报房间数量，现按统一事件名校验两个独立房间及各自的 QUIC 路径。表中仅计完整通过的运行。
- 本次没有跑 Sunshine 的 PIN 确认、实际 Opus 播放、桌面首帧、手机硬件或运营商网络。分片边界和乱序测试见[音频分片验证](wan-quic-audio.md)。

## 复测

在仓库根目录用 PowerShell 按[本地环境与探针构建步骤](wan-standalone-turn.md#复测)准备原生依赖、`$server`、`$probe` 和两个 `FLASHLINK_TEST_TURN_*` 环境变量。将测试地址设为本机可用的私有 IPv4。准备 Android 构建环境和可访问主机 ICE 候选的空白 x86_64 模拟器，使用实际的 adb 序列号。脚本安装并卸载测试应用，需要专用模拟器。

```powershell
$serial = "emulator-5574"
python -B apps/android/build.py --output target/android-lab --abi x86_64
python -B apps/android/build.py --output target/android-lab --abi x86_64 --no-legacy-bridge
$dual = @($serial, "target/android-lab", $server, $probe)
$solo = @($serial, "target/android-lab/no-legacy-bridge", $server, $probe)
python -B apps/android/test_quic_tunnel.py @dual --pair-code --ice --surround 1308 --check-live
python -B apps/android/test_quic_tunnel.py @solo --pair-code --ice --surround 1308 --check-live
python -B apps/android/test_quic_tunnel.py @solo --pair-code --ice --surround 1320 --check-live
python -B apps/android/test_quic_tunnel.py @solo --pair-code --turn $env:FLASHLINK_TEST_TURN_SERVER $env:FLASHLINK_TEST_TURN_IP --surround 1400 --check-live
```

旧协调端使用 [#186 的 3a99251](https://github.com/RicardoMin/FlashLink/commit/3a99251)。在该版本的独立源码目录执行 `cargo build --locked --manifest-path tools/wan-probe/server/Cargo.toml`，回到当前源码目录运行以下命令，替换旧版路径。

```powershell
cmake -S tools/wan-probe/native -B target/ice-compat -G "Visual Studio 17 2022" -A x64
cmake --build target/ice-compat --config Release --target wan_bridge --parallel 4
$old = $dual.Clone()
$old[2] = "<3a99251 源码目录>/tools/wan-probe/server/target/debug/wan-coordinator.exe"
python -B apps/android/test_quic_tunnel.py @old --pair-code --legacy-service target/ice-compat/Release/wan_bridge.exe --surround 1308
```
