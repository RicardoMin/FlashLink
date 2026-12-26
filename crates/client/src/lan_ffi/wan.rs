// SPDX-License-Identifier: GPL-3.0-only
//! Direct-only Apple connections. A temporary pairing bridge carries only
//! authorization traffic. Streaming always requires its own paired handshake.
use crate::{
    gamestream,
    identity::ClientIdentity,
    pairing,
    quic_tunnel::{failure_from_tunnel, IceConnect, QuicTunnel},
    session::{Failure, Pending, Request},
    transport::{Carrier, ChannelError, ChannelErrorKind, Link, Path},
};
use base64::{engine::general_purpose::STANDARD, Engine as _};
use flashlink_host_core::wan_http::{self, Coordinator};
use flashlink_wan_signaling::{unix_time, Envelope, Identity};
use serde_json::Value;
use std::{
    io,
    net::{Ipv4Addr, Shutdown, TcpListener, TcpStream, UdpSocket},
    sync::Arc,
    time::{Duration, Instant},
};

pub(super) struct Open {
    pub tunnel: Arc<QuicTunnel>,
    pub local_base: u16,
    pub remote_base: u16,
}

pub(super) struct PairOpen {
    pub bridge: Open,
    pub id: String,
    pub certificate: Vec<u8>,
    pub name: String,
}

pub(super) fn open_pair(
    client: &ClientIdentity,
    code: pairing::OneTimeCode,
    cancel: &Request,
    available: &dyn Fn(&str) -> bool,
) -> Result<PairOpen, Failure> {
    cancel.check()?;
    code.redeem(|raw| {
        let code = pairing::normalize_code(raw)
            .ok_or_else(|| channel(ChannelErrorKind::PairCodeInvalid, "invalid_code"))?;
        let signal = Signal::new(cancel)?;
        Handshake::new(client, cancel)?.pair(&signal.service, &code, available, |msg| {
            signal.send(msg, Exchange::Pair)
        })
    })
}

pub(super) fn open(
    client: &ClientIdentity,
    host_id: &str,
    host_cert: &[u8],
    cancel: &Request,
    just_paired: bool,
) -> Result<Open, Failure> {
    cancel.check()?;
    pairing::verify_certificate(host_id, host_cert)?;
    let signal = Signal::new(cancel)?;
    let attempt = Handshake::new(client, cancel)?;
    let locate = attempt.sign("locate", host_id, "")?;
    let location = signal
        .send(
            &locate,
            if just_paired {
                Exchange::Registration
            } else {
                Exchange::Normal
            },
        )?
        .ok_or_else(|| channel(ChannelErrorKind::HostOffline, "locate_empty"))?;
    let remote_base = direct_base(&location)?;
    if !signal.supports_ice()? {
        return Err(channel(
            ChannelErrorKind::SignalingUnavailable,
            "unsupported_coordinator",
        ));
    }
    attempt.connect(
        &signal.service,
        host_id,
        host_cert,
        remote_base,
        None,
        |msg| signal.send(msg, Exchange::Normal),
    )
}

// One short-lived identity binding and one session nonce per tunnel. Never
// keep the code on a playback target or reuse this handshake after pairing.
struct Handshake<'a> {
    signer: Identity,
    identity: flashlink_wan_tunnel::Identity,
    nonce: String,
    cancel: &'a Request,
}

impl<'a> Handshake<'a> {
    fn new(client: &ClientIdentity, cancel: &'a Request) -> Result<Self, Failure> {
        let signer = client.wan_identity().map_err(|_| Failure::Identity)?;
        let identity = client.tunnel_identity().map_err(|_| Failure::Identity)?;
        if signer.id() != client.fingerprint() || identity.fingerprint() != signer.id() {
            return Err(Failure::Identity);
        }
        Ok(Self {
            signer,
            identity,
            nonce: gamestream::random_hex(16).map_err(|_| Failure::Identity)?,
            cancel,
        })
    }

    fn sign(&self, op: &str, host: &str, data: &str) -> Result<Envelope, Failure> {
        self.cancel.check()?;
        self.signer
            .sign(op, host, self.signer.id(), &self.nonce, data)
            .map_err(|_| Failure::Identity)
    }

