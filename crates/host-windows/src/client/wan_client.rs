//! Client-side WAN bridge runner for paired streaming and one-time WAN pairing.
use super::identity::{cert_fingerprint, ClientIdentity};
use super::turn::PersonalTurnConfig;
use crate::wan_http::{self, Coordinator};
use crate::windows_job::KillOnClose;
use base64::{engine::general_purpose::STANDARD, Engine as _};
use flashlink_wan_signaling::{
    normalize_pair_code, unix_time, valid_sdp, Envelope, CLOCK_SKEW_SECS, MAX_DATA,
    UNPAIRED_HOST_SENTINEL,
};
use std::fs;
use std::io::{self, BufRead, BufReader};
use std::net::{Ipv4Addr, TcpListener, UdpSocket};
use std::os::windows::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc, Mutex,
};
use std::thread;
use std::time::{Duration, Instant};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum WanErrorKind {
    HostOffline,
    AuthRevoked,
    DirectConnectFailed,
    SignalingUnavailable,
    PairCodeInvalid,
}

#[derive(Debug)]
pub struct WanError {
    pub kind: WanErrorKind,
    pub message: String,
    pub detail: String,
}

impl WanError {
    fn new(kind: WanErrorKind, message: impl Into<String>, detail: impl Into<String>) -> Self {
        Self {
            kind,
            message: message.into(),
            detail: detail.into(),
        }
    }
}

pub struct WanLocatedPair {
    pub host_id: String,
    pub host_cert_der: Vec<u8>,
    pub host_name: String,
    #[allow(dead_code)]
    pub remote_base: u16,
}

pub struct WanBridgeSession {
    pub local_base: u16,
    pub remote_base: u16,
    pub route_label: String,
    pub is_relay: bool,
    signal_dir: PathBuf,
    child: Child,
    _job: KillOnClose,
    output: Option<thread::JoinHandle<()>>,
    trace: Arc<Mutex<Vec<String>>>,
}

impl WanBridgeSession {
    pub fn port_offset(&self) -> i32 {
        i32::from(self.local_base) - i32::from(self.remote_base)
    }

    pub fn diagnostic_summary(&self) -> String {
        self.trace
            .lock()
            .map(|events| events.join(" -> "))
            .unwrap_or_default()
    }
}

impl Drop for WanBridgeSession {
    fn drop(&mut self) {
        let _ = fs::write(self.signal_dir.join("stop"), []);
        let deadline = Instant::now() + Duration::from_secs(2);
        while Instant::now() < deadline {
            if self.child.try_wait().is_ok_and(|s| s.is_some()) {
                break;
            }
            thread::sleep(Duration::from_millis(25));
        }
        let _ = self.child.kill();
        let _ = self.child.wait();
        if let Some(h) = self.output.take() {
            let _ = h.join();
        }
        let _ = fs::remove_dir_all(&self.signal_dir);
    }
}

/// Choose a loopback base port for the client bridge that does not conflict with a local Sunshine host.
pub fn select_local_bridge_base(preferred_base: u16, allow_pair: bool) -> io::Result<u16> {
    if loopback_block_available(preferred_base, allow_pair) {
        return Ok(preferred_base);
    }
    for base in (51000u16..=58000u16).step_by(50) {
        if loopback_block_available(base, allow_pair) {
            return Ok(base);
        }
    }
    Err(io::Error::new(
        io::ErrorKind::AddrInUse,
        "本机回环端口不足，无法建立跨网桥接",
    ))
}

fn loopback_block_available(base: u16, allow_pair: bool) -> bool {
    let tcp_offsets: &[i32] = if allow_pair {
        &[-8, -5, 0, 21]
    } else {
        &[-8, -5, 21]
    };
    let mut tcp_guards = Vec::new();
    for &off in tcp_offsets {
        let Some(port) = u16::try_from(i32::from(base) + off).ok() else {
            return false;
        };
        let Ok(l) = TcpListener::bind((Ipv4Addr::LOCALHOST, port)) else {
            return false;
        };
        tcp_guards.push(l);
    }
    let mut udp_guards = Vec::new();
    for &off in &[9i32, 10, 11] {
        let Some(port) = u16::try_from(i32::from(base) + off).ok() else {
            return false;
        };
        let Ok(u) = UdpSocket::bind((Ipv4Addr::LOCALHOST, port)) else {
            return false;
        };
        udp_guards.push(u);
    }
    true
}

