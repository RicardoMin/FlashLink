# Android 播放设置逐项核查

对应 [#106](https://github.com/RicardoMin/FlashLink/issues/106)。按 [Android 播放器源码](../engines/android-player/app/src/main/java/com/limelight/Game.java)、[FlashLink 播放器](../apps/android/src/main/java/com/limelight/FlashLinkGame.java)、[Windows 主机配置](../crates/host-core/src/profile.rs)和[主机控制通道](../engines/host/src/stream.cpp) 核查读写路径。以下是源码结论，硬件兼容性仍需真机验证。

## 播放设置首页

「画面设置」与串流中的控制中心共用 `FlashLinkQualityDialog`。流畅、高清、超清分别对应 10、20、40 Mbps，和自定义码率共用一个键。连接时 `Game` 从 `PreferenceConfiguration` 读取参数交给 `StreamConfiguration`，Sunshine 在 `rtsp.cpp` 解析。会话内即时调整另需编码器和解码器支持。

| 设置键 | 实际作用与条件 |
| --- | --- |
| `list_resolution`、`flashlink_resolution_tier` | 分别保存视频像素和档位。播放设置与悬浮球共用目标参数。「自动」显示实际适配的尺寸，固定尺寸为 1280×720、1920×1080、2560×1440、3840×2160。防窥期间需明确选择「同步虚拟屏」并应用才会临时改变虚拟桌面。 |
| `list_fps` | 请求目标帧率。实际渲染帧率受采集、解码、屏幕及帧同步策略影响。 |
| `seekbar_bitrate_kbps` | 保存总目标码率，范围 0.5–150 Mbps。Sunshine 扣除纠错、音频和协议开销后分配视频码率。 |
| `flashlink_auto_bitrate` | 默认关闭。开启后以用户选择的总码率为上限，在支持实时调参的会话内临时降档和回升。 |
| `flashlink_audio_route` | `FlashLinkAudio` 选择两端、仅本机或仅电脑。播放器控制本机静音，主机通过音频控制通道或兼容模式处理。 |
| `flashlink_audio_after` | `FlashLinkPrivacyLease` 发送断开后同步音量或静音的选择。需 Windows 音频控制通道，兼容模式不生效。 |
| `flashlink_touchscreen_trackpad` | `Game.setTouchscreenTrackpad` 切换直接触控和触控板。普通触控板点击保持 50 ms，下一次真实按下会提前结束旧点击。直接触控、长按拖动和实体鼠标维持原有时序。 |
| `flashlink_trackpad_sensitivity_tenths` | `FlashLinkTrackpadSlider` 和 `FlashLinkTrackpadMotion` 共用 0.3×–6.0× 的指针速度，影响触控板移动和拖动。 |

## 自动码率与验证

[会话控制器](../apps/android/src/main/java/com/limelight/FlashLinkAdaptiveBitrate.java) 只处理首帧后的新视频窗口。直连和经过桥的会话共用同一逻辑。固定模式记录建议值，自动模式在主机确认支持后才发送。画面设置打开或其他编码变更尚未完成时，暂停自动调整。重连会重新探测能力、建立 RTT 基线。

自动设置和首次查询核实都超时后，暂停调节。在进入未知态约 5 秒、15 秒时，借前台空闲的会话采样最多再读两次当前值，错过的查询会合并。不会重发设置请求。打开画面设置会接管核实，手动编辑、切换显示或退出会取消旧补查。旧主机明确拒绝实时调节时不补查。

连续两个约一秒的窗口出现明显帧损失，或活跃画面下 RTT 持续高于本次会话基线，通常降至主机确认值的 60%，最低 0.5 Mbps。解码过慢时需要额外网络证据。成功调节后至少间隔四秒，主机拒绝后退避三十秒。静止画面、低渲染帧率或单次弱网通知本身不会触发降档。

通常连续八个健康窗口才小步上调。因缺帧降档后，若连续两次无损上调均获主机确认，后续可缩短至五窗。加速要求最近五窗画面活跃、解码正常，且各有一个在上次调节确认后取得的新鲜低延迟样本。回执前的 RTT 不计入这五窗。仅 RTT 变化不会触发加速。另允许八窗内只有一个帧号缺口，要求至少 200 个预期帧，末两窗完整，每窗满足相同采样条件。此类试探失败后暂停此类试探 30 秒。

**高运动画面恢复**　在上面的五窗加速阶段，若每窗提交帧数至少为接收帧数的 90%，视频负载至少占预算的 2/3 且高于上次上调前，单步最多从上限的 5% 扩大到 7.5%。扩大后的增量不得超过当前值的 20%，目标不得进入用户上限的最高四分之一区间。最近试探失败的档位按普通步幅恢复。只调整已开启的自动码率，不写回用户上限。

主机确认自动上调后，若 15 秒内又请求降档，且降档也获确认，记一次反转。先按普通步幅回到上调前的档位，从回到该档位起等待至少 16 秒。若最近 15 秒内有扩大步幅的上调，首次等待按连续扩大次数每次增加 2.5 秒，合计最多 32 秒。再次试探时把步幅限制在当前码率的 10% 以内，低码率时仍保留 0.25 Mbps 的最小步幅，且不越过原失败档位。到达该档位后仍观察八窗。稳定前再次反转，等待延长至 32 秒。持续拥塞仍可继续降档。手动修改和新会话会清除这些限制。

**接近上限时的例外**　若上调前已达到用户上限的 75%，且这次上调来自无损窗口，确认后的 15 秒内可以先退到上调前目标的 90%。要求最近两窗的缺帧比例都在 5% 至 20% 之间（不含 20%），画面活跃、解码正常、没有弱网警告，各有独立低延迟样本，接收视频码率都至少为上调前一窗的 80%。例如从 36 上调至 38 Mbps 后，可先退至 32.4 Mbps。回到 36 Mbps 后等待 48 秒再向上试探。若缺帧持续或 RTT 显示排队，仍可按原规则继续降档。

[JVM 回归](../apps/android/src/test/java/com/limelight/FlashLinkAdaptiveBitrateTest.java) 使用 40 Mbps 上限、60 fps 运动画面、30 ms RTT 和 50 ms 模拟回执。每秒缺 10 帧持续 12 秒后，确认目标降至 8.64 Mbps。此后无损时，50% 视频负载在第 86 秒回到上限，75% 负载在第 76 秒回到上限。每 7 秒缺 1 帧时第 135 秒回到上限，每 4 秒缺 1 帧时 180 秒内仍不上调。见[回放数据和不利场景](../tools/android-playback-bench/README.md)。

另一组回放先预热 30 秒，模拟容量降至 10 Mbps，确认目标高于容量时每秒注入 10 个帧号缺口，解除限制后再观察 180 秒。下表对比 #189 与 #191 合入时的结果，时间按请求所在秒窗计，从解除限制开始算。接近上限时的例外不影响这两条轨迹。

| 限速时长 | 限速期间反转次数 | 恢复后首次上调 | 恢复到 40 Mbps |
| --- | --- | --- | --- |
| 30 秒 | 1 → 1 | 3 → 3 秒 | 139 → 111 秒 |
| 180 秒 | 6 → 3 | 6 → 1 秒 | 126 → 79 秒 |

解除限速的时刻会影响结果。将容量限制为 36 Mbps 持续 180 秒、回执延时设为 800 ms、每窗开始后 100 ms 采样 RTT 时，相比 #191，目标低于 28.8 Mbps 的秒窗从 66 个减至 22 个，解除限速后回到 40 Mbps 从 28 秒缩短至 16 秒。若解除限速时仍处于等待期，首次上调和完整恢复都可能更晚。以上只测确认目标的变化，实际画面恢复时间和用户体验仍需真机验证。

**音频连续性**　[音频输出](../apps/android/src/main/java/com/limelight/FlashLinkAudioOutput.java) 会跳过待解码积压超过 40 ms 的旧音频。积压首次等于 40 ms 时，如果音轨有空位，播放器会尝试立即写入一块。例如积压从 45 ms 降到 40 ms，仍可保留这一块。即使积压再次升高，也要等到低于 40 ms 后才恢复这次机会。此策略沿用原有缓冲大小。多保留一块可能使后续声音稍晚播放，常用的每块时长为 5 或 10 ms。

系统只接收部分 PCM 时，播放器最多非阻塞补写一次剩余部分。若原有积压低于 40 ms，但加上首次写入耗时已达 40 ms，就跳过过期尾部。恰好 40 ms 时的写入和补写均不等待空位。停止播放先暂停音轨，让解码线程能退出。40 ms 只用于本机写入决策，网络、音频设备和扬声器还会带来额外延迟。

**画面恢复后声音仍积压**　Java 层没有共用的采集时间戳，只能处理本机队列造成的部分偏差。成功提交的画面在解码及显示队列合计停留不超过 15 ms，且最近一次提交不超过 50 ms，才视为画面已跟上。音频持续积压至少 80 ms，且系统音轨中还留有至少一块时，允许在连续近静音中缩短一块。5 / 10 ms 音频块分别要求待解码队列至少有 20 / 25 ms。每次缩短后重新计时。

保留符合条件后的首块安静音频。所有声道整块的振幅绝对值都不超过 32（16 位 PCM，约 −60 dBFS）才算安静。连续语音、静止画面、音轨重建和静音切换不会依靠旧的积压记录触发修正。诊断中的 `audio_sync_trimmed_ms` 为累计缩短时长，对应采样也计入 `audio_unwritten_frames`。不能用它推算实际口型偏差。既有的严重积压丢弃策略独立运行。

**跳音后的短过渡**　本机跳过音频或没能写完一块时，两个原本不相邻的采样可能直接接在一起，产生短促的喀哒声。播放器只检查恢复块开头。每个声道的跳变达到 16 位满幅的 1/32 且超过附近采样变化的两倍时，才在原有的 24 个采样帧内做平滑过渡（48 kHz 下为 0.5 ms）。音轨已播完时从零过渡。此处理不增加采样帧或额外等待，不能补回缺失的声音。

正常连续播放、从静音起音、切换静音状态及重建音轨时保留原始采样。间隔达到 40 ms 后不再使用上次的电平，达到 80 ms 后完全跳过过渡。诊断摘要的 `audio_smoothed_splices` 表示经过处理且音轨接收了至少一部分的音频块数，不能用来估算实际听到的爆音次数。

当系统写入返回 [`ERROR_DEAD_OBJECT`](https://developer.android.com/reference/android/media/AudioTrack#ERROR_DEAD_OBJECT) 时，播放器在本次串流内重建音轨，沿用采样率、声道、系统音效设置和最新的静音选择。积压达到 40 ms 时延后重建。两轮重建至少间隔 500 ms，期间不再向失效音轨写入。重建成功后只对未接收的部分做非阻塞补写。如果原有积压加上写入和重建耗时已达 40 ms，就从下一块继续播放。

每次尝试的摘要中，`audio_pending_peak_ms` 是解码队列积压峰值，`audio_boundary_saved` 是首次达到阈值时完整写入的块数，`audio_backlog_skips` 是因积压整块跳过的次数。`audio_short_writes` 记录只接收了部分 PCM、需要补写的块数，`audio_write_errors` 记录负返回值或正常阻塞写入没有进展的次数。`audio_unwritten_frames` 按每个声道的采样帧计算，包含跳过的块和未补齐的尾部。各计数可能重叠，不应相加估算断音时间。

`audio_track_rebuilds` 和 `audio_rebuild_failures` 分别记录新音轨成功启动的次数和所有候选配置均失败的轮数。启动成功后仍可能发生写入错误。更换音轨时保留已观测的欠载次数。若采样时音轨暂不可用，欠载增量从下次可用的采样重新计算。

**诊断口径**　「复制最近串流诊断」按设备保存最近播放的 64 条事件，自动恢复跨尝试保留，手动重试重新开始。只在播放器结束尝试时写入。每次尝试的摘要中，`auto_rises`、`auto_cuts`、`probe_reversals` 分别统计已确认的自动上调、自动降档和反转次数。时间从首个播放器启动算起，`player_first_frame_ms` 从当前播放器启动算起，`recovery_first_frame_ms` 从判定中断算起。视频窗最大间隔包含静态桌面，音频欠载增量无法直接推算断音时长。

均衡帧同步的尝试摘要还包括 `video_queue_evictions`（入队时挤出的旧帧数）、`video_stale_skips`（显示回调取帧时跳过的旧帧数）和 `video_queue_max_wait_ms`（从解码输出入队到被取出或淘汰的最长等待）。这些计数与接收帧号缺口分开，不能用来估计从触摸到屏幕呈现的延迟。其他帧同步模式省略这些字段。

在测试机执行 `python test/test_flashlink.py --mode field --android`，报告的 `android.playback` 分尝试列出实际路径、传输、码率和 RTT 采样。只读取对应应用和标签，旧日志和缺失字段按可用程度展示，日志时间可能受系统校时影响。复测应同时记录实际路径、运动片段、外部音频回采和点击到屏幕反馈。

用同一台 Windows 主机、同一部 Android 手机和同一段持续运动的画面，固定路径，设置 40 Mbps，交替测试关闭和开启自动调节。链路按 **40 → 10 → 40 Mbps** 限速，分别记录降档和恢复用时、画面冻结总时长、音频欠载增量、控制超时率与 P95 延迟、点击到画面反馈时间。另测短时丢包和抖动。关闭浮窗复测，降档时手动改码率并断线重连，检查用户设置及桌面尺寸。

在 `adb logcat -v epoch -s FlashLinkSession:D` 中对齐 `STREAM_PATH`、`STREAM_RTT`、`VIDEO`、`STREAM_BITRATE` 和 `AUTO_BITRATE_RESULT`。`video_rx_kbps` 只计交给解码器的视频数据，控制器中的码率是音视频总预算。`audio_underruns` 是本机 AudioTrack 累计欠载次数，-1 表示不可用。主机实际发送量和队龄需另行采集。冻结、断音时长和点击反馈需配合录制或外部测量。

## 外设与手柄

实体手柄由 `ControllerHandler` 处理。Windows 端由 Sunshine 的 `platform/windows/input.cpp` 通过 ViGEmBus 转发手柄输入及振动反馈。体感与原生手柄触摸板还需支持这些功能的虚拟手柄（如 DS4）和游戏。鼠标、键盘输入不依赖 ViGEmBus。

| 设置键 | 实际作用与条件 |
| --- | --- |
| `checkbox_mouse_nav_buttons` | `Game` 把鼠标后退、前进侧键转发为 X1、X2。 |
| `checkbox_absolute_mouse_mode` | `Game`、`RelativeTouchContext` 和 `FlashLinkStreamTouch` 将相对位移转换为位置上报，适合桌面。受 Android 指针捕获和设备支持限制。 |
| `seekbar_deadzone` | 过滤实体摇杆中心附近的微小偏移，减少漂移。 |
| `checkbox_multi_controller` | 控制手柄编号和连接掩码。关闭时多个手柄共用玩家一。 |
| `checkbox_flip_face_buttons` | 对 Android 按键事件交换 A/B、X/Y，不改 FlashLink 虚拟按键布局。 |
| `checkbox_mouse_emulation` | 允许长按实体手柄的开始键切换鼠标模拟。 |
| `analog_scrolling` | 选择鼠标模拟时用于滚动的摇杆或关闭摇杆滚动。 |
| `checkbox_gamepad_touchpad_as_mouse` | 将手柄触摸板滑动交给鼠标处理。关闭时优先发送手柄触摸事件。 |
| `checkbox_gamepad_motion_sensors` | 读取手柄加速度计或陀螺仪。Android 13 及以上支持，Android 12（API 31）仅尝试 Sony 和 Nintendo，API 32 跳过。 |
| `checkbox_gamepad_motion_fallback` | 玩家一的系统手柄没有可用体感数据源时，可改用手机的加速度计或陀螺仪。 |
| `checkbox_usb_driver` | 有 USB 主机能力时，`Game` 可绑定 `UsbDriverService`，接管兼容的 Xbox One、Xbox 360 手柄或接收器。 |
| `checkbox_usb_bind_all` | 开启内置 USB 驱动后，`shouldClaimDevice` 也尝试接管系统已识别的兼容设备，仍需 USB 授权。 |
| `checkbox_vibrate_fallback` | `handleRumble` 找到玩家一的实体手柄但无法驱动其振动时，改用手机振动。 |
| `seekbar_vibrate_fallback_strength` | 仅调节上述替代振动的强度，需要手机支持振幅控制。 |
| `checkbox_vibrate_osc` | `handleRumble` 收到玩家一的游戏振动、虚拟手柄活跃且无匹配实体手柄时让手机振动。虚拟按键的本地触感由控制中心单独管理。 |

## 高级设置

| 设置键 | 实际作用与条件 |
| --- | --- |
| `video_format` | `MediaCodecDecoderRenderer` 选择可用解码器，RTSP 协商编码。HEVC、AV1 优先选用且可回退，选 H.264 时仅声明该格式。 |
| `checkbox_enable_hdr` | `Game` 检查 HDR10 屏幕及 10 位解码。需主机支持对应编码并已启用 HDR 显示，H.264 不支持该路径。 |
| `checkbox_full_range` | `getPreferredColorRange` 通过 `encoderCscMode` 请求完整色阶，Sunshine 的 `video_colorspace.cpp` 读取范围标志。 |
| `checkbox_stretch_video` | `Game` 允许画面铺满屏幕，宽高比不同时可能变形。 |
| `frame_pacing` | 默认「低延迟优先」。选择「均衡 · 适时丢帧」后，按目标帧周期安排画面提交，显示停顿后有新帧可用时可跳过过期的已解码帧。参见[均衡帧同步](../engines/android-player/README.md)。 |
| `checkbox_reduce_refresh_rate` | 仅在均衡策略下改变 `Game.mayReduceRefreshRate` 的判断，允许请求较低的屏幕刷新率，最终由系统决定。 |
| `checkbox_unlock_fps` | `FlashLinkQualityDialog` 放宽按屏幕刷新率过滤的帧率选项，屏幕物理刷新率不变。 |
| `list_audio_config` | RTSP 协商立体声、5.1 或 7.1 声道，主机回环采集和 `AndroidAudioRenderer` 按声道数处理。环绕声需兼容的输出设备。 |
| `checkbox_enable_audiofx` | `AndroidAudioRenderer` 开放系统音效会话并跳过低延迟播放模式，可能增加声音延迟。 |
| `checkbox_enable_pip` | `Game.updatePipAutoEnter` 在离开已连接的播放器时请求进入画中画，需系统支持并授权。 |
| `flashlink_stream_status` | 和控制中心共用 `FlashLinkStreamStatus`，显示往返延迟、实际渲染帧率和弱网提示。 |

## 移除与升级兼容

| 原设置键或操作 | 处理依据 |
| --- | --- |
| `checkbox_enable_sops` | 不请求优化游戏。FlashLink 仅启动 Desktop，Windows 主机设置 `dd_configuration_option=disabled`，Sunshine 跳过按 SOPS 切换显示模式。 |
| `list_languages` | 忽略旧的 Moonlight 局部语言偏好，避免只改动原生页面。 |
| `checkbox_small_icon_mode` | 只改变旧设备和应用列表，FlashLink 主页由 Flutter 绘制。 |
| `checkbox_enable_perf_overlay` | 停用旧浮窗，保留用户已有的 `flashlink_stream_status` 选择。渲染帧率独立采样。 |
| `checkbox_enable_post_stream_toast` | 停用 `Game` 结束时的旧延迟统计提示。 |
| `checkbox_disable_warnings` | 忽略旧的警告屏蔽选项。弱网状态由 `FlashLinkGame.connectionStatusUpdate` 接管，保留必要的兼容提示。 |
| `checkbox_host_audio` | 不再单独展示。没有新路由值时，`FlashLinkAudio.route` 仍读取旧值，兼容原先的电脑播放选择。 |
| `checkbox_touchscreen_trackpad` | FlashLink 之前已改用 `flashlink_touchscreen_trackpad`，继续沿用这一选择，默认直接触控。 |
| `checkbox_show_onscreen_controls` | 不加载 Moonlight 屏幕控件。尚无新配置且旧开关开启时，`FlashLinkGamepadStore` 一次性迁入完整手柄预设，已有布局优先。 |
| `checkbox_only_show_L3R3` | 停用旧布局限制，避免影响虚拟手柄振动。按键显隐由「控制中心 → 虚拟操控」管理。 |
| `seekbar_osc_opacity` | 旧透明度只用于 Moonlight 叠层。新布局独立保存透明度。 |
| `ConfirmDeleteOscPreference`（无键） | 移除旧重置操作。新布局通过 `FlashLinkGamepadStore.resetLayout` 重置。 |
