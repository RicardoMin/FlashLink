# 跨网旧桥退役与 Android 端到端对照

**本机实验中，纯 QUIC 比强制旧桥更快。#192 默认已经走 QUIC，此次没有测出稳定的额外提速。** 在同一台 Windows 电脑和 Android 模拟器上，连接至首个可读取的目标画面中位数分别为 744、520 和 521 ms。不同网络的直连率仍需实测。

## 升级影响

- 已知地址和局域网入口保留。需要 FlashLink 跨网隧道时，Windows、Android 通过 QUIC 连接主机。ICE 负责打洞和提名。设备自行配置的个人 TURN 是可选路径，官方信令和 STUN 不转发媒体。
- 先升级自建协调端，再升级两端。已具备对应 QUIC 能力的旧版本可继续用。只有旧桥的端点与新端点没有共同跨网传输。旧协调端缺少可选的中继能力时仍可走共同支持的直连。强制中继、身份验证失败、撤销和取消不会触发直连重试。旧版之间仍可经协调端交换签名 SDP。
- 一次性配对需要独立的临时 QUIC 支持，配对码用过不能重放。授权后重新建串流通道。Android 7.1 需要音频分片能力，否则提示升级或换声道。详见[实际选择规则](wan-tunnel-spec.md#paired-auto)和[自建说明](../tools/wan-probe/README.md)。
- 旧桥和 QUIC 都能使用 ICE，但候选时序、封装、包长和对端版本会影响可达性。以前只能靠旧桥接通、又没有个人 TURN 的用户可能失去跨网连接。没有新增公共转发或自动分配中继。保留现有配对数据。需要恢复旧桥时须使用支持旧桥的双方版本。

## 端到端结果

[原始时序 CSV](wan-quic-playback.csv) 共 48 个完成的轮次，每组 16 轮，每轮包括首次连接和主动重开两个不同的签名房间。共测得 96 次首帧和 3,840 次后续输入响应。单位为毫秒。各列独立取中位数，最后一列取每组 1,280 个单次输入样本的最近秩 P95。

| 同一 ICE 直连场景 | 连接至隧道就绪 | 连接至首帧 | 重开至隧道就绪 | 重开至首帧 | 输入至像素 P50 | 输入至像素 P95 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| #192 强制旧桥 | 547.5 | 744.3 | 1490.0 | 1631.3 | 14.02 | 41.43 |
| #192 默认 QUIC | 314.9 | 520.1 | 269.6 | 408.1 | 9.59 | 37.22 |
| 本次纯 QUIC | 324.5 | 520.7 | 254.1 | 404.5 | 9.99 | 38.84 |

相对强制旧桥，首帧中位数减少 224 ms（30%），输入至像素中位数减少 4.0 ms（29%）。旧桥重开耗时在批次间波动很大。相对 #192 默认值，新版首帧慢 0.7 ms，重开快 3.6 ms，输入 P95 慢 1.6 ms。重复输入共享同一个会话，不能视为相互独立的设备样本。

### 分批结果

每格依次为连接首帧、重开首帧、输入 P95。每批按表中顺序执行三组，再逆序执行，每次安装分别跑 2、3、3 轮。B 代表强制旧桥，D 代表 #192 默认，Q 代表纯 QUIC。

| 批次与顺序 | B | D | Q |
| --- | ---: | ---: | ---: |
| 1 · BDQQDB | 899 / 1721 / 51.0 | 595 / 417 / 44.1 | 655 / 444 / 43.9 |
| 2 · QBDDBQ | 732 / 716 / 40.1 | 491 / 408 / 35.8 | 521 / 384 / 36.7 |
| 3 · DQBBQD | 769 / 1656 / 40.5 | 506 / 403 / 37.2 | 481 / 391 / 36.9 |

批次 1、2 交替使用白色和黑色。重开时空白 Surface 可能也是黑色。批次 3 和当前测试改用两档灰色，空白无法通过检查。只看第三批也能观察到相对旧桥的改善。第 2 批第 4 组首次运行时，#192 默认组在首轮输出前退出，模拟器 RenderThread 的崩溃栈位于 PixelCopy 的 `libEGL_emulation.so / eglCreateImageKHR`。该次没有可用时序，整组重跑并保留全部完成轮次。不能据此比较崩溃率。

### 在更新后的主线上复验

合入 #195 和 #196 后重建主机探针与 APK，另跑 [2 轮灰阶回归](wan-quic-playback-196.csv)。4 个房间、160 次输入全部匹配。连接首帧分别为 1044、612 ms，主动重开为 481、417 ms。当时本机同时运行其他回归，没有同步对照组，这两轮只验证功能，未计入上表。另用一次性配对码验证错误证书被拒绝，正确授权后 1308 字节音频、视频、控制各 100 次回显，撤销授权后 507 ms 收到撤销结果。

## 计时边界

1. Windows x64 上以临时身份启动本机 HTTPS 协调端、STUN 和[主机探针](../crates/host-core/examples/quic_probe.rs)。Android 11 x86_64 专用模拟器使用调试 APK、预先授权的客户端身份和生产的 `FlashLinkWanRoute.openPreferred`。信令通过 adb reverse 接入，UDP 通过模拟器网络接入。脚本同时检查客户端实际承载和主机两个独立的 `bridge_ready` 房间，要求路径为 `ice_direct`。
2. Android 单调时钟从创建路由前计时，覆盖查找、签名、候选收集、握手和隧道就绪，继续计入创建解码器、注册视频、一次控制往返和画面验证。重开从旧解码器与本地媒体套接字释放后、关闭旧隧道前开始。没有测意外断网检测时间。
3. 每个控制包带顺序号。Windows 收到后用 PyAV 19.1 的 libx264 即时编码 1280×720 H.264 IDR，通过真实隧道按 1000 字节分片送回。Android 校验序号、分片和时间戳，交给 `OMX.android.goldfish.h264.decoder` 解码到 SurfaceView。PixelCopy 读到匹配该次输入的像素后停止计时。每次只允许一个待响应输入。首帧之后再测 40 次，每次间隔 20 ms，间隔不计入输入耗时。
4. 这里测的是合成控制输入到 Android 解码画面可读。包含像素复制的开销。未计入启动应用、首次配对、物理触控、屏幕扫描或公网传输。测试端点替代 Sunshine 桌面采集与 GameStream 媒体封包，未覆盖完整 RTSP、持续游戏画面、纠错及播放器音画同步。不能用这组数字推断公网直连率、真机触控延迟或持续播放帧率。

## 模块和并发负载

- [候选收集对照](wan-quic-gathering.md)中，丢首包、重发后 850 ms 才响应时，进入签名候选的映射从 0/5 到 5/5。主节点静默、备用立即响应的收集中位数从 1078 降至 709 ms。完全静默时每端可能多等约 600 ms。
- [Windows 并发回显](wan-quic-windows.md)覆盖直连、备用、强制和静默切换。60 秒内解码 3600 帧视频、3000 帧 Opus，收到 6000 个控制回包。该项用于检查并发和换路，单独报告。
- 本机 x86_64 调试 APK 从 33,877,137 降至 31,207,515 字节（约 7.9%）。仅比较本次实验所用 APK，不能直接外推 ARM64 发布包。

## 复现

对照使用 #192 的 `f7e4fdc` 和在同一基线上开发的退役版本。第 1 批后修订了可选 TURN 缺失时的策略和提示，三批都没有配置 TURN。合入 #195 和 #196 后的回归另计。复现前准备 JDK 17、Android SDK 36、build-tools 35.0.0、OpenSSL、Python 和带 libx264 的 PyAV。只使用空闲的专用模拟器，脚本安装临时调试应用和测试包并在结束时卸载。

在当前源码根目录按 [Windows 复测步骤](wan-quic-windows.md#在-windows-上复测)构建协调端、原生 ICE 和 `quic_probe`，再运行下列命令。每次指定新的 CSV 路径。

```powershell
python -m pip install av==19.1.0
python apps/android/build.py --abi x86_64 --output target/avd
$device = "emulator-5574"
$server = "tools/wan-probe/server/target/debug/wan-coordinator.exe"
$probe = "target/x86_64-pc-windows-msvc/release/examples/quic_probe.exe"
python apps/android/test_wan_playback.py $device target/avd $server $probe target/new.csv --rounds 3 --frames 40
```

在独立的 #192 源码目录应用[仅为视频和控制端口让位的补丁](wan-quic-192-playback.patch)。以相同的构建参数编译旧版，额外构建历史 `wan_bridge`。下面的 `$current` 是本次 PR 根目录，`$old` 是独立的 #192 根目录。

```powershell
$current = (Get-Location).Path
$old = (Resolve-Path ../flashlink-192).Path
Push-Location $old
git apply "$current/docs/wan-quic-192-playback.patch"
python apps/android/build.py --abi x86_64 --output target/avd
cmake -S tools/wan-probe/native -B target/dual -G "Visual Studio 17 2022" -A x64 -DCMAKE_MSVC_RUNTIME_LIBRARY=MultiThreaded
cmake --build target/dual --config Release --target ice_lab wan_bridge
$env:FLASHLINK_ICE_NATIVE_DIR = (Resolve-Path target/dual).Path
$env:RUSTFLAGS = "-Ctarget-feature=+crt-static"
cargo build --locked --release --target x86_64-pc-windows-msvc -p flashlink-host-core --features native-ice --example quic_probe
Pop-Location
$oldProbe = "$old/$probe"
python apps/android/test_wan_playback.py $device "$old/target/avd" $server $oldProbe target/default.csv --rounds 3 --frames 40
python apps/android/test_wan_playback.py $device "$old/target/avd" $server $oldProbe target/legacy.csv --rounds 3 --frames 40 --reference "$old/target/dual/Release/wan_bridge.exe"
```

CSV 的 `batch` 和 `order` 记录批次和该批内安装次序。每一行对应一个房间，`input_us` 以空格分隔单次输入耗时。可在仓库根目录用下面的 Python 重算各批和汇总数据。

```python
import csv, statistics, math
with open("docs/wan-quic-playback.csv", newline="") as f:
    rows = list(csv.DictReader(f))
for batch in ["1", "2", "3", "all"]:
    for variant in ("192-bridge", "192-default", "quic-only"):
        data = [r for r in rows if r["variant"] == variant
                and (batch == "all" or r["batch"] == batch)]
        med = [statistics.median(int(r[key]) for r in data if r["phase"] == phase)
               for phase in ("connect", "reopen") for key in ("ready_us", "first_pixel_us")]
        inputs = sorted(int(x) for r in data for x in r["input_us"].split())
        assert len(inputs) == 40 * len(data) and min(inputs) > 0
        med += [statistics.median(inputs), inputs[math.ceil(len(inputs)*0.95)-1]]
        print(batch, variant, len(data)//2, *(round(us/1000, 3) for us in med))
```