/// Open a paired WAN bridge session via the configured signaling coordinator.
#[allow(clippy::too_many_arguments)]
pub fn open_paired_session(
    state_dir: &Path,
    signal_config_dir: &Path,
    bridge_exe: &Path,
    identity: &ClientIdentity,
    host_id: &str,
    host_cert_der: &[u8],
    turn: Option<&PersonalTurnConfig>,
    wait_for_registration: bool,
    cancel: &AtomicBool,
) -> Result<WanBridgeSession, WanError> {
    let coordinator = Coordinator::load(signal_config_dir).map_err(|e| {
        WanError::new(
            WanErrorKind::SignalingUnavailable,
            "信令配置无效，请在设置中检查或恢复官方信令。",
            e.to_string(),
        )
    })?;
    let wan_id = identity.wan_identity().map_err(|e| {
        WanError::new(
            WanErrorKind::SignalingUnavailable,
            "无法加载客户端跨网签名身份。",
            e.to_string(),
        )
    })?;
    let session_id = super::gamestream::random_hex(16).map_err(|e| {
        WanError::new(
            WanErrorKind::SignalingUnavailable,
            "生成跨网会话编号失败。",
            e.to_string(),
        )
    })?;

    // Step 1: Locate paired host on coordinator.
    let locate_env = wan_id
        .sign("locate", host_id, wan_id.id(), &session_id, "")
        .map_err(|e| WanError::new(WanErrorKind::SignalingUnavailable, "签名定位请求失败。", e))?;
    let deadline = Instant::now() + Duration::from_secs(12);
    let locate_body = loop {
        match coordinator.exchange_json(&locate_env) {
            Ok(Some(body)) => break body,
            Err(e)
                if wait_for_registration
                    && wan_http::http_status(&e) == Some(404)
                    && Instant::now() < deadline
                    && !cancel.load(Ordering::Acquire) =>
            {
                thread::sleep(Duration::from_millis(350));
            }
            Err(e) => return Err(classify_signaling_error(&coordinator, &e, false)),
            Ok(None) => {
                return Err(WanError::new(
                    WanErrorKind::HostOffline,
                    "主机当前离线或未在当前信令服务在线。",
                    "locate returned 204",
                ))
            }
        }
    };
    let remote_base = locate_body
        .get("base")
        .and_then(|v| v.as_u64())
        .and_then(|v| u16::try_from(v).ok())
        .filter(|p| (1032..=65514).contains(p))
        .ok_or_else(|| {
            WanError::new(
                WanErrorKind::SignalingUnavailable,
                "信令服务返回了无效的主机端口。",
                locate_body.to_string(),
            )
        })?;

    let active_turn = resolve_personal_turn(&locate_body, turn)?;

    negotiate_bridge(
        state_dir,
        bridge_exe,
        &coordinator,
        &wan_id,
        host_id,
        host_cert_der,
        &session_id,
        remote_base,
        None,
        active_turn,
        cancel,
    )
}

