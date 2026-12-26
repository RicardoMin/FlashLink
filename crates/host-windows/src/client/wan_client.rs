//! Client-side WAN signaling for paired streaming and one-time WAN pairing.
mod pair;
mod paired;
use super::identity::ClientIdentity;
use super::turn::PersonalTurnConfig;
#[cfg(any(test, feature = "native-ice"))]
use crate::wan_http;
#[cfg(feature = "native-ice")]
use crate::wan_http::Coordinator;
#[cfg(feature = "native-ice")]
use base64::{engine::general_purpose::STANDARD, Engine as _};
#[cfg(feature = "native-ice")]
use flashlink_client::quic_tunnel::{failure_from_tunnel, IceConnect};
#[cfg(any(test, feature = "native-ice"))]
use flashlink_client::transport::{Carrier, Link, Path as NetworkPath};
use flashlink_client::{
    quic_tunnel::QuicTunnel,
    session::{Failure, Request},
};
#[cfg(feature = "native-ice")]
use flashlink_wan_signaling::{
    normalize_pair_code, unix_time, Envelope, CLOCK_SKEW_SECS, UNPAIRED_HOST_SENTINEL,
};
pub(super) use pair::{open_pairing_session, PairTunnel};
pub(super) use paired::{open_paired_session, PairedRequest, PairedTunnel};
#[cfg(any(test, feature = "native-ice"))]
use std::io;
#[cfg(feature = "native-ice")]
use std::net::{Ipv4Addr, TcpListener, UdpSocket};
use std::path::Path;
use std::sync::Arc;
#[cfg(any(test, feature = "native-ice"))]
use std::time::Duration;
#[cfg(feature = "native-ice")]
use std::time::Instant;

pub use flashlink_client::transport::{ChannelError as WanError, ChannelErrorKind as WanErrorKind};
pub struct WanLocatedPair {
    pub host_id: String,
    pub host_cert_der: Vec<u8>,
    pub host_name: String,
    #[cfg(feature = "native-ice")]
    pub remote_base: u16,
}

#[cfg(any(test, feature = "native-ice"))]
fn verify_link(link: Link, relay: bool) -> Result<(), Failure> {
    let expected = if relay {
        NetworkPath::Relay
    } else {
        NetworkPath::IceDirect
    };
    if link.carrier != Carrier::QuicV2 || link.path != expected {
        return Err(Failure::Protocol(
            "QUIC 通道与指定的中继策略不一致。".into(),
        ));
    }
    Ok(())
}

fn tunnel_summary(tunnel: &QuicTunnel) -> String {
    format!(
        "{} ice_mapping={} {}",
        tunnel.stats(),
        tunnel.ice_mapping(),
        tunnel.path_metrics().unwrap_or_default()
    )
}

#[cfg(not(feature = "native-ice"))]
fn unavailable() -> Failure {
    Failure::Setup("此版本未启用 QUIC 跨网连接。请使用包含原生 ICE 组件的版本。".into())
}

/// Avoid the loopback ports already used by a local Sunshine host.
#[cfg(feature = "native-ice")]
fn select_local_base(preferred_base: u16, allow_pair: bool) -> io::Result<u16> {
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
        "本机回环端口不足，无法建立跨网隧道",
    ))
}

