// SPDX-License-Identifier: GPL-3.0-only
//! The Windows paired WAN entry point. Pairing codes never enter this module.
#[cfg(all(test, feature = "native-ice"))]
mod probe;

use super::*;
use flashlink_client::transport::Channel;
#[cfg(feature = "native-ice")]
use flashlink_client::transport::Link;
#[cfg(feature = "native-ice")]
use flashlink_wan_tunnel::TunnelError;
#[cfg(any(test, feature = "native-ice"))]
use wan_http::PairedCapabilities;

pub(in crate::client) struct PairedTunnel {
    pub local_base: u16,
    pub port_offset: i32,
    tunnel: Arc<QuicTunnel>,
    pub selection: String,
    first_frame: std::sync::OnceLock<String>,
}

impl PairedTunnel {
    pub fn mark_first_frame(&self, timing: String) {
        let _ = self.first_frame.set(timing);
    }

    pub fn diagnostic_summary(&self) -> String {
        let trace = tunnel_summary(&self.tunnel);
        match self.first_frame.get() {
            Some(frame) => format!("{} {trace} {frame}", self.selection),
            None => format!("{} {trace}", self.selection),
        }
    }

    // A player or loopback HTTPS failure may be a consequence of a terminal
    // tunnel error. Never let a secondary socket reset authorize a new route.
    pub fn failure(&self) -> Option<Failure> {
        #[cfg(not(feature = "native-ice"))]
        return None;
        #[cfg(feature = "native-ice")]
        self.tunnel.close_reason().map(|error| match error {
            TunnelError::Timeout | TunnelError::Network => {
                Failure::Transport("QUIC 网络连接中断。".into())
            }
            TunnelError::Identity | TunnelError::Revoked | TunnelError::Cancelled => {
                failure_from_tunnel(error, false)
            }
            _ => Failure::Protocol("QUIC 通道已终止，请检查两端的授权和连接设置。".into()),
        })
    }

    pub fn check_result<T>(&self, result: Result<T, Failure>) -> Result<T, Failure> {
        match result {
            Err(Failure::Transport(_)) | Err(Failure::Interrupted(_)) => {
                if let Some(error) = self.failure() {
                    return Err(error);
                }
                result
            }
            _ => result,
        }
    }
}

#[cfg(any(test, feature = "native-ice"))]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Plan {
    Direct { backup: bool },
    Relay,
}

#[cfg(any(test, feature = "native-ice"))]
impl Plan {
    // Only shorten nomination if a fresh personal TURN offer is possible.
    fn can_handoff(self) -> bool {
        matches!(self, Self::Direct { backup: true })
    }
}

// A relay backup is optional during initial direct nomination, mandatory
// after a silent attempt and when the user explicitly requires it.
#[cfg(any(test, feature = "native-ice"))]
fn plan(
    location: &serde_json::Value,
    turn: Option<&PersonalTurnConfig>,
    handoff: bool,
    capabilities: impl FnOnce() -> Result<PairedCapabilities, Failure>,
) -> Result<Plan, Failure> {
    let flag = |name| capability_flag(location, name);
    let ice = flag("pairedQuicIceV1")?;
    let relay = flag("pairedQuicIceTurnV1")?;
    let client_turn = flag("clientTurnSupported")?;
    let host_turn = flag("relaySupported")?;
    let only = flag("pairedQuicOnlyV1")?;
    let audio = flag("pairedQuicAudioV1")?;
    if (only || audio) && !(ice && relay && client_turn && host_turn) {
        return Err(Failure::Protocol("主机的 QUIC 能力声明不完整。".into()));
    }
    let forced = handoff || turn.is_some_and(|t| t.relay_only);
    let can_relay = relay && client_turn && host_turn;
    if forced && turn.is_none() {
        return Err(Failure::Setup("个人中继设置已改变，请重新连接。".into()));
    }
    if (forced && !can_relay) || (!forced && !ice) {
        return Err(Failure::Setup(if forced {
            "被控电脑或信令服务器不支持 QUIC 个人中继。请更新对应版本。".into()
        } else {
            "被控电脑或信令服务器不支持 QUIC 跨网直连。请更新对应版本，或改用局域网连接。".into()
        }));
    }
    let caps = capabilities()?;
    if (forced && !caps.relay) || (!forced && !caps.ice) {
        return Err(Failure::Setup(
            "信令服务器不支持所需的 QUIC 连接方式。请更新信令服务或切换服务器。".into(),
        ));
    }
    Ok(if forced {
        Plan::Relay
    } else {
        Plan::Direct {
            backup: turn.is_some() && can_relay && caps.relay,
        }
    })
}