/// Locate an unpaired host by its 8-character temporary pairing code, and open a temporary pairing bridge.
#[allow(clippy::too_many_arguments)]
pub fn open_pairing_session(
    state_dir: &Path,
    signal_config_dir: &Path,
    bridge_exe: &Path,
    identity: &ClientIdentity,
    raw_code: &str,
    turn: Option<&PersonalTurnConfig>,
    cancel: &AtomicBool,
) -> Result<(WanLocatedPair, WanBridgeSession), WanError> {
    let code = normalize_pair_code(raw_code).ok_or_else(|| {
        WanError::new(
            WanErrorKind::PairCodeInvalid,
            "配对码格式无效，请输入被控端显示的 8 位配对码。",
            "invalid pair code format",
        )
    })?;
    let coordinator = Coordinator::load(signal_config_dir).map_err(|e| {
        WanError::new(
            WanErrorKind::SignalingUnavailable,
            "信令配置无效，请在设置中检查或恢复官方信令。",
            e.to_string(),
        )
    })?;
    let wan_id = identity.wan_identity().map_err(|e| {
        WanError::new(
            WanErrorKind::SignalingUnavailable,
            "无法加载客户端跨网签名身份。",
            e.to_string(),
        )
    })?;
    let session_id = super::gamestream::random_hex(16).map_err(|e| {
        WanError::new(
            WanErrorKind::SignalingUnavailable,
            "生成跨网配对会话编号失败。",
            e.to_string(),
        )
    })?;

    // Step 1: Resolve pairing code to host identity & certificate.
    let locate_env = wan_id
        .sign(
            "pair-locate",
            UNPAIRED_HOST_SENTINEL,
            wan_id.id(),
            &session_id,
            &code,
        )
        .map_err(|e| WanError::new(WanErrorKind::SignalingUnavailable, "签名配对查询失败。", e))?;
    let locate_body = coordinator
        .exchange_json(&locate_env)
        .map_err(|e| classify_signaling_error(&coordinator, &e, true))?
        .ok_or_else(|| {
            WanError::new(
                WanErrorKind::PairCodeInvalid,
                "配对码无效或已过期，请在被控端重新生成。",
                "pair-locate returned 204",
            )
        })?;

    let host_id = locate_body
        .get("host")
        .and_then(|v| v.as_str())
        .filter(|s| s.len() == 64)
        .ok_or_else(|| {
            WanError::new(
                WanErrorKind::SignalingUnavailable,
                "信令返回的主机标识无效。",
                locate_body.to_string(),
            )
        })?
        .to_owned();
    let cert_b64 = locate_body
        .get("cert")
        .and_then(|v| v.as_str())
        .ok_or_else(|| {
            WanError::new(
                WanErrorKind::SignalingUnavailable,
                "信令返回的主机证书缺失。",
                locate_body.to_string(),
            )
        })?;
    let host_cert_der = STANDARD.decode(cert_b64).map_err(|e| {
        WanError::new(
            WanErrorKind::SignalingUnavailable,
            "无法解码主机证书。",
            e.to_string(),
        )
    })?;
    if cert_fingerprint(&host_cert_der) != host_id {
        return Err(WanError::new(
            WanErrorKind::SignalingUnavailable,
            "信令返回的主机证书与指纹不一致。",
            "host cert fingerprint mismatch",
        ));
    }
    let host_name = locate_body
        .get("name")
        .and_then(|v| v.as_str())
        .unwrap_or("Windows 电脑")
        .to_owned();
    let remote_base = locate_body
        .get("base")
        .and_then(|v| v.as_u64())
        .and_then(|v| u16::try_from(v).ok())
        .filter(|p| (1032..=65514).contains(p))
        .ok_or_else(|| {
            WanError::new(
                WanErrorKind::SignalingUnavailable,
                "信令返回的主机端口无效。",
                locate_body.to_string(),
            )
        })?;

    let active_turn = resolve_personal_turn(&locate_body, turn)?;

    let session = negotiate_bridge(
        state_dir,
        bridge_exe,
        &coordinator,
        &wan_id,
        &host_id,
        &host_cert_der,
        &session_id,
        remote_base,
        Some(&code),
        active_turn,
        cancel,
    )?;

    Ok((
        WanLocatedPair {
            host_id,
            host_cert_der,
            host_name,
            remote_base,
        },
        session,
    ))
}

fn resolve_personal_turn<'a>(
    locate_body: &serde_json::Value,
    saved: Option<&'a PersonalTurnConfig>,
) -> Result<Option<&'a PersonalTurnConfig>, WanError> {
    let Some(turn) = saved.filter(|t| t.enabled) else {
        return Ok(None);
    };
    let supported = locate_body
        .get("clientTurnSupported")
        .and_then(|v| v.as_bool())
        .unwrap_or(false);
    if !supported {
        if turn.relay_only {
            return Err(WanError::new(
                WanErrorKind::DirectConnectFailed,
                "被控端或当前信令服务端暂不支持自建 TURN 中继，请更新后重试。",
                "clientTurnSupported=false",
            ));
        }
        return Ok(None);
    }
    Ok(Some(turn))
}

fn decorate_offer_sdp(sdp: &str, using_personal_turn: bool) -> String {
    if !using_personal_turn {
        return sdp.to_owned();
    }
    let sep = if sdp.ends_with('\n') { "" } else { "\r\n" };
    format!("{sdp}{sep}a=x-flashlink-relay:1\r\na=x-flashlink-client-turn:1\r\n")
}