#[cfg(feature = "native-ice")]
fn loopback_block_available(base: u16, allow_pair: bool) -> bool {
    let tcp_offsets: &[i32] = if allow_pair {
        &[-8, -5, 0]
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
    if allow_pair {
        return true;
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

#[cfg(feature = "native-ice")]
fn signal(
    cancel: &Request,
    coordinator: &Coordinator,
    envelope: &Envelope,
) -> io::Result<Option<serde_json::Value>> {
    exchange(cancel, || {
        coordinator.exchange_json_guarded(
            envelope,
            |host, port| cancel.resolve(host, port),
            |limit| {
                cancel
                    .timeout(limit)
                    .map_err(|_| io::ErrorKind::Interrupted.into())
            },
            |socket| {
                let socket = socket.try_clone()?;
                cancel
                    .pending(move || {
                        let _ = socket.shutdown(std::net::Shutdown::Both);
                    })
                    .map_err(|_| io::ErrorKind::Interrupted.into())
            },
        )
    })
}

// Keep a single signed session across transient losses, especially after
// pair-offer has claimed a one-time code but its acknowledgement was lost.
#[cfg(any(test, feature = "native-ice"))]
fn exchange<T>(cancel: &Request, mut send: impl FnMut() -> io::Result<T>) -> io::Result<T> {
    if cancel.check().is_err() {
        return Err(io::ErrorKind::Interrupted.into());
    }
    match send() {
        Err(err)
            if matches!(
                err.kind(),
                io::ErrorKind::ConnectionReset
                    | io::ErrorKind::ConnectionAborted
                    | io::ErrorKind::BrokenPipe
                    | io::ErrorKind::UnexpectedEof
                    | io::ErrorKind::TimedOut
                    | io::ErrorKind::WouldBlock
                    | io::ErrorKind::NotConnected
            ) && cancel.check().is_ok() =>
        {
            cancel
                .wait(Duration::from_millis(300))
                .map_err(|_| io::ErrorKind::Interrupted)?;
            send()
        }
        result => result,
    }
}

// A new authorization may miss an in-flight host poll and its first retry.
// Leave room for two 9 s poll intervals and a slow response. Space out lookups
// because the coordinator charges a higher rate-limit cost for each locate.
#[cfg(any(test, feature = "native-ice"))]
use flashlink_client::pairing::registration_retry_delay;

#[cfg(feature = "native-ice")]
fn locate(
    coordinator: &Coordinator,
    wan_id: &flashlink_wan_signaling::Identity,
    host_id: &str,
    session_id: &str,
    wait_for_registration: bool,
    cancel: &Request,
    progress: &dyn Fn(&str),
) -> Result<(serde_json::Value, u16), WanError> {
    let locate_env = wan_id
        .sign("locate", host_id, wan_id.id(), session_id, "")
        .map_err(signing_failure)?;
    let started = Instant::now();
    let locate_body = loop {
        match signal(cancel, coordinator, &locate_env) {
            Ok(Some(body)) => break body,
            Err(e) => {
                let Some(delay) = registration_retry_delay(
                    wait_for_registration,
                    wan_http::http_status(&e),
                    started.elapsed(),
                ) else {
                    return Err(classify_signaling_error(&e, false));
                };
                if cancel.check().is_err() {
                    return Err(classify_signaling_error(&e, false));
                }
                progress("配对已完成，正在等待被控电脑更新授权信息…");
                if cancel.wait(delay).is_err() {
                    return Err(classify_signaling_error(&e, false));
                }
            }
            Ok(None) => {
                return Err(WanError::new(
                    WanErrorKind::HostOffline,
                    "未找到被控电脑。请确认对方已开启「允许其他设备连接本机」，并检查两端的信令服务器是否一致。",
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
                "被控电脑的连接端口无效。请检查对方的串流服务。",
                "locate_invalid_port",
            )
        })?;

    Ok((locate_body, remote_base))
}

// Older coordinators ignore the answer wait header. Front-load a few reads
// for them, then return to the original cadence. Pairing codes are unchanged.
#[cfg(any(test, feature = "native-ice"))]
fn answer_delay(pairing: bool, empty_reads: usize) -> Duration {
    let ms = match (pairing, empty_reads) {
        (false, 0) => 150,
        (false, 1) => 350,
        (false, 2) => 650,
        _ => 1000,
    };
    Duration::from_millis(ms)
}

#[cfg(feature = "native-ice")]
struct SignedAnswer {
    envelope: Envelope,
    offer_ms: u128,
    answer_ms: u128,
}

#[cfg(feature = "native-ice")]
fn signed_answer(
    coordinator: &Coordinator,
    wan_id: &flashlink_wan_signaling::Identity,
    host_cert_der: &[u8],
    offer_env: &Envelope,
    cancel: &Request,
    progress: &dyn Fn(&str),
) -> Result<SignedAnswer, WanError> {
    let allow_pair = offer_env.op == "pair-offer";
    let (read_op, answer_op) = if allow_pair {
        ("pair-read", "pair-answer")
    } else {
        ("read", "answer")
    };
    let host_id = offer_env.host.as_str();
    let session_id = offer_env.session.as_str();
    let submitted = Instant::now();
    signal(cancel, coordinator, offer_env).map_err(|e| classify_signaling_error(&e, allow_pair))?;
    let accepted = Instant::now();

    progress("已发送连接请求，正在等待被控电脑响应…");
    // Poll for host answer.
    let answer_deadline = accepted + Duration::from_secs(60);
    let mut empty_reads = 0;
    let answer_env: Envelope = loop {
        cancel.check().map_err(|_| {
            WanError::new(
                WanErrorKind::ConnectionSetupFailed,
                "已取消连接。",
                "cancelled",
            )
        })?;
        let read_env = wan_id
            .sign(read_op, host_id, wan_id.id(), session_id, "")
            .map_err(signing_failure)?;
        match signal(cancel, coordinator, &read_env) {
            Ok(Some(json)) => {
                let env: Envelope = serde_json::from_value(json).map_err(|_| {
                    WanError::new(
                        WanErrorKind::SignalingUnavailable,
                        "无法识别被控电脑的响应。请检查两端的 FlashLink 版本。",
                        "invalid_answer",
                    )
                })?;
                break env;
            }
            Ok(None) => {}
            Err(e) => return Err(classify_signaling_error(&e, allow_pair)),
        }
        if Instant::now() >= answer_deadline {
            return Err(WanError::new(
                WanErrorKind::HostOffline,
                "等待被控电脑响应超时。请确认对方已唤醒，且 FlashLink 正在运行。",
                "answer_timeout",
            ));
        }
        let _ = cancel.wait(answer_delay(allow_pair, empty_reads));
        empty_reads += 1;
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
            "无法验证被控电脑的响应。请检查两端的系统时间后重试。",
            "invalid host answer signature",
        ));
    }
    let answer_cert = STANDARD.decode(&answer_env.cert).unwrap_or_default();
    if answer_cert != host_cert_der {
        return Err(WanError::new(
            WanErrorKind::AuthRevoked,
            "被控电脑的证书与预期不符，已停止连接。请核实设备身份。",
            "answer cert mismatch",
        ));
    }
    Ok(SignedAnswer {
        envelope: answer_env,
        offer_ms: accepted.duration_since(submitted).as_millis(),
        answer_ms: accepted.elapsed().as_millis(),
    })
}

// Retain the nonce only for this redemption. A retry after claiming the code
// cannot change the transport, client identity or signed session.
#[cfg(feature = "native-ice")]
struct PairLocation {
    host: WanLocatedPair,
    response: serde_json::Value,
    code: String,
    session_id: String,
    coordinator: Coordinator,
    wan_id: flashlink_wan_signaling::Identity,
}

#[cfg(feature = "native-ice")]
fn locate_pair(
    signal_config_dir: &Path,
    identity: &ClientIdentity,
    raw_code: &str,
    cancel: &Request,
) -> Result<PairLocation, WanError> {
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
            "无法读取信令配置。请在设置中检查信令服务器或恢复官方信令。",
            wan_http::failure_category(&e),
        )
    })?;
    let wan_id = identity.wan_identity().map_err(|e| {
        WanError::new(
            WanErrorKind::ConnectionSetupFailed,
            "无法读取本机身份信息，请重启 FlashLink 后重试。",
            e.to_string(),
        )
    })?;
    let session_id = super::gamestream::random_hex(16).map_err(|e| {
        WanError::new(
            WanErrorKind::ConnectionSetupFailed,
            "无法创建配对请求，请重试。",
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
        .map_err(signing_failure)?;
    let locate_body = signal(cancel, &coordinator, &locate_env)
        .map_err(|e| classify_signaling_error(&e, true))?
        .ok_or_else(|| {
            WanError::new(
                WanErrorKind::PairCodeInvalid,
                "未找到对应的电脑。请核对配对码和两端的信令服务器设置。",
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
                "无法识别被控电脑。请重新发起配对。",
                "pair_locate_invalid_host",
            )
        })?
        .to_owned();
    let cert_b64 = locate_body
        .get("cert")
        .and_then(|v| v.as_str())
        .ok_or_else(|| {
            WanError::new(
                WanErrorKind::SignalingUnavailable,
                "未收到被控电脑的证书。请重新发起配对。",
                "pair_locate_missing_certificate",
            )
        })?;
    let host_cert_der = STANDARD.decode(cert_b64).map_err(|e| {
        WanError::new(
            WanErrorKind::SignalingUnavailable,
            "无法解码主机证书。",
            e.to_string(),
        )
    })?;
    if flashlink_client::pairing::verify_certificate(&host_id, &host_cert_der).is_err() {
        return Err(WanError::new(
            WanErrorKind::AuthRevoked,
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
                "被控电脑的连接端口无效。请检查对方的串流服务。",
                "pair_locate_invalid_port",
            )
        })?;

    Ok(PairLocation {
        host: WanLocatedPair {
            host_id,
            host_cert_der,
            host_name,
            remote_base,
        },
        response: locate_body,
        code,
        session_id,
        coordinator,
        wan_id,
    })
}

// Missing keys indicate pre-extension peers. A malformed declaration never
// authorizes changing the carrier, even during a single-use pairing exchange.
#[cfg(any(test, feature = "native-ice"))]
fn capability_flag(
    location: &serde_json::Value,
    name: &str,
) -> Result<bool, flashlink_client::session::Failure> {
    match location.get(name) {
        None => Ok(false),
        Some(serde_json::Value::Bool(value)) => Ok(*value),
        _ => Err(flashlink_client::session::Failure::Protocol(
            "信令服务器返回的传输能力无效。".into(),
        )),
    }
}

#[cfg(feature = "native-ice")]
fn signing_failure(detail: String) -> WanError {
    WanError::new(
        WanErrorKind::ConnectionSetupFailed,
        "无法为本次请求签名，请重启 FlashLink 后重试。",
        detail,
    )
}

#[cfg(any(test, feature = "native-ice"))]
fn classify_signaling_error(err: &io::Error, is_pair: bool) -> WanError {
    match wan_http::http_status(err) {
        Some(404) if is_pair => WanError::new(
            WanErrorKind::PairCodeInvalid,
            "无法使用此配对码。请核对输入的内容，并确认两端使用同一台信令服务器。",
            "HTTP 404",
        ),
        Some(404) => WanError::new(
            WanErrorKind::HostOffline,
            "请确认被控电脑在线、两端使用同一台信令服务器，并检查本机是否仍在对方的「已授权设备」中。",
            "HTTP 404",
        ),
        Some(401) => WanError::new(
            WanErrorKind::AuthRevoked,
            "信令服务器无法验证本次请求。请检查两端的系统时间和信令设置。",
            "HTTP 401",
        ),
        Some(429) => WanError::new(
            WanErrorKind::SignalingUnavailable,
            "信令请求过于频繁，请稍后再试。",
            "HTTP 429",
        ),
        Some(code) => WanError::new(
            WanErrorKind::SignalingUnavailable,
            format!("信令服务器未能处理请求（HTTP {code}）。请稍后重试，如仍失败请检查信令设置。"),
            format!("HTTP {code}"),
        ),
        None => WanError::new(
            match err.kind() {
                io::ErrorKind::TimedOut | io::ErrorKind::WouldBlock
                | io::ErrorKind::ConnectionReset | io::ErrorKind::ConnectionAborted
                | io::ErrorKind::NotConnected | io::ErrorKind::ConnectionRefused
                | io::ErrorKind::BrokenPipe | io::ErrorKind::UnexpectedEof => WanErrorKind::Network,
                _ => WanErrorKind::SignalingUnavailable,
            },
            "无法连接信令服务器。请检查网络连接和信令设置后重试。",
            wan_http::failure_category(err),
        ),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_the_requested_quic_path_can_be_reported_as_connected() {
        for relay in [true, false] {
            for path in [
                NetworkPath::Relay,
                NetworkPath::IceDirect,
                NetworkPath::Unknown,
                NetworkPath::DirectUdp,
            ] {
                let expected = if relay {
                    NetworkPath::Relay
                } else {
                    NetworkPath::IceDirect
                };
                let mut link = Link {
                    path,
                    carrier: Carrier::QuicV2,
                };
                assert_eq!(verify_link(link, relay).is_ok(), path == expected);
                link.carrier = Carrier::Native;
                assert!(verify_link(link, relay).is_err());
            }
        }
    }

    #[cfg(not(feature = "native-ice"))]
    #[test]
    fn developer_build_fails_before_signaling_for_both_entry_points() {
        let dir =
            std::env::temp_dir().join(format!("flashlink-unavailable-{}", std::process::id()));
        let identity = crate::client::identity::load_or_create(&dir).unwrap();
        let cancel = Request::default();
        let progress = |_: &str| panic!("network activity without ICE");
        let pair = open_pairing_session(&dir, &identity, "", None, &cancel, &progress);
        assert_eq!(pair.err(), Some(unavailable()));
        let paired = open_paired_session(PairedRequest {
            signal_config_dir: &dir,
            identity: &identity,
            host_id: "",
            host_cert_der: &[],
            turn: None,
            wait_for_registration: false,
            cancel: &cancel,
            progress: &progress,
        });
        assert_eq!(paired.err(), Some(unavailable()));
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn empty_reads_back_off_and_pairing_keeps_its_cadence() {
        assert_eq!(
            [0, 1, 2, 3, 60].map(|n| answer_delay(false, n).as_millis()),
            [150, 350, 650, 1000, 1000]
        );
        for n in 0..5 {
            assert_eq!(answer_delay(true, n), Duration::from_secs(1));
        }
    }

    #[test]
    fn forced_relay_after_lan_consent_waits_for_the_new_grant() {
        use super::super::{pairing::Next, ConnectionPlan};
        let plan = ConnectionPlan::new(Some(Next::VerifyLan), true);
        assert!(plan.bridge_only);
        assert!(
            registration_retry_delay(plan.wait_for_registration, Some(404), Duration::ZERO)
                .is_some()
        );
        assert!(!ConnectionPlan::new(Some(Next::VerifyLan), false).bridge_only);
        assert!(ConnectionPlan::new(Some(Next::OpenPairedBridge), false).bridge_only);
        assert!(!ConnectionPlan::new(None, true).wait_for_registration);
    }

    #[test]
    fn only_new_pairings_wait_for_delayed_registration() {
        let delay = |secs| registration_retry_delay(true, Some(404), Duration::from_secs(secs));
        assert!(delay(0).unwrap() < delay(18).unwrap());
        assert_eq!(delay(29), Some(Duration::from_secs(1)));
        assert_eq!(delay(30), None);
        assert_eq!(
            registration_retry_delay(false, Some(404), Duration::ZERO),
            None
        );
        for status in [None, Some(401), Some(429), Some(500)] {
            assert_eq!(registration_retry_delay(true, status, Duration::ZERO), None);
        }
    }

    #[test]
    fn retry_transient_transport_loss_once_but_not_bad_responses_or_cancellation() {
        let cancel = Request::default();
        let mut attempts = 0;
        let reply = exchange(&cancel, || {
            attempts += 1;
            if attempts == 1 {
                Err(io::ErrorKind::ConnectionReset.into())
            } else {
                Ok("same session")
            }
        });
        assert_eq!(reply.unwrap(), "same session");
        assert_eq!(attempts, 2);
        let _ = exchange::<()>(&cancel, || {
            attempts += 1;
            Err(io::ErrorKind::InvalidData.into())
        });
        assert_eq!(attempts, 3);
        cancel.cancel();
        assert!(exchange::<()>(&cancel, || panic!("cancelled")).is_err());
    }

    #[test]
    fn signaling_errors_do_not_echo_endpoints_in_copyable_diagnostics() {
        let error = io::Error::new(io::ErrorKind::TimedOut, "TLS to 192.0.2.42:8443");
        for pairing in [true, false] {
            let failure = classify_signaling_error(&error, pairing);
            assert_eq!(failure.detail, "timeout");
            assert!(!failure.message.contains("192.0.2.42"));
            assert!(!failure.message.contains("8443"));
        }
    }
}
