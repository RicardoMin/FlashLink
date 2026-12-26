# QUIC 隧道中的 7.1 声道音频

> 本文记录退役前的实现和测试。涉及旧桥的命令需要对应版本的源码，最后一个双协议版本可用 `f7e4fdc`。当前行为见[跨网升级说明](wan-quic-retirement.md)。

[主机编码器](../engines/host/src/audio.cpp)的高质量 7.1 模式使用 8 个独立 Opus 流。总码率 2,048,000 bit/s，每 5 ms 编码 1,280 字节。加上 12 字节 RTP 头和 16 字节块填充后，音频包为 1,308 字节。对应的 FEC 包还多 12 字节。在 QUIC MTU 1,200 的本机 ICE 测试中，单个 DATAGRAM 最多容纳 1,162 字节，除去路由标记只剩 1,161 字节。

## 协商和分片

- Android 先检查主机的 `pairedQuicAudioV1` 声明，建连后再检查实际协商的 TLS ALPN。双方都支持 `flashlink-wan/2-bound-3` 才能分片。它保留 `bound-2` 的 READY 格式和视频预算。旧端仍可协商 `bound-2` 或 `bound-1`。
- [隧道实现](../crates/wan-tunnel/src/audio.rs)只在音频 UDP 载荷加路由标记超过当前发送预算时拆包。每个方向分开计数。单包上限 1,400 字节，对应 [Moonlight 接收缓冲区](../engines/client-core/src/AudioStream.c)。每个分片包含标记 `0x82`、32 位序号、16 位原始长度、8 位片号，整数用网络字节序。片 0 固定带 1,024 字节，片 1 带剩余字节。
- 每条连接每个方向保留最近 16 个分片序号。第二片可以先到，重复包不延长时限。到达间隔达到 40 ms、内容冲突、长度异常或超出窗口的分片无法完成投递。两个分片之间仍优先发送控制包。完整的后续包无需等候前一个包，也不请求重传。统计按重组后的逻辑包计数。

## Windows x64 本地回放

[逐轮记录](wan-quic-audio.csv)前 12 条使用两端新版无桥构建。每种路径和声道组合独立建连三轮，每轮 5 秒。下表的延迟是各轮 P95 的中位数。

| 路径 | 声道 | 解码成功 | 音频回显 ms | 控制回显 ms |
| --- | --- | ---: | ---: | ---: |
| ICE 直连 | 5.1 | 3,000 / 3,000 | 0.884 | 0.746 |
| ICE 直连 | 7.1 | 3,000 / 3,000 | 0.900 | 0.699 |
| 强制本机 TURN | 5.1 | 3,000 / 3,000 | 1.127 | 0.971 |
| 强制本机 TURN | 7.1 | 3,000 / 3,000 | 1.076 | 1.011 |

每组还收到 1,500 个模拟 FEC 包和 1,500 个控制回包。7.1 会增加报文数，本机 TURN 上行报文计数的三轮中位数从 3,108 增至 5,275，包含控制和建连开销。小样本的延迟差异不足以判断哪种声道配置更快。

后 8 条分别只将主机或客户端换成 #188 的探针。每条路径每种声道运行 1 秒。刻意把 7.1 大包送进旧协议后，四轮均回收 0/200 个 Opus 包，同时控制回包各 100/100。四轮 5.1 均能解码 200/200。这是底层协议的反向测试，正常 Android 选路应提前避开不支持分片的 7.1 隧道。

[回放脚本](../tools/wan-probe/surround_probe.py)使用 PyAV 19.1.0 和 libopus，在 48 kHz 下以每声道 256 kbit/s 编码确定性噪声。客户端经真实签名 QUIC 隧道把测试包送到本机主机回显，逐字节检查返回值，再按原序解码并验证声道数、采样率和样本数。测试用等长填充模拟加密开销，每四个音频包添加两个等长校验流量包。未执行 GameStream 加解密或 FEC 恢复。计时从本地发送到收到完整回包，不含编解码、音频设备、并发视频负载或公网延迟，也未验证实机扬声器布局。

## 复测

在 PowerShell 中按 [Windows 独立构建步骤](wan-standalone-turn.md#复测)准备本机测试 IP、TURN、主机探针和协调端。使用带 libopus 的 PyAV，并将 Windows 控制端测试程序编译成 Release。

```powershell
$client = cargo test --locked --target $target --release -p flashlink-host --features no-legacy-bridge --bin flashlink-host --no-run --message-format=json |
    ForEach-Object { $_ | ConvertFrom-Json } |
    Where-Object { $_.reason -eq "compiler-artifact" -and $_.executable -and $_.profile.test } |
    Select-Object -ExpandProperty executable
$turn = $env:FLASHLINK_TEST_TURN_SERVER
$ip = $env:FLASHLINK_TEST_TURN_IP
python -B tools/wan-probe/surround_probe.py $client $server $probe $turn $ip --rounds 3 --seconds 5
```

旧端对照使用 #188 的 Release 无桥主机或控制端替换对应参数，另加 `--legacy-peer host` 或 `--legacy-peer client` 和 `--rounds 1 --seconds 1`。这两个选项只调整结果检查，不更换可执行文件。