#[allow(clippy::too_many_arguments)]
fn negotiate_bridge(
    state_dir: &Path,
    bridge_exe: &Path,
    coordinator: &Coordinator,
    wan_id: &flashlink_wan_signaling::Identity,
    host_id: &str,
    host_cert_der: &[u8],
    session_id: &str,
    remote_base: u16,
    pair_code: Option<&str>,
    turn: Option<&PersonalTurnConfig>,
    cancel: &AtomicBool,
) -> Result<WanBridgeSession, WanError> {
    let allow_pair = pair_code.is_some();
    let using_turn = turn.is_some();
    let relay_only = turn.is_some_and(|t| t.relay_only);
    let local_base = select_local_bridge_base(remote_base, allow_pair).map_err(|e| {
        WanError::new(
            WanErrorKind::DirectConnectFailed,
            "本机回环端口不可用，无法启动跨网桥接。",
            e.to_string(),
        )
    })?;
    let signal_dir = state_dir.join(format!("wan-client-{session_id}"));
    fs::create_dir_all(&signal_dir).map_err(|e| {
        WanError::new(
            WanErrorKind::DirectConnectFailed,
            "无法创建跨网会话目录。",
            e.to_string(),
        )
    })?;
    if let Some(turn_cfg) = turn {
        let turn_bytes = serde_json::to_vec(&turn_cfg.to_bridge_json()).map_err(|e| {
            let _ = fs::remove_dir_all(&signal_dir);
            WanError::new(
                WanErrorKind::DirectConnectFailed,
                "序列化个人 TURN 中继配置失败。",
                e.to_string(),
            )
        })?;
        fs::write(signal_dir.join("turn.json"), &turn_bytes).map_err(|e| {
            let _ = fs::remove_dir_all(&signal_dir);
            WanError::new(
                WanErrorKind::DirectConnectFailed,
                "写入个人 TURN 中继配置失败。",
                e.to_string(),
            )
        })?;
    }

    let job = KillOnClose::new().map_err(|e| {
        let _ = fs::remove_dir_all(&signal_dir);
        WanError::new(
            WanErrorKind::DirectConnectFailed,
            "无法初始化跨网进程监视器。",
            e.to_string(),
        )
    })?;
    let mut cmd = Command::new(bridge_exe);
    cmd.args([
        "--role",
        "client",
        "--base",
        &remote_base.to_string(),
        "--local-base",
        &local_base.to_string(),
        "--signal-dir",
    ])
    .arg(&signal_dir)
    .args(["--stun", &coordinator.stun]);
    if let Some(alt) = &coordinator.stun_alternate {
        cmd.args(["--stun-alternate", alt]);
    }
    if allow_pair {
        cmd.args(["--allow-pair", "1"]);
    }
    let mut child = cmd
        .current_dir(&signal_dir)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .creation_flags(0x08000000)
        .spawn()
        .map_err(|e| {
            let _ = fs::remove_dir_all(&signal_dir);
            WanError::new(
                WanErrorKind::DirectConnectFailed,
                "启动跨网桥接引擎失败。",
                e.to_string(),
            )
        })?;
    if let Err(e) = job.attach(&child) {
        let _ = child.kill();
        let _ = child.wait();
        let _ = fs::remove_dir_all(&signal_dir);
        return Err(WanError::new(
            WanErrorKind::DirectConnectFailed,
            "挂载跨网进程监视器失败。",
            e.to_string(),
        ));
    }

    let trace = Arc::new(Mutex::new(Vec::<String>::new()));
    let trace_reader = trace.clone();
    let stdout = child.stdout.take().expect("piped bridge stdout");
    let output = thread::Builder::new()
        .name("FlashLink client WAN trace".into())
        .spawn(move || {
            let reader = BufReader::new(stdout);
            for line in reader.lines().map_while(Result::ok) {
                if let Ok(v) = serde_json::from_str::<serde_json::Value>(&line) {
                    if let Some(stage) = v
                        .get("stage")
                        .or_else(|| v.get("event"))
                        .and_then(|s| s.as_str())
                    {
                        if let Ok(mut list) = trace_reader.lock() {
                            if list.len() < 64 {
                                list.push(stage.to_owned());
                            }
                        }
                    }
                }
            }
        })
        .ok();

    let mut session = WanBridgeSession {
        local_base,
        remote_base,
        route_label: if relay_only {
            "自建 TURN 中继".into()
        } else {
            "跨网 P2P 直连".into()
        },
        is_relay: false,
        signal_dir: signal_dir.clone(),
        child,
        _job: job,
        output,
        trace: trace.clone(),
    };

    // Wait for local.sdp (candidate gathering).
    let raw_offer_sdp = wait_file(
        &mut session,
        "local.sdp",
        Duration::from_secs(35),
        MAX_DATA,
        cancel,
        "收集本机网络候选地址",
        using_turn,
        relay_only,
    )?;
    let offer_sdp = decorate_offer_sdp(&raw_offer_sdp, using_turn);
    if offer_sdp.len() > MAX_DATA || !valid_sdp(offer_sdp.as_bytes(), using_turn) {
        return Err(WanError::new(
            WanErrorKind::DirectConnectFailed,
            "本机网络候选地址无效。",
            session.diagnostic_summary(),
        ));
    }

    // Post offer / pair-offer.
    let (offer_op, offer_data, read_op, answer_op) = match pair_code {
        Some(code) => (
            "pair-offer",
            format!("{code}\n{offer_sdp}"),
            "pair-read",
            "pair-answer",
        ),
        None => ("offer", offer_sdp, "read", "answer"),
    };
    let offer_env = wan_id
        .sign(offer_op, host_id, wan_id.id(), session_id, &offer_data)
        .map_err(|e| WanError::new(WanErrorKind::SignalingUnavailable, "签名连接请求失败。", e))?;
    coordinator
        .exchange_json(&offer_env)
        .map_err(|e| classify_signaling_error(coordinator, &e, allow_pair))?;

    // Poll for host answer.
    let answer_deadline = Instant::now() + Duration::from_secs(60);
    let answer_env: Envelope = loop {
        check_alive(&mut session, cancel, "等待主机跨网应答", using_turn, relay_only)?;
        let read_env = wan_id
            .sign(read_op, host_id, wan_id.id(), session_id, "")
            .map_err(|e| WanError::new(WanErrorKind::SignalingUnavailable, "签名应答查询失败。", e))?;
        match coordinator.exchange_json(&read_env) {
            Ok(Some(json)) => {
                let env: Envelope = serde_json::from_value(json).map_err(|e| {
                    WanError::new(
                        WanErrorKind::SignalingUnavailable,
                        "解析主机应答失败。",
                        e.to_string(),
                    )
                })?;
                break env;
            }
            Ok(None) => {}
            Err(e) => return Err(classify_signaling_error(coordinator, &e, allow_pair)),
        }
        if Instant::now() >= answer_deadline {
            return Err(WanError::new(
                WanErrorKind::HostOffline,
                "等待主机跨网应答超时，请确认主机仍在线且未被休眠。",
                session.diagnostic_summary(),
            ));
        }
        thread::sleep(Duration::from_millis(1000));
    };

    // Cryptographically verify the host's answer against the pinned host certificate.
    let now = unix_time();
    if answer_env.op != answer_op
        || answer_env.host != host_id
        || answer_env.client != wan_id.id()
        || answer_env.session != session_id
        || now.abs_diff(answer_env.time) > CLOCK_SKEW_SECS
        || answer_env.verify(now).is_err()
    {
        return Err(WanError::new(
            WanErrorKind::AuthRevoked,
            "主机跨网应答签名验证失败，请确认两端系统时间正确并重试。",
            "invalid host answer signature",
        ));
    }
    let answer_cert = STANDARD.decode(&answer_env.cert).unwrap_or_default();
    if answer_cert != host_cert_der {
        return Err(WanError::new(
            WanErrorKind::AuthRevoked,
            "主机应答证书与目标主机不符。",
            "answer cert mismatch",
        ));
    }
    if !valid_sdp(answer_env.data.as_bytes(), false) {
        return Err(WanError::new(
            WanErrorKind::DirectConnectFailed,
            "主机返回了无效的跨网候选地址。",
            "invalid answer sdp",
        ));
    }

    // Hand remote SDP atomically to wan_bridge.
    let tmp_remote = signal_dir.join("answer.tmp");
    fs::write(&tmp_remote, answer_env.data.as_bytes())
        .and_then(|_| fs::rename(&tmp_remote, signal_dir.join("remote.sdp")))
        .map_err(|e| {
            WanError::new(
                WanErrorKind::DirectConnectFailed,
                "向跨网引擎写入应答失败。",
                e.to_string(),
            )
        })?;

    // Wait for ICE/DTLS channel readiness.
    let ready_timeout = if using_turn {
        Duration::from_secs(65)
    } else {
        Duration::from_secs(45)
    };
    let ready_text = wait_file(
        &mut session,
        "ready",
        ready_timeout,
        128,
        cancel,
        if relay_only {
            "通过自建 TURN 中继建立加密通道"
        } else {
            "与主机建立加密跨网通道"
        },
        using_turn,
        relay_only,
    )?;
    if ready_text.trim() != format!("127.0.0.1:{local_base}") {
        return Err(WanError::new(
            WanErrorKind::DirectConnectFailed,
            "跨网桥接端口校验失败。",
            ready_text,
        ));
    }
    let selected = fs::read_to_string(signal_dir.join("route")).unwrap_or_default();
    let route_key = selected.trim();
    if route_key == "relay" && !using_turn {
        return Err(WanError::new(
            WanErrorKind::DirectConnectFailed,
            "未启用个人中继，已拒绝意外的中继线路。",
            route_key,
        ));
    }
    if relay_only && route_key != "relay" {
        return Err(WanError::new(
            WanErrorKind::DirectConnectFailed,
            "已设为始终使用自建中继，但当前通道未经过中继服务器。",
            route_key,
        ));
    }
    session.is_relay = route_key == "relay";
    session.route_label = match route_key {
        "relay" => "自建 TURN 中继".into(),
        "ipv6" => "跨网 IPv6 直连".into(),
        "direct" | "ipv4" | "srflx" | "prflx" | "host" => "跨网 P2P 直连".into(),
        _ => "跨网 P2P 直连".into(),
    };
    Ok(session)
}