    fn pair(
        self,
        service: &Coordinator,
        code: &str,
        available: &dyn Fn(&str) -> bool,
        mut send: impl FnMut(&Envelope) -> Result<Option<Value>, Failure>,
    ) -> Result<PairOpen, Failure> {
        let locate = self.sign("pair-locate", pairing::UNPAIRED_HOST_SENTINEL, code)?;
        let location = send(&locate)?
            .ok_or_else(|| channel(ChannelErrorKind::PairCodeInvalid, "pair_locate_empty"))?;
        let id = location["host"].as_str().ok_or(Failure::Identity)?;
        let cert = location["cert"]
            .as_str()
            .filter(|cert| cert.len() <= 8192)
            .ok_or(Failure::Identity)?;
        let certificate = STANDARD.decode(cert).map_err(|_| Failure::Identity)?;
        pairing::verify_certificate(id, &certificate)?;
        let remote_base = pair_base(&location)?;
        self.cancel.check()?;
        // Do not claim a code for a known device or overwrite its Keychain item.
        if !available(id) {
            return Err(Failure::Busy);
        }
        let bridge = self.connect(service, id, &certificate, remote_base, Some(code), send)?;
        Ok(PairOpen {
            bridge,
            id: id.to_owned(),
            name: host_name(&location).to_owned(),
            certificate,
        })
    }

    fn connect(
        self,
        service: &Coordinator,
        host_id: &str,
        host_cert: &[u8],
        remote_base: u16,
        code: Option<&str>,
        send: impl FnMut(&Envelope) -> Result<Option<Value>, Failure>,
    ) -> Result<Open, Failure> {
        let cancel = self.cancel;
        cancel.check()?;
        let local_base = local_base(remote_base, code.is_some())?;
        let tunnel = Arc::new(QuicTunnel::new().map_err(|e| failure_from_tunnel(e, false))?);
        let interrupt = || {
            let tunnel = Arc::clone(&tunnel);
            cancel.pending(move || tunnel.cancel())
        };
        // Release the ICE interrupt before installing the HTTPS socket interrupt.
        let data = {
            let _guard = interrupt()?;
            let gathered = tunnel.offer_ice_observed(
                &service.stun,
                service.stun_alternate.as_deref().unwrap_or_default(),
                false,
            );
            cancel.check()?;
            gathered.map_err(|e| failure_from_tunnel(e, false))?
        };
        let offer = if let Some(code) = code {
            let data = flashlink_wan_signaling::ice::pair_offer_data(code, &data)
                .map_err(|_| Failure::Protocol("invalid_pair_offer".into()))?;
            self.sign("pair-offer", host_id, &data)?
        } else {
            self.sign("offer", host_id, &data)?
        };
        let answer = signed_answer(&self.signer, &offer, host_cert, cancel, send)?;
        let _guard = interrupt()?;
        // The tunnel also verifies the signed ICE dialect, binding to this offer,
        // the remote base port and the actual mutual TLS client identity.
        let params = IceConnect {
            offer: &offer,
            answer: &answer,
            nonce: &self.nonce,
            host_pin: host_id,
            remote_base,
            local_base,
        };
        let result = match code {
            Some(code) => tunnel.connect_pair_ice(params, self.identity, code),
            None => tunnel.connect_ice(params, self.identity),
        };
        cancel.check()?;
        let link = result.map_err(|e| failure_from_tunnel(e, false))?;
        if !matches!(
            link,
            Link {
                path: Path::IceDirect,
                carrier: Carrier::QuicV2
            }
        ) {
            return Err(Failure::Protocol("unexpected_path".into()));
        }
        Ok(Open {
            tunnel,
            local_base,
            remote_base,
        })
    }
}

fn host_name(location: &Value) -> &str {
    location["name"]
        .as_str()
        .filter(|s| {
            !s.chars().any(|c| {
                c.is_control()
                    || crate::discovery::is_format_char(c)
                    || matches!(c, '\u{2028}' | '\u{2029}' | '\u{FFFD}')
            })
        })
        .map(str::trim)
        .filter(|s| (1..=100).contains(&s.chars().count()))
        .unwrap_or("Windows 电脑")
}

fn capability(location: &Value, name: &str) -> Result<bool, Failure> {
    match location.get(name) {
        Some(Value::Bool(value)) => Ok(*value),
        None => Ok(false),
        _ => Err(Failure::Protocol("invalid_capability".into())),
    }
}

fn pair_base(location: &Value) -> Result<u16, Failure> {
    let quic = capability(location, "pairQuicV1")?;
    let only = capability(location, "pairQuicOnlyV1")?;
    let client_turn = capability(location, "clientTurnSupported")?;
    let host_turn = capability(location, "relaySupported")?;
    if (only && !quic) || (quic && !(client_turn && host_turn)) {
        return Err(Failure::Protocol("incomplete_pair_capabilities".into()));
    }
    if !quic {
        return Err(channel(
            ChannelErrorKind::ConnectionSetupFailed,
            "unsupported_pair_host",
        ));
    }
    remote_base(location)
}