#[cfg_attr(not(feature = "native-ice"), allow(dead_code))]
pub(in crate::client) struct PairedRequest<'a> {
    pub signal_config_dir: &'a Path,
    pub identity: &'a ClientIdentity,
    pub host_id: &'a str,
    pub host_cert_der: &'a [u8],
    pub turn: Option<&'a PersonalTurnConfig>,
    pub wait_for_registration: bool,
    pub cancel: &'a Request,
    pub progress: &'a dyn Fn(&str),
}

#[cfg(feature = "native-ice")]
fn capabilities(
    coordinator: &Coordinator,
    cancel: &Request,
) -> Result<PairedCapabilities, Failure> {
    let result = exchange(cancel, || {
        coordinator.paired_capabilities_guarded(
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
    });
    cancel.check()?;
    result.map_err(|e| Failure::Channel(classify_signaling_error(&e, false)))
}

pub(in crate::client) fn open_paired_session(
    req: PairedRequest<'_>,
) -> Result<Channel<PairedTunnel>, Failure> {
    req.cancel.check()?;
    #[cfg(not(feature = "native-ice"))]
    return Err(unavailable());
    #[cfg(feature = "native-ice")]
    {
        let started = Instant::now();
        let coordinator = Coordinator::load(req.signal_config_dir).map_err(|e| {
            Failure::Channel(WanError::new(
                WanErrorKind::SignalingUnavailable,
                "无法读取信令配置。请在设置中检查信令服务器或恢复官方信令。",
                wan_http::failure_category(&e),
            ))
        })?;
        let wan_id = req.identity.wan_identity().map_err(|_| Failure::Identity)?;
        let mut result = open_room(&req, &coordinator, &wan_id, false)?;
        result.handle.selection.push_str(&format!(
            " tunnel_ready_ms={}",
            started.elapsed().as_millis()
        ));
        Ok(result)
    }
}

// One record per signed room. Keep the previous direct duration separate
// from the winning room's stages when a silent path needs a fresh offer.
#[cfg(feature = "native-ice")]
#[derive(Default)]
struct RoomTimes {
    locate_ms: u128,
    capabilities_ms: Option<u128>,
    gather_ms: Option<u128>,
    exchange: Option<(u128, u128)>,
}

#[cfg(feature = "native-ice")]
impl RoomTimes {
    fn record(self, mut channel: Channel<PairedTunnel>) -> Channel<PairedTunnel> {
        let trace = &mut channel.handle.selection;
        trace.push_str(&format!(" locate_ms={}", self.locate_ms));
        if let Some(ms) = self.capabilities_ms {
            trace.push_str(&format!(" capabilities_ms={ms}"));
        }
        let tunnel = &channel.handle.tunnel;
        if let Some(ms) = self.gather_ms {
            trace.push_str(&format!(" gather_ms={ms}"));
        }
        if let Some((offer, answer)) = self.exchange {
            trace.push_str(&format!(" offer_ms={offer} answer_ms={answer}"));
        }
        trace.push_str(&format!(
            " ice_nomination_ms={} quic_handshake_ms={}",
            tunnel.ice_nomination_ms(),
            tunnel.quic_handshake_ms()
        ));
        channel
    }
}

// A second room is a fresh signed QUIC offer over personal TURN only.
#[cfg(feature = "native-ice")]
fn open_room(
    req: &PairedRequest<'_>,
    coordinator: &Coordinator,
    wan_id: &flashlink_wan_signaling::Identity,
    handoff: bool,
) -> Result<Channel<PairedTunnel>, Failure> {
    let turn = req.turn.filter(|t| t.enabled);
    req.cancel.check()?;
    let started = Instant::now();
    let nonce = crate::client::gamestream::random_hex(16)
        .map_err(|_| Failure::Setup("无法创建连接请求，请重试。".into()))?;
    let (location, base) = locate(
        coordinator,
        wan_id,
        req.host_id,
        &nonce,
        !handoff && req.wait_for_registration,
        req.cancel,
        req.progress,
    )
    .map_err(Failure::Channel)?;
    let mut times = RoomTimes {
        locate_ms: started.elapsed().as_millis(),
        ..Default::default()
    };
    req.cancel.check()?;
    let selected = plan(&location, turn, handoff, || {
        let start = Instant::now();
        let caps = capabilities(coordinator, req.cancel)?;
        times.capabilities_ms = Some(start.elapsed().as_millis());
        Ok(caps)
    })?;
    let room = Room {
        coordinator,
        wan_id,
        nonce: &nonce,
        base,
    };
    match req.quic(room, selected, &mut times)? {
        Attempt::Ready(tunnel, link, local_base) => {
            req.cancel.check()?;
            verify_link(link, selected == Plan::Relay)?;
            let reason = if handoff { "ice_no_response" } else { "none" };
            Ok(times.record(channel(
                tunnel,
                link,
                local_base,
                base,
                selected.can_handoff(),
                reason,
            )))
        }
        Attempt::Silent => {
            let elapsed = started.elapsed().as_millis();
            let mut next = open_room(req, coordinator, wan_id, true)?;
            next.handle
                .selection
                .push_str(&format!(" direct_attempt_ms={elapsed}"));
            Ok(next)
        }
    }
}

#[cfg(feature = "native-ice")]
fn channel(
    tunnel: Arc<QuicTunnel>,
    link: Link,
    local_base: u16,
    remote_base: u16,
    unused_relay: bool,
    fallback: &str,
) -> Channel<PairedTunnel> {
    let selection = format!(
        "path={} transport={} fallback={fallback}",
        link.path.name(),
        link.carrier.name()
    );
    Channel {
        handle: PairedTunnel {
            local_base,
            port_offset: i32::from(local_base) - i32::from(remote_base),
            tunnel,
            selection,
            first_frame: std::sync::OnceLock::new(),
        },
        link,
        unused_relay,
    }
}

#[cfg(feature = "native-ice")]
struct Room<'a> {
    coordinator: &'a Coordinator,
    wan_id: &'a flashlink_wan_signaling::Identity,
    nonce: &'a str,
    base: u16,
}

