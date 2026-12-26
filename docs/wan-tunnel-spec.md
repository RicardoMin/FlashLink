# FlashLink WAN QUIC 隧道协议规范（`flashlink-wan/2`）

本规范定义 `crates/wan-tunnel`（RFC #120）的传输协议、认证方式、流量调度、遥测字段与渐进集成边界，作为 FlashLink 跨网传输架构演进的单一事实来源。

## 1. 设计目标与安全边界

- **单一加密传输底座**：以 QUIC（RFC 9000）+ QUIC Unreliable Datagrams（RFC 9221）取代 WebRTC DataChannel（`libdatachannel` / `usrsctp` / `MbedTLS`），在 Windows、Android 与 macOS 之间共享同一套 Rust 实现。
- **协调服务**只处理设备发现、一次性配对码登记、签名信令交换和地址观测。媒体走端到端直连或用户配置的个人 TURN，官方协调端不转发媒体。
- **证书校验**。双方在 TLS 1.3 握手中核对叶证书 DER 的 SHA-256 指纹。临时会话绑定本次配对提议和应答，正式串流还必须通过当前授权名单校验。
- **端口范围**。主机根据会话用途限制 TCP 和 UDP 路由，不能请求任意端口。临时配对没有媒体路由。

## 2. 传输参数与认证

| 项目 | 规范值 |
| --- | --- |
| 传输层 | QUIC v1（RFC 9000）+ Unreliable Datagrams（RFC 9221） |
| 加密协议 | TLS 1.3（`rustls` + `ring`） |
| ALPN | 签名会话优先 `flashlink-wan/2-bound-3`，兼容 `bound-2` 和 `bound-1`。独立基准使用 `flashlink-wan/2` |
| 认证方式 | 双向 X.509 证书认证（mTLS），按叶证书 DER 的 32 字节 SHA-256 摘要常量时间比对 |
| 拥塞控制 | 默认 BBR，初始窗口 64 KiB。支持 Cubic / NewReno 用于对照基准 |
| Path MTU | 已配对直连默认从 1200 开始向上探测，独立基准从 1350 开始。最低 1200，ICE 固定 1200 |
| 保活与空闲超时 | 基准默认 4 s / 15 s，已配对串流 1 s / 5 s，有备用个人 TURN 的自动直连客户端 750 ms / 3250 ms |
| 基准端口合法范围 | `1032..=65514`（确保所有端口偏移落在 `1024..=65535`） |

## 3. 线协议封装

### 3.1 TCP 转发（QUIC 双向 Stream）

每条由客户端发起的本地 TCP 连接对应一条独立的 QUIC 双向流（`max_concurrent_bidi_streams` 上限受 `max_tcp_flows` 保护，默认 24）。客户端打开流后首先写入固定 **2 字节帧头**：

```text
+-------------------+-------------------+---------------------------+
| version (1 byte)  | route_id (1 byte) | raw TCP byte stream ...   |
| = 0x01            | 0 / 1 / 2 / 3     |                           |
+-------------------+-------------------+---------------------------+
```

| `route_id` | 通道名 | 客户端本地监听端口 | 主机本地转发目标 | 说明 |
| ---: | --- | --- | --- | --- |
| `0` | `session` | `127.0.0.1:(base - 8)` | `127.0.0.1:sidecar_port` | 会话级防窥/声音/多屏控制 |
| `1` | `https` | `127.0.0.1:(base - 5)` | `127.0.0.1:(base - 5)` | GameStream HTTPS 握手与查询 |
| `2` | `rtsp` | `127.0.0.1:(base + 21)` | `127.0.0.1:(base + 21)` | 仅已配对串流开放 GameStream RTSP |
| `3` | `http` | `127.0.0.1:base` | `127.0.0.1:base` | 仅首次临时授权开放，恢复授权和串流拒绝 |

[配对专用隧道](wan-quic-pairing.md)使用独立绑定上下文。首次配对允许 0、1、3，恢复既有授权时主机只允许 0、1。控制端必须重新建连才能获得 2 和 UDP 路由。