fn direct_base(location: &Value) -> Result<u16, Failure> {
    let flag = |name: &str| capability(location, name);
    let ice = flag("pairedQuicIceV1")?;
    let relay = flag("pairedQuicIceTurnV1")?;
    let client_turn = flag("clientTurnSupported")?;
    let host_turn = flag("relaySupported")?;
    let only = flag("pairedQuicOnlyV1")?;
    let audio = flag("pairedQuicAudioV1")?;
    // Same consistency rules as the Windows paired client. Even if both
    // routes are advertised, this client never requests a relay.
    if (only || audio) && !(ice && relay && client_turn && host_turn) {
        return Err(Failure::Protocol("incomplete_capabilities".into()));
    }
    if !ice {
        return Err(channel(
            ChannelErrorKind::ConnectionSetupFailed,
            "unsupported_host",
        ));
    }
    remote_base(location)
}

fn remote_base(location: &Value) -> Result<u16, Failure> {
    location
        .get("base")
        .and_then(Value::as_u64)
        .and_then(|port| u16::try_from(port).ok())
        .filter(|port| (1032..=65514).contains(port))
        .ok_or_else(|| Failure::Protocol("invalid_base".into()))
}

fn local_base(preferred: u16, pairing: bool) -> Result<u16, Failure> {
    // Probe all loopback sockets together. The bridge owns the final
    // binds and fails closed if another process acquires a port meanwhile.
    std::iter::once(preferred)
        .chain((51000..=58000).step_by(50))
        .find(|&base| {
            let tcp = [base - 8, base - 5, if pairing { base } else { base + 21 }]
                .map(|port| TcpListener::bind((Ipv4Addr::LOCALHOST, port)));
            // Temporary bridges expose HTTP instead of RTSP, and no media.
            if pairing {
                return tcp.iter().all(Result::is_ok);
            }
            let udp = [base + 9, base + 10, base + 11]
                .map(|port| UdpSocket::bind((Ipv4Addr::LOCALHOST, port)));
            tcp.iter().all(Result::is_ok) && udp.iter().all(Result::is_ok)
        })
        .ok_or_else(|| channel(ChannelErrorKind::ConnectionSetupFailed, "no_loopback_ports"))
}

fn signed_answer(
    signer: &Identity,
    offer: &Envelope,
    host_cert: &[u8],
    cancel: &Request,
    mut send: impl FnMut(&Envelope) -> Result<Option<Value>, Failure>,
) -> Result<Envelope, Failure> {
    cancel.check()?;
    let (read_op, answer_op) = match offer.op.as_str() {
        "offer" => ("read", "answer"),
        "pair-offer" => ("pair-read", "pair-answer"),
        _ => return Err(Failure::Protocol("invalid_offer".into())),
    };
    send(offer)?;
    let end = Instant::now() + Duration::from_secs(60);
    let mut delays = [150, 350, 650].into_iter();
    loop {
        cancel.check()?;
        if Instant::now() >= end {
            return Err(channel(ChannelErrorKind::HostOffline, "answer_timeout"));
        }
        let read = signer
            .sign(read_op, &offer.host, signer.id(), &offer.session, "")
            .map_err(|_| Failure::Identity)?;
        if let Some(value) = send(&read)? {
            let answer: Envelope = serde_json::from_value(value)
                .map_err(|_| Failure::Protocol("invalid_answer".into()))?;
            if answer.op != answer_op
                || answer.host != offer.host
                || answer.client != signer.id()
                || answer.session != offer.session
                || answer.verify(unix_time()).is_err()
                || STANDARD.decode(&answer.cert).as_deref().ok() != Some(host_cert)
            {
                return Err(Failure::Identity);
            }
            return Ok(answer);
        }
        let delay = Duration::from_millis(if read_op == "pair-read" {
            1000
        } else {
            delays.next().unwrap_or(1000)
        });
        cancel.wait(delay.min(end.saturating_duration_since(Instant::now())))?;
    }
}

fn channel(kind: ChannelErrorKind, detail: &str) -> Failure {
    Failure::Channel(ChannelError::new(kind, "跨网连接失败。", detail))
}

struct Signal<'a> {
    service: Coordinator,
    cancel: &'a Request,
}

impl<'a> Signal<'a> {
    fn new(cancel: &'a Request) -> Result<Self, Failure> {
        let service = Coordinator::embedded()
            .map_err(|_| channel(ChannelErrorKind::SignalingUnavailable, "embedded_profile"))?;
        Ok(Self { service, cancel })
    }

