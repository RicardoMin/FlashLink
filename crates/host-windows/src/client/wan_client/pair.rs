// SPDX-License-Identifier: GPL-3.0-only
//! Single-use WAN authorization. Only the saved identity can later open
//! a PairedTunnel, including when restoring an existing grant.
#[cfg(all(test, feature = "native-ice"))]
mod probe;

use super::*;
#[cfg(feature = "native-ice")]
use flashlink_client::quic_tunnel::{failure_from_tunnel, IceConnect, QuicTunnel};
use flashlink_client::session::Failure;
use flashlink_client::transport::{Carrier, Link};

pub(in crate::client) struct PairTunnel {
    pub local_base: u16,
    pub remote_base: u16,
    pub link: Link,
    backend: Backend,
}

impl PairTunnel {
    // A first-time HTTPS probe may legitimately return 401/403. Treat a
    // closed QUIC grant separately so a reset cannot start fresh consent.
    pub fn check_grant(&self) -> Result<(), Failure> {
        #[cfg(feature = "native-ice")]
        if let Backend::Quic(tunnel) = &self.backend {
            if let Some(reason) = tunnel.close_reason() {
                return Err(failure_from_tunnel(
                    reason,
                    self.link.path == NetworkPath::Relay,
                ));
            }
        }
        Ok(())
    }

    pub fn diagnostic_summary(&self) -> String {
        format!(
            "pair path={} transport={} {}",
            self.link.path.name(),
            self.link.carrier.name(),
            self.backend.diagnostic_summary()
        )
    }
}

fn carrier(
    location: &serde_json::Value,
    compatibility: bool,
    native: bool,
) -> Result<Carrier, Failure> {
    let flag = |name| capability_flag(location, name);
    let quic = flag("pairQuicV1")?;
    let only = flag("pairQuicOnlyV1")?;
    let client_turn = flag("clientTurnSupported")?;
    let host_turn = flag("relaySupported")?;
    if (only && !quic) || (quic && !(client_turn && host_turn)) {
        return Err(Failure::Protocol("跨网配对能力声明不完整。".into()));
    }
    if quic && native && !compatibility {
        Ok(Carrier::QuicV2)
    } else if only {
        Err(Failure::Setup(
            "被控电脑仅支持 QUIC 配对。请更新客户端并使用自动连接模式。".into(),
        ))
    } else {
        Ok(Carrier::BridgeV1)
    }
}

#[allow(clippy::too_many_arguments)]
pub(in crate::client) fn open_pairing_session(
    state_dir: &Path,
    signal_config_dir: &Path,
    bridge_exe: impl FnOnce() -> Result<PathBuf, String>,
    identity: &ClientIdentity,
    raw_code: &str,
    turn: Option<&PersonalTurnConfig>,
    compatibility: bool,
    cancel: &Request,
    progress: &dyn Fn(&str),
) -> Result<(WanLocatedPair, PairTunnel), Failure> {
    cancel.check()?;
    let room =
        locate_pair(signal_config_dir, identity, raw_code, cancel).map_err(Failure::Channel)?;
    cancel.check()?;
    let selected = carrier(
        &room.response,
        compatibility,
        flashlink_client::quic_tunnel::ice_available(),
    )?;
    let active_turn = resolve_personal_turn(&room.response, turn).map_err(Failure::Channel)?;
    // An offer claims the code. Neither transport can try a different offer
    // after that point, even on timeout or a lost acknowledgment.
    let tunnel = match selected {
        Carrier::BridgeV1 => {
            if !crate::bundle::LEGACY_BRIDGE_ENABLED {
                return Err(Failure::Setup(
                    "此版本没有兼容桥。请使用自动连接模式和支持 QUIC 配对的电脑与信令服务，或先在局域网配对。".into(),
                ));
            }
            let bridge = negotiate_bridge(
                state_dir,
                &bridge_exe().map_err(Failure::Setup)?,
                &room.coordinator,
                &room.wan_id,
                &room.host.host_id,
                &room.host.host_cert_der,
                &room.session_id,
                room.host.remote_base,
                Some(&room.code),
                active_turn,
                cancel,
                progress,
            )
            .map_err(Failure::Channel)?;
            PairTunnel {
                local_base: bridge.local_base,
                remote_base: bridge.remote_base,
                link: Link {
                    path: bridge.path,
                    carrier: selected,
                },
                backend: Backend::Bridge(bridge),
            }
        }
        #[cfg(feature = "native-ice")]
        Carrier::QuicV2 => room.open_quic(identity, active_turn.1, cancel, progress)?,
        _ => return Err(Failure::Setup("本机不支持此跨网配对方式。".into())),
    };
    cancel.check()?;
    Ok((room.host, tunnel))
}