- 主机端在 `5s` 读头超时内未收到合法帧头、收到未知版本号或未知 `route_id`、或当前活动流已达上限时，立即拒绝并关闭该流，同时累计 `tcp_streams_rejected`。
- 双向转发完整保留 TCP 半关闭语义：本地 TCP `EOF` 触发 QUIC `FIN`，QUIC `FIN` 触发本地 TCP `SHUT_WR`。
- 单流收到 reset、stop 或复制出错时，取消反向等待并释放该流的并发名额。其他流继续工作。
- 客户端丢弃句柄时主动关闭连接。任一端断开后，客户端停止监听、回收子流和 UDP 任务。等待 `ClientBridge::wait_closed()` 完成或 `is_closed()` 返回 true 后可复用本地基准端口。需要立即查询 QUIC 断开原因时使用 `connection().close_reason()`。
- 主机侧在双向证书校验通过并完成所有本地转发器初始化后，向客户端开启 1 条单向流发送 1 字节 `[WIRE_VERSION]` 就绪确认，使客户端在 `connect()` 返回前即确认对端已接纳本次会话并可接收首包（撤销或未配对客户端将在建连阶段立即失败）。
- 接入 Sunshine 的已配对 QUIC 实验要求主机 TCP、UDP 回环来源均为 `127.0.0.2`，以便引擎拒绝来自该通道的配对请求。绑定失败时停止实验。独立隧道测试允许在缺少该别名的环境下统一选用 `127.0.0.1`。

### 3.2 UDP 转发（QUIC Unreliable Datagram）

常规 UDP 数据报前置 **1 字节路由标识**，保留数据报边界，允许乱序，不重传。双方协商 `bound-3` 后，只有超过单包预算的音频可使用 [0x82 分片格式](wan-quic-audio.md)。

```text
+-------------------+-----------------------------------+
| route_id (1 byte) | raw UDP datagram payload ...      |
| 0 / 1 / 2         |                                   |
+-------------------+-----------------------------------+
```

| `route_id` | 通道名 | 端口偏移 | 调度优先级 | 拥塞保护策略 |
| ---: | --- | ---: | --- | --- |
| `1` | `control` | `base + 10` | **High**（最高） | 独立有界队列，优先于待发送的音频和视频 |
| `2` | `audio` | `base + 11` | **Medium**（次高） | 优先于视频出队，不受视频低水位丢包门槛限制 |
| `0` | `video` | `base + 9` | **Low**（常规） | 独立环形队列，默认 128 包，满时覆盖最旧包，等待超过 80 ms 即过期 |

- 发送调度采用 `Control > Audio > Video`。Quinn 的共享 FIFO 默认限制为 16 KiB，使用 `send_datagram_wait` 等待可写。高优先级包可抢占尚在等待的低优先级发送，已经进入 FIFO 或网络队列的包无法插队。控制和音频各自保留 256 包的应用层队列。
- 视频发送端每约 50 ms 采样 QUIC RTT 相对最小 RTT 的增量。增量超过 20 ms 且继续上升或伴随新增丢包时，在队列未缓解的情况下将视频发送速率上限下调 25%。增量回落到 10 ms 以下或没有新增丢包时逐步探测恢复。该策略只调度视频数据报，编码器设置保持不变。Windows 仅在隧道转发或基准代理活动期间请求 1 ms 计时精度。
- QUIC 丢包检测的包数阈值设为 16，降低帧内突发乱序导致的误判，保留基于时间的检测。单个原始 UDP 包的预算为发送侧 `conn.max_datagram_size()` 减 1 字节路由头。超长数据报计入 `dropped_oversize` 并丢弃，会话继续。
- 接收侧由事件循环直连 `conn.read_datagram().await`，收到即投递本机回环 UDP 套接字（两端回环均配置 2 MiB `SO_RCVBUF` 与 `SO_SNDBUF`），消除固定周期休眠轮询。

## 4. 结构化遥测模型

`TelemetrySnapshot` 仅包含脱敏数值与路径状态（绝不记录 IP、SDP、证书明文或媒体负载），用于双端诊断导出及后续 #98 的动态选路与码率自适应：

- **分路由计数**（`video` / `control` / `audio`）包括 `sent_packets`、`recv_packets`、`sent_bytes`、`recv_bytes`、`dropped_queue_full`、`dropped_expired`、`dropped_congestion`、`dropped_oversize`。分别统计队满、过期、其他发送失败和超长丢弃。发送成功表示 Quinn 已接收，接收计数取自回环投递之前。
- **TCP 流计数**：`tcp_streams_opened`、`tcp_streams_active`、`tcp_streams_rejected`、`unknown_datagrams`；
- **QUIC 链路快照**：`rtt_us`、`current_mtu`、`max_datagram_size`、`udp_tx_datagrams`、`udp_rx_datagrams`、`lost_packets`、`congestion_events`。

## 5. 复现基准

按[原生 ICE 验证](wan-quic-gathering.md)准备 `FLASHLINK_ICE_NATIVE_DIR`，然后在仓库根目录比较固定 UDP 和 ICE 提名两种 QUIC 路径。输出文件须不存在。