    fn send(&self, request: &Envelope, mode: Exchange) -> Result<Option<Value>, Failure> {
        exchange(self.cancel, mode, || {
            self.service.exchange_json_guarded(
                request,
                |host, port| self.cancel.resolve(host, port),
                |limit| self.timeout(limit),
                |socket| self.watch(socket),
            )
        })
    }

    fn supports_ice(&self) -> Result<bool, Failure> {
        exchange(self.cancel, Exchange::Normal, || {
            self.service
                .paired_capabilities_guarded(
                    |host, port| self.cancel.resolve(host, port),
                    |limit| self.timeout(limit),
                    |socket| self.watch(socket),
                )
                .map(|caps| caps.ice)
        })
    }

    fn timeout(&self, limit: Duration) -> io::Result<Duration> {
        self.cancel
            .timeout(limit)
            .map_err(|_| io::ErrorKind::Interrupted.into())
    }

    fn watch(&self, socket: &TcpStream) -> io::Result<Pending<'_>> {
        let socket = socket.try_clone()?;
        self.cancel
            .pending(move || {
                let _ = socket.shutdown(Shutdown::Both);
            })
            .map_err(|_| io::ErrorKind::Interrupted.into())
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Exchange {
    Normal,
    Pair,
    Registration,
}

fn exchange<T>(
    cancel: &Request,
    mode: Exchange,
    mut send: impl FnMut() -> io::Result<T>,
) -> Result<T, Failure> {
    use io::ErrorKind::*;
    let transient = |err: &io::Error| {
        matches!(
            err.kind(),
            ConnectionReset
                | ConnectionAborted
                | BrokenPipe
                | UnexpectedEof
                | TimedOut
                | WouldBlock
                | NotConnected
        )
    };
    cancel.check()?;
    let start = Instant::now();
    let result = loop {
        let mut result = send();
        // A lost response to a single-use offer cannot start a new claim.
        if mode != Exchange::Pair && result.as_ref().is_err_and(transient) {
            cancel.wait(Duration::from_millis(300))?;
            result = send();
        }
        let delay = result.as_ref().err().and_then(|err| {
            pairing::registration_retry_delay(
                mode == Exchange::Registration,
                wan_http::http_status(err),
                start.elapsed(),
            )
        });
        let Some(delay) = delay else { break result };
        cancel.wait(delay)?;
    };
    cancel.check()?;
    result.map_err(|err| {
        let kind = match wan_http::http_status(&err) {
            Some(404) if mode == Exchange::Pair => ChannelErrorKind::PairCodeInvalid,
            Some(404) => ChannelErrorKind::HostOffline,
            None if transient(&err) || err.kind() == ConnectionRefused => ChannelErrorKind::Network,
            // Even a valid pairing gets 401 on clock skew. Only the pinned
            // host can tell us its authorization has actually been revoked.
            _ => ChannelErrorKind::SignalingUnavailable,
        };
        channel(kind, &wan_http::failure_category(&err))
    })
}

#[cfg(test)]
mod pair_tests;

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn location_requires_direct_ice_and_a_valid_port_block() {
        let mut location = json!({"pairedQuicIceV1":true, "base":47989});
        assert_eq!(direct_base(&location), Ok(47989));
        for field in [
            "pairedQuicIceV1",
            "pairedQuicIceTurnV1",
            "clientTurnSupported",
            "relaySupported",
            "pairedQuicOnlyV1",
            "pairedQuicAudioV1",
        ] {
            let mut invalid = location.clone();
            invalid[field] = json!(1);
            assert!(matches!(direct_base(&invalid), Err(Failure::Protocol(_))));
        }
        for port in [json!(1031), json!(65515), json!(65536), json!("47989")] {
            let mut invalid = location.clone();
            invalid["base"] = port;
            assert!(direct_base(&invalid).is_err());
        }
        location["pairedQuicAudioV1"] = true.into();
        assert!(direct_base(&location).is_err());
        for flag in [
            "pairedQuicIceTurnV1",
            "clientTurnSupported",
            "relaySupported",
        ] {
            location[flag] = true.into();
        }
        assert_eq!(direct_base(&location), Ok(47989));
        location["pairedQuicAudioV1"] = false.into();
        location["pairedQuicIceV1"] = false.into();
        assert!(direct_base(&location).is_err());
    }