fn check_alive(
    session: &mut WanBridgeSession,
    cancel: &AtomicBool,
    stage: &str,
    using_turn: bool,
    relay_only: bool,
) -> Result<(), WanError> {
    if cancel.load(Ordering::Acquire) {
        return Err(WanError::new(
            WanErrorKind::DirectConnectFailed,
            "已取消连接。",
            "cancelled",
        ));
    }
    if let Ok(Some(status)) = session.child.try_wait() {
        let diag = session.diagnostic_summary();
        let detail = if diag.is_empty() {
            format!("bridge exited with {status}")
        } else {
            format!("{diag} (exit={status})")
        };
        let hint = if relay_only {
            "已设为始终使用自建 TURN 中继，但未能通过中继建立连接。请检查 TURN 地址、用户名、密码及服务器 UDP 端口放行情况。"
        } else if using_turn {
            "未能建立跨网通道。请检查自建 TURN 地址、凭据及服务器 UDP 监听与中继端口段是否放行。"
        } else if diag.contains("stun_mapping_changed") {
            "检测到当前网络为对称型 NAT，纯 P2P 打洞未能建立直连。可切换网络、开启路由器 UPnP，或在「设置 → 自建 TURN 中继」配置个人中继后重试。"
        } else {
            "主机在线，但当前网络环境无法建立点对点直连（受 NAT 类型或防火墙限制）。可在「设置 → 自建 TURN 中继」配置个人中继后重试。"
        };
        return Err(WanError::new(
            WanErrorKind::DirectConnectFailed,
            format!("{stage}失败：{hint}"),
            detail,
        ));
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn wait_file(
    session: &mut WanBridgeSession,
    name: &str,
    timeout: Duration,
    limit: usize,
    cancel: &AtomicBool,
    stage: &str,
    using_turn: bool,
    relay_only: bool,
) -> Result<String, WanError> {
    let path = session.signal_dir.join(name);
    let deadline = Instant::now() + timeout;
    while !path.is_file() {
        check_alive(session, cancel, stage, using_turn, relay_only)?;
        if Instant::now() >= deadline {
            let diag = session.diagnostic_summary();
            let hint = if relay_only {
                "已设为始终使用自建 TURN 中继，连接超时。请检查 TURN 服务器地址、凭据及 UDP 端口放行。"
            } else if using_turn {
                "跨网直连与自建 TURN 中继均超时，请检查 TURN 配置和服务器 UDP 防火墙。"
            } else if diag.contains("stun_mapping_changed") {
                "检测到对称型 NAT，纯 P2P 无法建立直连。可在「设置 → 自建 TURN 中继」配置个人中继后重试。"
            } else {
                "网络 NAT 打洞超时，无法建立点对点通道。可在「设置 → 自建 TURN 中继」配置个人中继后重试。"
            };
            return Err(WanError::new(
                WanErrorKind::DirectConnectFailed,
                format!("{stage}超时：{hint}"),
                diag,
            ));
        }
        thread::sleep(Duration::from_millis(80));
    }
    let bytes = fs::read(&path).map_err(|e| {
        WanError::new(
            WanErrorKind::DirectConnectFailed,
            format!("读取跨网状态文件 {name} 失败。"),
            e.to_string(),
        )
    })?;
    if bytes.len() > limit {
        return Err(WanError::new(
            WanErrorKind::DirectConnectFailed,
            "跨网协商数据超出限制。",
            format!("{} bytes", bytes.len()),
        ));
    }
    String::from_utf8(bytes).map_err(|e| {
        WanError::new(
            WanErrorKind::DirectConnectFailed,
            "跨网协商数据编码无效。",
            e.to_string(),
        )
    })
}

fn classify_signaling_error(coordinator: &Coordinator, err: &io::Error, is_pair: bool) -> WanError {
    match wan_http::http_status(err) {
        Some(404) if is_pair => WanError::new(
            WanErrorKind::PairCodeInvalid,
            "配对码无效、已使用或已过期，请在被控端重新生成。",
            "HTTP 404",
        ),
        Some(404) => WanError::new(
            WanErrorKind::HostOffline,
            "主机当前离线，或本机授权已在主机端被撤销。请确认主机在线、两端使用相同信令服务；若授权已失效请重新配对。",
            "HTTP 404",
        ),
        Some(401) => WanError::new(
            WanErrorKind::AuthRevoked,
            "跨网身份校验失败。请检查两端系统时间是否准确，并确认设备配对仍有效。",
            "HTTP 401",
        ),
        Some(429) => WanError::new(
            WanErrorKind::SignalingUnavailable,
            "信令请求过于频繁，请稍后再试。",
            "HTTP 429",
        ),
        Some(code) => WanError::new(
            WanErrorKind::SignalingUnavailable,
            format!("信令服务返回异常状态（HTTP {code}），请确认信令服务端已更新。"),
            format!("HTTP {code}"),
        ),
        None => WanError::new(
            WanErrorKind::SignalingUnavailable,
            format!("无法连接信令服务器 {}，请检查网络连接。", coordinator.authority()),
            err.to_string(),
        ),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decorate_offer_sdp_matches_personal_turn_contract() {
        let base = "v=0\r\nm=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\na=candidate:1 1 UDP 1 192.0.2.1 12345 typ relay\r\n";
        let plain = decorate_offer_sdp(base, false);
        assert_eq!(plain, base);
        assert!(!valid_sdp(plain.as_bytes(), false));

        let with_turn = decorate_offer_sdp(base, true);
        assert!(flashlink_wan_signaling::uses_personal_turn(&with_turn));
        assert!(valid_sdp(with_turn.as_bytes(), true));
    }

    #[test]
    fn resolve_personal_turn_respects_enabled_and_relay_only() {
        let cfg = PersonalTurnConfig {
            host: "turn.example.org".into(),
            port: 3478,
            username: "u".into(),
            password: "p".into(),
            enabled: true,
            relay_only: false,
        };
        let supported = serde_json::json!({"base": 47989, "clientTurnSupported": true});
        let legacy = serde_json::json!({"base": 47989});

        assert!(resolve_personal_turn(&supported, Some(&cfg)).unwrap().is_some());
        assert!(resolve_personal_turn(&legacy, Some(&cfg)).unwrap().is_none());

        let forced = PersonalTurnConfig {
            relay_only: true,
            ..cfg
        };
        assert!(resolve_personal_turn(&supported, Some(&forced)).unwrap().is_some());
        assert!(resolve_personal_turn(&legacy, Some(&forced)).is_err());
    }
}
