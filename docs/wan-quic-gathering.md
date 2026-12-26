# QUIC 直连的 STUN 等待时间

直连只签一次 ICE 候选快照。首包丢失后，libjuice 约在第 500 毫秒和第 1500 毫秒重发。原来的 1200 毫秒上限可能漏掉第一次重发的慢响应，也来不及等到第二次重发。缺失的映射不会在签名后补发。

## 何时结束收集

- libjuice 通知收集完成时立即返回。没有可用的 STUN 服务地址时不会额外等待。
- 只有主节点返回有效映射时，给备用节点保留原有的 120 毫秒观察时间。只有备用节点返回时，也保留 120 毫秒，且至少等到收集开始后 700 毫秒，让主节点有机会完成一次重发。
- 上述提前返回要求**当前快照**经过候选校验、去重和数量限制后仍包含可签名的 `srflx` 地址。单有 STUN 响应记录不够。
- 直连仍在收集时最多等待 1800 毫秒。每端完全静默的最坏等待比原来多约 600 毫秒。如果两端都静默且先后收集，合计可能多等约 1.2 秒。个人 TURN 的分配和主机应答预算保持原值。

收集负责提供候选，最终路径仍由 ICE 提名决定。会话还需验证对端身份、签名和绑定，再通过 QUIC READY 确认。提名超时和认证失败的处理不受这次调整影响。

## 本机对照

Windows x64 上使用相同的 Release 版原生库和 Rust 测试构建。每版按表中顺序跑 5 轮，每轮为每个场景新建 UDP、ICE 和 QUIC 会话。客户端连接本机模拟 STUN 服务，主机的 STUN 服务立即响应。候选使用本机 IPv4 接口，模拟映射指向额外绑定的本机 UDP 端口。两端使用真实 libjuice、签名描述、ICE 提名和 QUIC 握手，信令在测试进程内传递。

下表时间为中位数，单位毫秒，箭头从原策略指向新策略。映射列统计进入客户端签名快照的模拟映射。总耗时从客户端开始收集计到校验 QUIC READY 为止，包含主机收集、双方签名和验证，各列分别取中位数。

| 客户端 STUN 场景 | 映射次数 | 收集 | 提名 | QUIC 握手 | 总耗时 |
| --- | --- | --- | --- | --- | --- |
| 立即响应 | 5→5 | 12→11 | 188→180 | 14→11 | 234→276 |
| 丢首包，重发后 50 ms 响应 | 5→5 | 563→570 | 378→193 | 11→12 | 1264→784 |
| 丢首包，重发后 850 ms 响应 | 0→5 | 1204→1365 | 180→192 | 12→12 | 1410→1585 |
| 主节点静默，备用节点立即响应 | 5→5 | 1078→709 | 195→192 | 11→8 | 1331→925 |
| 单节点完全静默 | 0→0 | 1204→1805 | 475→374 | 11→14 | 1960→2469 |

**两版均有 25/25 次成功直连**。本机地址在没有映射时也可达，无法由此推算公网 NAT 穿透成功率。主节点静默、备用节点可用时，收集中位时间减少 369 毫秒。慢响应场景多等 161 毫秒，5 次都拿到了此前缺失的映射。两版各 25 次握手的中位时间为 11 和 12 毫秒。提名、签名和本机调度波动较大，样本量也小，数据不足以说明所有网络的总建连耗时都会下降。

## 复现

在具备可用 IPv4 接口的 Windows 开发机上，从仓库根目录执行。测试只进行本机通信。首次配置和编译可能需要下载依赖。

```powershell
cmake -S tools/wan-probe/native -B target/ice-quic -G "Visual Studio 17 2022" -A x64
cmake --build target/ice-quic --config Release --target ice_lab
$env:FLASHLINK_ICE_NATIVE_DIR = (Resolve-Path target/ice-quic).Path
cargo test --locked -p flashlink-wan-tunnel --features native-ice --test ice_binding observed::
1..5 | ForEach-Object {
    cargo test --locked -p flashlink-wan-tunnel --features native-ice --test ice_binding stun_direct_timings -- --ignored --nocapture
    if ($LASTEXITCODE -ne 0) { throw "STUN timing run failed" }
}
```

非忽略用例还覆盖连续丢两包、备用节点先到而主节点首次重发成功、备用节点返回无效端口。计时用例逐项输出 `mapped`、`gather_ms`、`nomination_ms`、`handshake_ms` 和 `total_ms`。

复现基线时，在独立的源码副本中只将 `crates/wan-tunnel/src/ice_agent.rs` 和 `crates/wan-tunnel/src/ice_agent/socket.rs` 换成提交 `7074274` 的对应文件。保留同一版本的测试和同一个原生库目录，重复上面的计时循环。旧策略会漏掉慢响应，计时用例仍会输出结果。