    #[test]
    fn occupied_tcp_or_udp_port_moves_the_entire_loopback_block() {
        let base = local_base(47989, false).unwrap();
        let tcp = TcpListener::bind((Ipv4Addr::LOCALHOST, base - 5)).unwrap();
        assert_ne!(local_base(base, false).unwrap(), base);
        drop(tcp);
        let _udp = UdpSocket::bind((Ipv4Addr::LOCALHOST, base + 10)).unwrap();
        assert_ne!(local_base(base, false).unwrap(), base);
    }

    #[test]
    fn exchange_retries_only_a_transient_loss_and_sanitizes_errors() {
        let cancel = Request::default();
        let mut calls = 0;
        let result = exchange(&cancel, Exchange::Normal, || {
            calls += 1;
            Err::<(), _>(io::Error::new(
                io::ErrorKind::ConnectionReset,
                "private endpoint",
            ))
        });
        assert_eq!(calls, 2);
        assert_eq!(
            result,
            Err(channel(ChannelErrorKind::Network, "connection_lost"))
        );
        let result = exchange(&cancel, Exchange::Normal, || {
            calls += 1;
            Err::<(), _>(io::Error::new(
                io::ErrorKind::InvalidData,
                "private certificate",
            ))
        });
        assert_eq!(calls, 3);
        assert_eq!(
            result,
            Err(channel(
                ChannelErrorKind::SignalingUnavailable,
                "invalid_response"
            ))
        );
        assert_eq!(
            exchange(&cancel, Exchange::Normal, || {
                cancel.cancel();
                Err::<(), _>(io::ErrorKind::ConnectionReset.into())
            }),
            Err(Failure::Cancelled)
        );
        assert_eq!(
            exchange::<()>(&cancel, Exchange::Normal, || panic!("called after cancel")),
            Err(Failure::Cancelled)
        );
    }

    #[test]
    fn cancellation_shuts_down_the_watched_socket() {
        use std::io::Read;
        let cancel = Request::default();
        let signal = Signal::new(&cancel).unwrap();
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
        let socket = TcpStream::connect(listener.local_addr().unwrap()).unwrap();
        let (mut peer, _) = listener.accept().unwrap();
        peer.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
        let _guard = signal.watch(&socket).unwrap();
        cancel.cancel();
        assert_eq!(peer.read(&mut [0]).unwrap(), 0);
    }

    #[test]
    fn signed_exchange_binds_both_paired_devices_and_one_nonce() {
        let generate =
            || ClientIdentity::from_saved(&ClientIdentity::generate_saved().unwrap()).unwrap();
        let host = generate();
        let client = generate();
        let cancel = Request::default();
        assert!(matches!(
            open(
                &client,
                host.fingerprint(),
                client.cert_der(),
                &cancel,
                false
            ),
            Err(Failure::Identity)
        ));
        let signer = client.wan_identity().unwrap();
        let responder = host.wan_identity().unwrap();
        assert_eq!(signer.id(), client.tunnel_identity().unwrap().fingerprint());
        let nonce = gamestream::random_hex(16).unwrap();
        let offer = signer
            .sign("offer", responder.id(), signer.id(), &nonce, "ice")
            .unwrap();
        let answer = |op, id, session| {
            responder
                .sign(op, responder.id(), id, session, "reply")
                .unwrap()
        };
        let verify = |response: &Envelope, cert: &[u8]| {
            let mut sent = Vec::new();
            let result = signed_answer(&signer, &offer, cert, &cancel, |message| {
                message.verify(unix_time()).unwrap();
                assert_eq!(message.host, responder.id());
                assert_eq!(message.client, signer.id());
                assert_eq!(message.session, nonce);
                sent.push(message.op.clone());
                Ok((message.op == "read").then(|| json!(response)))
            });
            assert_eq!(sent, ["offer", "read"]);
            result
        };
        let good = answer("answer", signer.id(), &nonce);
        assert_eq!(verify(&good, host.cert_der()).unwrap().data, "reply");
        assert!(matches!(
            verify(&good, client.cert_der()),
            Err(Failure::Identity)
        ));
        let mut tampered = good.clone();
        tampered.data.push('!');
        for invalid in [
            answer("pair-answer", signer.id(), &nonce),
            answer("answer", responder.id(), &nonce),
            answer("answer", signer.id(), &gamestream::random_hex(16).unwrap()),
            tampered,
        ] {
            assert!(matches!(
                verify(&invalid, host.cert_der()),
                Err(Failure::Identity)
            ));
        }
        assert!(matches!(
            signed_answer(&signer, &offer, host.cert_der(), &cancel, |request| {
                assert_eq!(request.op, "offer");
                cancel.cancel();
                Ok(None)
            }),
            Err(Failure::Cancelled)
        ));
    }
}
