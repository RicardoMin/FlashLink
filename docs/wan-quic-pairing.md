# 一次性配对码的 QUIC 临时通道

> 本文记录退役前的实现和测试。涉及旧桥的命令需要对应版本的源码，最后一个双协议版本可用 `f7e4fdc`。当前行为见[跨网升级说明](wan-quic-retirement.md)。

Windows 主机与 Windows 或 Android 控制端可以用一次性配对码建立临时 QUIC 通道。仍需在被控端完成授权。控制端保存并验证配对记录后，关闭临时通道，再凭正式身份发起新会话。用户已配置的局域网直连、个人中继和兼容模式继续生效。协调端只传递签名消息，不接收媒体。

## 什么时候走 QUIC

| 条件 | 首次配对和恢复授权 |
| --- | --- |
| 双方具备原生 ICE，协调端支持 `pair-quic-v1`，选择自动 | 优先 QUIC 直连。未强制中继时不向 TURN 申请地址。 |
| 用户选择始终使用个人中继 | 只向用户指定的服务申请分配。提议中只有签名中继候选，不发送普通直连候选。 |
| 旧主机、旧协调端、旧客户端或用户指定兼容模式 | 两侧都有兼容桥时保留原有的普通 SDP 配对。 |
| 无桥主机连接到旧协调端 | 不公布不可用的配对码。可升级自建协调端或先通过局域网配对。已有配对仍可用该服务支持的签名 QUIC 能力。 |
| 客户端或主机缺桥且无共同配对方式 | 停止配对，提示检查版本与设置。 |

一次提议会占用配对码。服务可重投同一份提议用于应对丢包，不能替换为另一条线路或新的客户端。即使已配置备用个人 TURN，配对期间也不使用正式串流的第二次签名换路。直连确实不可用时，可以选择强制个人中继后获取新码。认证、证书、签名、授权或绑定出错时立即结束，不能回退。

## 临时授权如何隔离

1. **登记**。主机生成八位临时码，独立查询协调端能力。首次使用时允许尚未创建的授权名单。名单损坏或无权读取时停止发码并终止临时授权。旧服务继续收到原有 `pair-open`。新服务从签名载荷的 `quic=dual` 或 `quic=only` 读取支持范围，并固定该码的端口、代次和传输策略。过期或被替换的异步回调不能发布新码。
2. **查找**。客户端使用 `pair-locate` 获取主机标识、证书、端口和能力。核对证书与指纹。仅当 `pairQuicV1`、`clientTurnSupported` 和 `relaySupported` 都为布尔真时可选 QUIC。`pairQuicOnlyV1` 为真时禁止使用兼容桥。
3. **绑定**。`pair-offer` 的数据由规范化的配对码、换行、`pair-quic-v1`、换行和 ICE 提议组成。`pair-answer` 的数据以 `pair-quic-v1` 和换行开头，随后是对应路径的 ICE 应答。应答绑定整份提议数据的摘要和主机端口。双方验证操作、会话号、签名时效、证书指纹和 ICE 候选。QUIC 内部对临时码和正式串流分别派生绑定上下文。
4. **限制路由**。主机从已认证的会话类型确定允许的流头。首次授权仅允许配对侧车、GameStream HTTPS 和 HTTP。已有授权的恢复请求禁止 HTTP。两类临时连接都不开 RTSP、UDP 端口或媒体收发任务。普通串流即使收到 HTTP 的路由编号也会拒绝。
5. **结束**。配对码有效期 120 秒。已领取的码保留原有 90 秒完成宽限，仅供该次握手使用。取消、关闭、过期或撤销会终止相应授权。名单确认后，临时 QUIC 最多留 3 秒让最后的响应送达，不会转为正式串流。重新建连时重新验证名单、证书和新会话号。

## 验证范围

- [协调端 HTTPS 矩阵](../tools/wan-probe/server/test_paired_transport.py)覆盖签名篡改、占用、重复投递、换码、跨协议拒绝、撤销、个人 TURN，以及音频能力的登记和撤回。旧服务对照包含 v1.3.0、`3a99251` 和 #188。
- [Windows 配对探针](../tools/wan-probe/test_windows_pair_quic.py)覆盖临时 TCP、禁止媒体、取消、恢复、模拟授权后另开正式通道、撤销、兼容桥与旧协调端。授权用临时名单模拟。测试密钥、配对码、TURN 密码和证书仅用于本地测试。
- [Android 模拟器](wan-quic-pairing-avd.md)覆盖关闭、换码、侧车请求、新会话和大音频包。[7.1 实测](wan-quic-audio.md)另用八声道 Opus 验证分片重组。
- 未验证公网跨运营商、真实 Sunshine PIN 挑战及真机画面和扬声器。正式包仍包含兼容桥。无桥版仅用于验证独立运行。

### Windows 本机结果

[逐项记录](wan-quic-pairing-windows.csv)共 35 项，包含预期拒绝。Windows x64 使用调试测试客户端和 Release 主机探针。临时通道就绪耗时从查找配对码前开始计算，不含后续被控端确认和正式建连。各场景仅跑一次，计时受协调端轮询时机影响。

| 测试 | 带桥控制端 | 无桥控制端 |
| --- | --- | --- |
| 新主机，直连 | QUIC，2424 ms | QUIC，3486 ms |
| 强制个人 TURN | QUIC，2289 ms | QUIC，2294 ms |
| 只配置备用 TURN，直连成功 | 0 次分配 | 0 次分配 |
| v1.3.0 与 #188 协调端 | 使用带桥主机，旧桥均连通 | 使用无桥主机，均不发码 |
| 名单损坏，或连接后名单无法解析 | 不发码，或终止临时连接 | 不发码，或终止临时连接 |

两个强制中继用例各完成一次个人 TURN 分配，客户端普通 STUN 探针均未收到请求。错误凭据、错误证书指纹、错误配对码和取消操作均未触发换路。仅有旧桥的主机仍可与完整包配对，无桥控制端会拒绝该组合。

## 本地复测

在仓库根目录按[原生构建说明](wan-standalone-turn.md#复测)准备测试主机、客户端、临时协调端和个人 TURN。另按[完整包说明](wan-default-windows.md)准备启用 `native-ice` 的客户端 `$dualClient` 和 `$bridge`。`$old` 指向旧版协调端可执行文件。示例均只使用本机临时服务。

```powershell
$turn = $env:FLASHLINK_TEST_TURN_SERVER
$ip = $env:FLASHLINK_TEST_TURN_IP
python -B tools/wan-probe/server/test_paired_transport.py $server $old
python -B tools/wan-probe/test_windows_pair_quic.py $client $server $probe $turn $ip --quic-only --bridge $bridge --legacy-service $old
python -B tools/wan-probe/test_windows_pair_quic.py $dualClient $server $probe $turn $ip --bridge $bridge --legacy-service $old
```
