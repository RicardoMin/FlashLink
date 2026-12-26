# Windows 跨网 QUIC 复测

Windows x64 的控制端和被控端使用同一台机器。两端均走原生 ICE 上的 QUIC。启用备用个人 TURN 时，3 次正常直连都没有请求 TURN。另 3 次直连完全静默，控制端在约 3.07 秒后发出新的签名请求，经本机临时 TURN 接通。没有配置备用中继时，静默测试按预期报直连失败。

## 并发媒体

[逐轮数据](wan-quic-windows.csv)中的 `media` 共有 12 次试验。下表的就绪时间是 3 次的中位数。回显时间先在每次试验内取 P95，再取 3 个 P95 的中位数。视频按完整一帧的最后一个分片返回计时。

| 场景 | 实际路径 | 隧道就绪 ms | 视频帧 P95 ms | Opus P95 ms | 控制 P95 ms | 成功分配 TURN 次数 |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| 直连 `direct` | ICE 直连 | 256 | 1.672 | 1.087 | 1.114 | 0 |
| 个人 TURN 备用 `backup` | ICE 直连 | 231 | 1.519 | 1.028 | 0.916 | 0 |
| 强制个人 TURN `relay` | 个人 TURN | 352 | 1.948 | 1.413 | 1.292 | 3 |
| 静默后换路 `silent_relay` | 个人 TURN | 3364 | 2.100 | 1.482 | 1.437 | 3 |

- [负载生成与校验](../tools/wan-probe/media_probe.py)并发发送 720p60 H.264、48 kHz 立体声 Opus 和 100 Hz 控制报文。每次 5 秒，第二轮逆序。累计 60 秒，46,740 个视频分片全部返回，解码成功 3,600 帧视频和 3,000 帧音频，收到 6,000 个控制回包。
- `ready_ms` 从调用[已配对入口](../crates/host-windows/src/client/wan_client/paired.rs)到隧道可用，包含定位、签名、候选收集、握手及可能的换路。静默后换路的 3 次 `direct_attempt_ms` 分别为 3060、3067、3073。`frame_p95_us`、`opus_p95_us`、`loaded_control_p95_us` 记录并发负载下的往返时间。其余 TCP、UDP P95 列来自并发负载前逐路的 100 次回显。
- [主机探针](../crates/host-core/examples/quic_probe.rs)运行真实的签名信令、授权管理和隧道，使用回显套接字代替 Sunshine。测试使用临时证书、本机 HTTPS 协调端、STUN 和个人 TURN，没有使用公共服务。解码在回显后进行。这里没有测量公网、跨 NAT 成功率、采集、播放器首帧或输入到显示的延迟。每条路线样本较少，普通直连的 3 次就绪时间为 256、686、252 ms，不能据此认定设备用中继会让直连更快。
- [早期双协议对照](wan-default-windows.md)使用未优化的客户端和顺序回显，不能与本次数据直接计算升级幅度。

## 配对、换路和旧协调端

另有 27 次功能验证，包含预期拒绝和不可用场景。CSV 的 `suite` 区分配对、已配对和并发媒体。`turn_requests` 包含计数代理收到的客户端上行数据，`allocations` 只统计成功的 Allocate 回应。空列表示该项没有采集。