```powershell
cargo build --release --locked -p flashlink-wan-tunnel --features native-ice --example bench
python tools/wan-probe/bench_transports.py target/ice-results.csv --bench target/release/examples/bench.exe --ice --rounds 3
```

此基准只测传输。用户能看到的画面另用 [Android 端到端实验](wan-quic-retirement.md)验证。历史双协议数据需要在相应提交复现。

## 6. 签名协商和路径确认

沿用 `/v2/exchange`、严格的 `Envelope` 和 `FlashLink-WAN/2` 签名。双方验证设备身份、授权、会话、有效期和提议与应答的绑定。临时配对使用独立的 `pair-quic-v1` 描述，不能与正式串流的签名提议互换。服务校验并转交签名消息。现有协调端仍允许两个历史端点互发符合约束的 SDP，新端点不会生成或执行旧桥协商。

只有真正具备相应能力的主机才注册。主机与服务都支持 `paired-quic-only-v1` 时使用签名的 `poll-quic-only`，查找返回 `pairedQuicOnlyV1: true`。较早的 QUIC 服务仍可使用共同支持的注册操作。服务仅支持旧 SDP 时，主机用空名单清理旧注册。未知能力、无效签名或损坏的字段不能转为其他传输。

## 7. QUIC 直连和个人中继

[固定 UDP](wan-phase-2b.md)和 [ICE](wan-phase-2c-paired.md)使用独立的能力。ICE 提名后继续使用原套接字，完成双向认证和 BIND/READY 后才能记录 `path=ice_direct transport=quic-v2`。个人 TURN 使用独立的 [ICE 中继能力](wan-phase-2c-turn.md)，只向用户配置的服务申请分配。确认实际走了中继后记录 `path=personal_turn transport=quic-v2`。配置中存在 TURN 或收集到候选，都不能证明已使用中继。

[已配对主机的签名长轮询](wan-offer-wait.md)在常规注册之间等待新的提议。该能力只影响信令交付时机，独立于网络路径、传输协商和首次配对。支持该能力的主机和协调端可配合现有 Android 客户端使用。

[Phase 2C-4](wan-phase-2c-mtu.md) 将主机的下行 DATAGRAM 预算绑定到 READY。Android 仅在本次 QUIC 播放会话中采用该上限，固定直连探测出的临时增量不计入视频包长。

<a id="paired-auto"></a>

### 跨网连接的默认策略

Windows 与 Android 先检查可用的已知地址，强制中继除外。需要跨网隧道时，控制端复用进程内的 [QuicTunnel](../crates/client/src/quic_tunnel.rs)。Android 通过 JNI 接入，Windows 通过 [Transport 适配器](../crates/host-windows/src/client/wan_client/paired.rs)接入。

| 条件 | 行为 |
| --- | --- |
| 一次性配对码 | 要求双方和服务支持[临时 QUIC](wan-quic-pairing.md)，否则提示升级或在局域网配对。已占用的码不得重放 |
| 自动直连 | 要求主机 `pairedQuicIceV1` 和服务 `paired-quic-ice-v1`。缺少可选 TURN 能力时仍尝试直连，成功时不分配 TURN |
| 强制个人中继 | 跳过直连，要求用户自己的 TURN 和对应的 `pairedQuicIceTurnV1`、`paired-quic-ice-turn-v1` 能力。分配或路径验证失败即停止 |
| 个人 TURN 使用 IPv6 字面量地址 | Windows 和 Android 可通过 IPv6 访问服务，仍需 [IPv4 中继候选](wan-standalone-turn.md) |
| 直连 ICE 检查完全静默且有可用的个人 TURN | 仅在原生 `IceNoResponse` 时允许重新查找，以新随机会话号重新签名并验证中继。没有备用时保留完整的直连等待时间 |
| Android 7.1 缺少分片能力 | 提示更换声道配置或升级，不允许静默降级 |
| 缺少所需 QUIC 能力 | 提示升级相关端点或自建信令服务，保留局域网入口 |
| 身份或绑定错误、无效协商、撤销、取消 | 立即结束，禁止换路。普通超时也不能当作完全静默 |

协调端只做发现、信令和地址观测。Windows 控制端继续使用播放器的 1024 字节回环包长，Android 使用 READY 协商的安全包长。详见[升级说明与端到端对照](wan-quic-retirement.md)。

### 已配对连接的建连和断线恢复