#[cfg(feature = "native-ice")]
fn pair_failure(
    error: flashlink_wan_tunnel::TunnelError,
    turn: Option<&PersonalTurnConfig>,
) -> Failure {
    use flashlink_wan_tunnel::TunnelError::{IceNoResponse, Network, NoResponse};
    let mut failure = failure_from_tunnel(error, turn.is_some_and(|t| t.relay_only));
    if turn.is_some_and(|t| t.enabled && !t.relay_only)
        && matches!(error, IceNoResponse | NoResponse | Network)
    {
        if let Failure::Channel(channel) = &mut failure {
            channel
                .message
                .push_str("可改为始终使用个人中继后，重新获取配对码。");
        }
    }
    failure
}

#[cfg(feature = "native-ice")]
impl PairLocation {
    fn open_quic(
        &self,
        identity: &ClientIdentity,
        turn: Option<&PersonalTurnConfig>,
        cancel: &Request,
        progress: &dyn Fn(&str),
    ) -> Result<PairTunnel, Failure> {
        let forced = turn.filter(|t| t.relay_only);
        let failure = |e| pair_failure(e, turn);
        let identity = identity.tunnel_identity().map_err(|_| Failure::Identity)?;
        let tunnel = Arc::new(QuicTunnel::new().map_err(failure)?);
        let interrupt = || {
            let tunnel = Arc::clone(&tunnel);
            cancel.pending(move || tunnel.cancel())
        };
        let remote_base = self.host.remote_base;
        let local_base = select_local_bridge_base(remote_base, true)
            .map_err(|e| Failure::Setup(e.to_string()))?;
        let description = {
            let _guard = interrupt()?;
            if let Some(turn) = forced {
                progress("正在通过个人中继建立配对通道…");
                tunnel.offer_turn(
                    &format!("turn:{}", turn.address()),
                    &turn.username,
                    &turn.password,
                )
            } else {
                progress("正在建立跨网直连配对通道…");
                tunnel.offer_ice_observed(
                    &self.coordinator.stun,
                    self.coordinator
                        .stun_alternate
                        .as_deref()
                        .unwrap_or_default(),
                    false,
                )
            }
        };
        cancel.check()?;
        let data = flashlink_wan_signaling::ice::pair_offer_data(
            &self.code,
            &description.map_err(failure)?,
        )
        .map_err(|_| Failure::Protocol("无法生成有效的跨网配对请求。".into()))?;
        let offer = self
            .wan_id
            .sign(
                "pair-offer",
                &self.host.host_id,
                self.wan_id.id(),
                &self.session_id,
                &data,
            )
            .map_err(|e| Failure::Channel(signing_failure(e)))?;
        let answer = signed_answer(
            &self.coordinator,
            &self.wan_id,
            &self.host.host_cert_der,
            &offer,
            cancel,
            progress,
            || {
                cancel.check().map_err(|_| {
                    WanError::new(
                        WanErrorKind::ConnectionSetupFailed,
                        "已取消配对。",
                        "cancelled",
                    )
                })
            },
        )
        .map_err(Failure::Channel)?;
        progress("正在验证临时 QUIC 配对通道…");
        let _guard = interrupt()?;
        let result = tunnel.connect_pair_ice(
            IceConnect {
                offer: &offer,
                answer: &answer.envelope,
                nonce: &self.session_id,
                host_pin: &self.host.host_id,
                remote_base,
                local_base,
            },
            identity,
            &self.code,
        );
        cancel.check()?;
        let link = result.map_err(failure)?;
        if link.carrier != Carrier::QuicV2 || (link.path == NetworkPath::Relay) != forced.is_some()
        {
            return Err(Failure::Protocol("配对通道与指定的中继策略不一致。".into()));
        }
        Ok(PairTunnel {
            local_base,
            remote_base,
            link,
            backend: Backend::Quic(tunnel),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[cfg(feature = "native-ice")]
    #[test]
    fn suggest_a_new_relay_code_only_for_failed_direct_network_with_backup() {
        use flashlink_wan_tunnel::TunnelError::*;
        let mut turn = PersonalTurnConfig {
            host: "relay.example.org".into(),
            port: 3478,
            username: "test".into(),
            password: "pw".into(),
            enabled: true,
            relay_only: false,
        };
        for reason in [Network, IceNoResponse, NoResponse] {
            assert!(
                matches!(pair_failure(reason, Some(&turn)), Failure::Channel(e)
                if e.kind == WanErrorKind::DirectConnectFailed && e.message.contains("重新获取配对码"))
            );
            assert_eq!(
                pair_failure(reason, None),
                failure_from_tunnel(reason, false)
            );
        }
        for reason in [
            Identity, Protocol, Binding, Revoked, Timeout, Closed, Cancelled, Unknown,
        ] {
            assert_eq!(
                pair_failure(reason, Some(&turn)),
                failure_from_tunnel(reason, false)
            );
        }
        turn.relay_only = true;
        assert_eq!(
            pair_failure(Network, Some(&turn)),
            failure_from_tunnel(Network, true)
        );
    }

    #[test]
    fn only_select_pair_quic_on_an_explicit_pairing_grant() {
        for legacy in [
            json!({}),
            json!({"pairedQuicIceV1":true, "pairedQuicOnlyV1":true}),
        ] {
            assert_eq!(carrier(&legacy, false, true), Ok(Carrier::BridgeV1));
        }
        let mut host =
            json!({"pairQuicV1":true, "clientTurnSupported":true, "relaySupported":true});
        assert_eq!(carrier(&host, false, true), Ok(Carrier::QuicV2));
        assert_eq!(carrier(&host, true, true), Ok(Carrier::BridgeV1));
        assert_eq!(carrier(&host, false, false), Ok(Carrier::BridgeV1));
        host["pairQuicOnlyV1"] = true.into();
        assert_eq!(carrier(&host, false, true), Ok(Carrier::QuicV2));
        assert!(matches!(carrier(&host, true, true), Err(Failure::Setup(_))));
        assert!(matches!(
            carrier(&host, false, false),
            Err(Failure::Setup(_))
        ));
    }

    #[test]
    fn contradictory_pairing_capabilities_never_trigger_bridge_fallback() {
        let host = json!({"pairQuicV1":true, "pairQuicOnlyV1":true,
                          "clientTurnSupported":true, "relaySupported":true});
        for field in host.as_object().unwrap().keys() {
            for invalid in [json!(null), json!("true"), json!(1), json!(false)] {
                if field == "pairQuicOnlyV1" && invalid == false {
                    continue;
                }
                let mut bad = host.clone();
                bad[field] = invalid;
                for compatibility in [true, false] {
                    assert!(matches!(
                        carrier(&bad, compatibility, true),
                        Err(Failure::Protocol(_))
                    ));
                }
            }
        }
        assert!(carrier(&json!({"pairQuicV1":true}), false, true).is_err());
    }
}