| 验证 | 观察结果 |
| --- | --- |
| [首次配对](../crates/host-windows/src/client/wan_client/pair.rs)和恢复 | 直连和强制 TURN 都完成加密授权请求与证书核对。探针以写入临时授权记录模拟用户同意。配对码不能重用，临时通道没有 RTSP 或媒体 UDP 监听。恢复时 HTTP 被拒绝，HTTPS 路径可用。授权和恢复都先释放临时通道，再新建正式隧道验证 RTSP 和三路 UDP。配对行的 `ready_ms` 只计到临时通道就绪。 |
| 取消、撤销和损坏的授权名单 | 发出 offer 前取消后，原码仍能定位。新授权在收尾期间撤销时，客户端在 2 秒内识别撤销。名单损坏时不发码，配对中丢失名单则断开临时通道。已配对回显完成后撤销授权，客户端识别为撤销。 |
| 强制与备用个人 TURN | 强制时客户端专用 STUN 监听器未收到请求。备用直连成功、错误信令证书或已签名应答的证书不符时，没有发出 TURN 请求。错误 TURN 密码无法分配中继，也没有直连探测。IPv6 组用 `::1` 接入 TURN，出口仍是 IPv4。 |
| `v1.3.0` 协调端 | 旧注册记录仍存在时，新控制端明确提示缺少 QUIC 能力。新主机接入后撤回旧注册，随后定位返回 HTTP 404。首次配对不发码。 |
| `d54d766` 协调端（#188） | 此版本已有已配对 QUIC，但没有 QUIC 首次配对能力。仅复测发码，主机返回不可用。 |

## 在 Windows 上复测

在仓库根目录使用 PowerShell 7、Rust MSVC、Visual Studio 2022 C++ 工具、CMake 3.24 或更高版本、Git、OpenSSL 和 Python。本次使用 Python 3.13.7，只有并发媒体需要 PyAV 19.1.0。选择本机已绑定的私网 IPv4 地址，不能使用回环地址。以下命令在干净的终端中执行，Rust 和 CMake 的 MSVC 运行库均选静态链接。

```powershell
$target = "x86_64-pc-windows-msvc"
$ip = "<本机私网 IPv4>"
$ice = "target/wan-ice"
cmake -S tools/wan-probe/native -B $ice -G "Visual Studio 17 2022" -A x64 -DCMAKE_MSVC_RUNTIME_LIBRARY=MultiThreaded
cmake --build $ice --config Release --target ice_lab test_turn_server --parallel 4
cargo build --locked --manifest-path tools/wan-probe/server/Cargo.toml
$service = "tools/wan-probe/server/target/debug/wan-coordinator.exe"
$env:FLASHLINK_ICE_NATIVE_DIR = (Resolve-Path $ice).Path
$env:RUSTFLAGS = "-Ctarget-feature=+crt-static"
cargo build --locked --release --target $target -p flashlink-host-core --features native-ice --example quic_probe
$client = cargo test --locked --release --target $target -p flashlink-host --bin flashlink-host --features native-ice --no-run --message-format=json |
    ForEach-Object { $_ | ConvertFrom-Json } |
    Where-Object { $_.reason -eq "compiler-artifact" -and $_.profile.test -and $_.executable } |
    Select-Object -ExpandProperty executable
$endpoints = @("target/$target/release/examples/quic_probe.exe", "$ice/Release/test_turn_server.exe", $ip)
$paired = "tools/wan-probe/test_windows_quic.py"
$pair = "tools/wan-probe/test_windows_pair_quic.py"

python -B $paired $client $service @endpoints --rounds 1
python -B $paired $client $service @endpoints --rounds 1 --ipv6-turn --cases relay backup silent_relay badturn
python -B $pair $client $service @endpoints
python -m pip install av==19.1.0
python -B $paired $client $service @endpoints --rounds 3 --cases direct backup relay silent_relay --media-seconds 5
```

在 `v1.3.0` 和 `d54d766` 各自的独立源码目录中，用 `cargo build --locked --manifest-path tools/wan-probe/server/Cargo.toml` 构建旧服务。回到上述测试终端，将下面的变量指向各自的 `tools/wan-probe/server/target/debug/wan-coordinator.exe`。两个脚本都会自行启动和关闭本地服务。

```powershell
$v130 = "<v1.3.0 协调端可执行文件>"
$beforePair = "<d54d766 协调端可执行文件>"
python -B $paired $client $v130 @endpoints --rounds 1 --cases legacy_signal
python -B $pair $client $service @endpoints --legacy-service $v130 --cases legacy_signal
python -B $pair $client $service @endpoints --legacy-service $beforePair --cases legacy_signal
```