1. **应答交付**。主机收到协调端结果或生成 ICE 应答后立即唤醒工作线程，继续在原线程检查授权并签名。控制端可在已配对的签名 `read` 请求上附带 `FlashLink-Answer-Wait: 1`。协调端按原规则验签和校验房间，只在暂无应答且还有等待名额时订阅一次，最多等 1 秒。等待期间释放房间锁，唤醒后重查时效和授权。客户端断开也不能为同一房间再申请一次等待。该头不改变签名内容、能力或授权。旧协调端可以忽略它。收到空应答后按 150、350、650 ms 退避，之后回到原轮询间隔。配对码的读写保持原行为。
2. **网关映射**。编入 libplum 的桌面主机收到已授权的 QUIC 直连提议后，在 ICE 收集期间为默认接口上实际绑定的 UDP 端口尝试 PCP、NAT-PMP 或 UPnP。仅公网 IPv4 STUN 配置参与此优化，本地测试和个人 TURN 应答不触发它。签名前只取一次结果，合法且及时的公网地址作为低优先级候选，迟到的映射取消，已签名应答不追加候选。映射随套接字释放。主机的 `router_mapping` 表示生成应答时的映射状态，`ice_mapping` 表示 STUN 观测，实际路径仍以提名及通道认证为准。
3. **恢复**。只有自动直连且已配备用个人 TURN 的客户端使用 3250 ms QUIC 空闲和 750 ms 保活。Windows 已呈现首帧的 QUIC 直连发生网络中断时，先释放旧房间，再立即尝试备用个人 TURN。后续失败使用原恢复预算和退避。本次播放已转中继就继续走中继，下次手动连接重新读取偏好。无备用时按原策略恢复。撤销、身份校验失败、拒绝授权、协议错误和用户退出均终止。
4. **计时**。分开记录查找、能力发现、候选收集、签名提议和应答、ICE 提名、QUIC 握手与隧道就绪。只有播放器确认呈现后才记录首帧。恢复指标从客户端确认中断时开始，探针另测从切断网络起的总耗时。

对照数据见 [Windows 建连](wan-connect-windows.md)和 [Android 模拟器建连与恢复](wan-connect-avd.md)。测试使用临时个人 TURN 和回显主机，未测公网直连成功率或实际首帧。官方协调服务不承担媒体转发。

### 控制流与持续弱网

已授权的会话控制流在两个方向都使用高于 HTTPS 和 RTSP 的 QUIC 发送流优先级。该优先级只影响同一发送端尚未发出的流数据。UDP 控制、音频、视频仍由独立的分级队列调度。Android 与主机沿用 `flashlink-live/1` 的内层双向 TLS 连接复用，未协商该能力的旧主机保持单次请求。已协商后不降级、不重放不确定的请求。详见 [Android 心跳实测](wan-quality-avd.md)。

两端记录控制、音频、视频各自的最大发送队列深度、最长本地等待和本地丢弃包数。等待从进入本地发送队列计到 Quinn 接收，已丢弃的包不参与最大值。QUIC 的 `rtt_us` 和 `lost` 反映连接级往返时间与累计丢包。Android 的 `control_rtt_us` 计一次心跳写入到完整应答，另记建立连接开销。Windows 播放页只从当前已就绪的 QUIC 会话提取允许展示的字段，保留一个最新快照。

Windows 自动直连在首帧呈现至少 15 秒后才开始检查持续丢帧。只有已验证的 ICE 直连 QUIC 会话具备未用的个人 TURN 时，才会让播放器采样。Moonlight 必须报告网络差，连续 8 个有效窗口的帧号缺口各占至少 20%。每窗 1 至 2.5 秒，至少收到 5 帧、缺少 2 帧，成功呈现至少 80% 的已收帧，平均提交耗时不超过一帧预算。失焦、异常帧号、解码器要求重取关键帧和本地阻塞都会打断计数。播放器仅报告 `direct_degraded`，由会话层等候旧播放器退出并复核终止原因，再按已有的个人 TURN 恢复流程开新房间。用户退出、撤销及身份错误优先终止。

Android 的[持续丢帧判定](wan-relay-recovery.md#何时切换)与自动码率共用播放器窗口。自动设置在途时保留连续丢帧证据，待请求结束后用新的完整窗口复核。恢复即留在原房间，持续异常才申请用户配置的个人 TURN。QUIC 连接累计丢包不能替代播放器的下行丢帧计数。参见[降码率与恢复实测](wan-validation.md)、[签名隧道音视频回放](wan-validation-media.md)和[模拟器换路记录](wan-validation-avd.md)。

### 验证范围

[候选收集](wan-quic-gathering.md)、[Windows 并发媒体与换路](wan-quic-windows.md)和 [Android 解码画面](wan-quic-retirement.md)分别验证不同部分。跨运营商、多层 NAT、移动网络切换和真实 Sunshine / Moonlight 长时间播放仍需实机验证。