#[cfg(feature = "native-ice")]
enum Attempt {
    Ready(Arc<QuicTunnel>, Link, u16),
    Silent,
}

#[cfg(feature = "native-ice")]
impl PairedRequest<'_> {
    fn quic(&self, room: Room<'_>, plan: Plan, times: &mut RoomTimes) -> Result<Attempt, Failure> {
        let relay = plan == Plan::Relay;
        let identity = self
            .identity
            .tunnel_identity()
            .map_err(|_| Failure::Identity)?;
        let tunnel = Arc::new(QuicTunnel::new().map_err(|e| failure_from_tunnel(e, relay))?);
        let interrupt = || {
            let tunnel = Arc::clone(&tunnel);
            self.cancel.pending(move || tunnel.cancel())
        };
        let local_base =
            select_local_base(room.base, false).map_err(|e| Failure::Setup(e.to_string()))?;
        let gathering = Instant::now();
        let offer_data = {
            let _guard = interrupt()?;
            if relay {
                (self.progress)("正在通过个人中继连接…");
                let turn = self.turn.ok_or(Failure::MissingPairing)?;
                let url = format!("turn:{}", turn.address());
                tunnel
                    .offer_turn(&url, &turn.username, &turn.password)
                    .map_err(|_| {
                        Failure::Channel(WanError::new(
                            WanErrorKind::RelayFailed,
                            "无法申请个人中继地址，请检查中继设置。",
                            "quic_turn_gather_failed",
                        ))
                    })?
            } else {
                (self.progress)("正在检查跨网直连线路…");
                let gathered = tunnel.offer_ice_observed(
                    &room.coordinator.stun,
                    room.coordinator
                        .stun_alternate
                        .as_deref()
                        .unwrap_or_default(),
                    plan.can_handoff(),
                );
                self.cancel.check()?;
                gathered.map_err(|error| failure_from_tunnel(error, false))?
            }
        };
        times.gather_ms = Some(gathering.elapsed().as_millis());
        self.cancel.check()?;
        let offer = room
            .wan_id
            .sign(
                "offer",
                self.host_id,
                room.wan_id.id(),
                room.nonce,
                &offer_data,
            )
            .map_err(|e| Failure::Channel(signing_failure(e)))?;
        let answer = signed_answer(
            room.coordinator,
            room.wan_id,
            self.host_cert_der,
            &offer,
            self.cancel,
            self.progress,
        )
        .map_err(Failure::Channel)?;
        times.exchange = Some((answer.offer_ms, answer.answer_ms));
        (self.progress)("正在验证已配对的 QUIC 通道…");
        let _guard = interrupt()?;
        let result = tunnel.connect_ice_for_session(
            IceConnect {
                offer: &offer,
                answer: &answer.envelope,
                nonce: room.nonce,
                host_pin: self.host_id,
                remote_base: room.base,
                local_base,
            },
            identity,
            plan.can_handoff(),
        );
        self.cancel.check()?;
        match result {
            Ok(link) => Ok(Attempt::Ready(tunnel, link, local_base)),
            Err(TunnelError::IceNoResponse) if plan.can_handoff() => Ok(Attempt::Silent),
            Err(error) => Err(failure_from_tunnel(error, relay)),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{json, Value};

    fn host() -> Value {
        json!({"pairedQuicIceV1":true, "pairedQuicIceTurnV1":true,
            "clientTurnSupported":true, "relaySupported":true})
    }

    fn turn(forced: bool) -> PersonalTurnConfig {
        PersonalTurnConfig {
            host: "relay.example".into(),
            port: 3478,
            username: "u".into(),
            password: "p".into(),
            enabled: true,
            relay_only: forced,
        }
    }

    fn service() -> Result<PairedCapabilities, Failure> {
        Ok(PairedCapabilities {
            direct: false,
            ice: true,
            relay: true,
            quic_only: true,
            ..Default::default()
        })
    }

    #[test]
    fn optional_turn_must_be_usable_on_both_ends_to_shorten_direct_nomination() {
        let mut direct_only = host();
        direct_only["pairedQuicIceTurnV1"] = false.into();
        let optional = turn(false);
        assert!(!plan(&host(), None, false, service).unwrap().can_handoff());
        assert!(plan(&host(), Some(&optional), false, service)
            .unwrap()
            .can_handoff());
        assert!(!plan(&direct_only, Some(&optional), false, service)
            .unwrap()
            .can_handoff());
        let direct_service = || {
            Ok(PairedCapabilities {
                ice: true,
                ..Default::default()
            })
        };
        assert!(!plan(&host(), Some(&optional), false, direct_service)
            .unwrap()
            .can_handoff());
        assert!(plan(&host(), Some(&optional), true, direct_service).is_err());
    }

    #[test]
    fn forced_and_second_room_never_probe_direct() {
        for handoff in [true, false] {
            let mut required = turn(!handoff);
            required.host = "2001:db8::1".into();
            assert_eq!(required.address(), "[2001:db8::1]:3478");
            let mut relay = host();
            relay["pairedQuicIceV1"] = false.into();
            let policy = plan(&relay, Some(&required), handoff, || {
                Ok(PairedCapabilities {
                    relay: true,
                    ..Default::default()
                })
            })
            .unwrap();
            assert_eq!(policy, Plan::Relay);
            assert!(!policy.can_handoff());
            for feature in [
                "clientTurnSupported",
                "relaySupported",
                "pairedQuicIceTurnV1",
            ] {
                let mut unavailable = host();
                unavailable[feature] = false.into();
                assert!(
                    matches!(plan(&unavailable, Some(&required), handoff, || panic!("extra GET")),
                    Err(Failure::Setup(s)) if s.contains("个人中继"))
                );
            }
        }
        assert!(plan(&host(), None, true, || panic!("extra GET")).is_err());
    }

    #[test]
    fn report_missing_quic_for_old_peers_and_services() {
        for old in [json!({}), json!({"pairedTransportV2":true})] {
            assert!(matches!(plan(&old, None, false, || panic!("extra GET")),
                Err(Failure::Setup(s)) if s.contains("QUIC")));
        }
        assert!(
            matches!(plan(&host(), None, false, || Ok(PairedCapabilities::default())),
                Err(Failure::Setup(s)) if s.contains("信令服务器"))
        );
        let mut dual = host();
        dual["pairedQuicOnlyV1"] = true.into();
        assert_eq!(
            plan(&dual, None, false, service),
            Ok(Plan::Direct { backup: false })
        );
    }

    #[test]
    fn malformed_capabilities_and_failed_checks_are_terminal() {
        for field in [
            "pairedQuicAudioV1",
            "pairedQuicOnlyV1",
            "pairedQuicIceV1",
            "pairedQuicIceTurnV1",
            "clientTurnSupported",
            "relaySupported",
        ] {
            for invalid in [json!("true"), json!(null), json!(1)] {
                let mut bad = host();
                bad[field] = invalid;
                assert!(matches!(
                    plan(&bad, None, false, || panic!("extra GET")),
                    Err(Failure::Protocol(_))
                ));
            }
        }
        for flag in ["pairedQuicOnlyV1", "pairedQuicAudioV1"] {
            let mut incomplete = json!({});
            incomplete[flag] = true.into();
            assert!(matches!(
                plan(&incomplete, None, false, || panic!("extra GET")),
                Err(Failure::Protocol(_))
            ));
        }
        for error in [
            Failure::Identity,
            Failure::Revoked,
            Failure::Cancelled,
            Failure::RecoveryExpired,
        ] {
            assert_eq!(
                plan(&host(), None, false, || Err(error.clone())),
                Err(error)
            );
        }
    }
}
