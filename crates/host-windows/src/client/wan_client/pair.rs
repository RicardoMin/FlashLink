// SPDX-License-Identifier: GPL-3.0-only
//! Single-use WAN authorization. Only the saved identity can later open
//! a PairedTunnel, including when restoring an existing grant.
#[cfg(all(test, feature = "native-ice"))]
mod probe;

use super::*;
use flashlink_client::transport::Link;

pub(in crate::client) struct PairTunnel {
    pub local_base: u16,
    pub remote_base: u16,
    pub link: Link,
    tunnel: Arc<QuicTunnel>,
}

impl PairTunnel {
    // A first-time HTTPS probe may legitimately return 401/403. Treat a
    // closed QUIC grant separately so a reset cannot start fresh consent.
    pub fn check_grant(&self) -> Result<(), Failure> {
        #[cfg(feature = "native-ice")]
        if let Some(reason) = self.tunnel.close_reason() {
            return Err(failure_from_tunnel(
                reason,
                self.link.path == NetworkPath::Relay,
            ));
        }
        Ok(())
    }

    pub fn diagnostic_summary(&self) -> String {
        format!(
            "pair path={} transport={} {}",
            self.link.path.name(),
            self.link.carrier.name(),
            tunnel_summary(&self.tunnel)
        )
    }
}

#[cfg(any(test, feature = "native-ice"))]
fn require_pair_quic(location: &serde_json::Value) -> Result<(), Failure> {
    let flag = |name| capability_flag(location, name);
    let quic = flag("pairQuicV1")?;
    let only = flag("pairQuicOnlyV1")?;
    let client_turn = flag("clientTurnSupported")?;
    let host_turn = flag("relaySupported")?;
    if (only && !quic) || (quic && !(client_turn && host_turn)) {
        return Err(Failure::Protocol("跨网配对能力声明不完整。".into()));
    }
    if !quic {
        return Err(Failure::Setup(
            "被控电脑或信令服务器不支持 QUIC 配对。请更新对应版本，或先在局域网配对。".into(),
        ));
    }
    Ok(())
}

pub(in crate::client) fn open_pairing_session(
    signal_config_dir: &Path,
    identity: &ClientIdentity,
    raw_code: &str,
    turn: Option<&PersonalTurnConfig>,
    cancel: &Request,
    progress: &dyn Fn(&str),
) -> Result<(WanLocatedPair, PairTunnel), Failure> {
    cancel.check()?;
    #[cfg(not(feature = "native-ice"))]
    {
        let _ = (signal_config_dir, identity, raw_code, turn, progress);
        Err(unavailable())
    }
    #[cfg(feature = "native-ice")]
    {
        let room =
            locate_pair(signal_config_dir, identity, raw_code, cancel).map_err(Failure::Channel)?;
        cancel.check()?;
        require_pair_quic(&room.response)?;
        // The signed pair-offer claims the one-time code. No new room even
        // if the response is lost or a personal TURN backup is available.
        let tunnel = room.open_quic(identity, turn.filter(|t| t.enabled), cancel, progress)?;
        cancel.check()?;
        Ok((room.host, tunnel))
    }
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
        let local_base =
            select_local_base(remote_base, true).map_err(|e| Failure::Setup(e.to_string()))?;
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
        verify_link(link, forced.is_some())?;
        Ok(PairTunnel {
            local_base,
            remote_base,
            link,
            tunnel,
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
    fn pairing_requires_its_own_quic_capability() {
        for missing in [
            json!({}),
            json!({"pairedQuicIceV1":true, "pairedQuicOnlyV1":true}),
        ] {
            assert!(
                matches!(require_pair_quic(&missing), Err(Failure::Setup(s)) if s.contains("QUIC"))
            );
        }
        let mut host =
            json!({"pairQuicV1":true, "clientTurnSupported":true, "relaySupported":true});
        assert_eq!(require_pair_quic(&host), Ok(()));
        host["pairQuicOnlyV1"] = true.into();
        assert_eq!(require_pair_quic(&host), Ok(()));
    }

    #[test]
    fn reject_malformed_or_contradictory_pairing_capabilities() {
        let host = json!({"pairQuicV1":true, "pairQuicOnlyV1":true,
                          "clientTurnSupported":true, "relaySupported":true});
        for field in host.as_object().unwrap().keys() {
            for invalid in [json!(null), json!("true"), json!(1), json!(false)] {
                if field == "pairQuicOnlyV1" && invalid == false {
                    continue;
                }
                let mut bad = host.clone();
                bad[field] = invalid;
                assert!(matches!(require_pair_quic(&bad), Err(Failure::Protocol(_))));
            }
        }
        assert!(require_pair_quic(&json!({"pairQuicV1":true})).is_err());
    }
}
