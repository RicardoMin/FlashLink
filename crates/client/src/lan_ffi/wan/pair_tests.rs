// SPDX-License-Identifier: GPL-3.0-only
//! Exercise the Apple handshake without a public coordinator or STUN server.
use super::*;
use flashlink_wan_signaling::ice;
use flashlink_wan_tunnel::{
    ice_agent::Agent, HostBridge, HostBridgeConfig, NetworkIce, TransportTuning,
};
use serde_json::json;
use std::sync::OnceLock;
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    sync::watch,
    time::timeout,
};

const CODE: &str = "ABCD2345";
const STUN: &str = "stun:127.0.0.1:1";
const BASE: u16 = 52637;
static BRIDGES: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

#[test]
fn only_confirmed_transport_loss_can_recover_an_admitted_player() {
    use TunnelError::*;
    for backup in [false, true] {
        assert_eq!(playback_state(None, backup), 0);
        assert_eq!(
            playback_state(Some(Ok(())), backup),
            if backup { 2 } else { 1 }
        );
        for error in [Network, Timeout] {
            assert_eq!(playback_state(Some(Err(error)), backup), -1);
        }
        for error in [
            Identity,
            Revoked,
            Binding,
            Protocol,
            Local,
            Cancelled,
            Closed,
            Unknown,
            IceNoResponse,
            NoResponse,
        ] {
            assert_eq!(playback_state(Some(Err(error)), backup), -2);
        }
    }
}

fn devices() -> &'static (ClientIdentity, ClientIdentity) {
    static DEVICES: OnceLock<(ClientIdentity, ClientIdentity)> = OnceLock::new();
    let generate =
        || ClientIdentity::from_saved(&ClientIdentity::generate_saved().unwrap()).unwrap();
    DEVICES.get_or_init(|| (generate(), generate()))
}

fn location(host: &ClientIdentity) -> Value {
    json!({
        "host":host.fingerprint(), "cert":STANDARD.encode(host.cert_der()), "name":"  书房电脑  ",
        "base":BASE, "pairQuicV1":true, "pairQuicOnlyV1":true,
        "clientTurnSupported":true, "relaySupported":true,
    })
}

#[test]
fn pairing_requires_its_own_capabilities_and_safe_display_name() {
    let valid = location(&devices().0);
    assert_eq!(pair_base(&valid), Ok(BASE));
    assert!(pair_base(&json!({"base":BASE,"pairedQuicIceV1":true})).is_err());
    for key in [
        "pairQuicV1",
        "pairQuicOnlyV1",
        "clientTurnSupported",
        "relaySupported",
        "base",
    ] {
        let mut invalid = valid.clone();
        invalid[key] = json!("true");
        assert!(pair_base(&invalid).is_err());
    }
    for field in ["pairQuicV1", "clientTurnSupported", "relaySupported"] {
        let mut invalid = valid.clone();
        invalid[field] = false.into();
        assert!(pair_base(&invalid).is_err());
    }
    assert_eq!(host_name(&valid), "书房电脑");
    for name in [
        "",
        " ",
        "PC\n",
        "\u{202e}PC",
        "PC\u{FFFD}",
        &"a".repeat(101),
    ] {
        assert_eq!(host_name(&json!({"name":name})), "Windows 电脑");
    }
}

#[test]
fn invalid_expired_or_existing_pairing_never_posts_an_offer() {
    let (client, host) = devices();
    let cancel = Request::default();
    assert!(matches!(
        open_pair(client, pairing::OneTimeCode::new("12345678".into()), &cancel, &|_| panic!(), &Settings::default()),
        Err(Failure::Channel(err)) if err.kind == ChannelErrorKind::PairCodeInvalid
    ));
    let mut service = Coordinator::embedded().unwrap();
    service.stun = STUN.into();
    service.stun_alternate = None;
    let locate = |response: Option<Value>, available: &dyn Fn(&str) -> bool| {
        Handshake::new(client, &cancel)
            .unwrap()
            .pair(&service, CODE, None, available, |msg| {
                assert_eq!(msg.op, "pair-locate");
                assert_eq!(msg.host, pairing::UNPAIRED_HOST_SENTINEL);
                assert_eq!(msg.client, client.fingerprint());
                assert_eq!(msg.data, CODE);
                msg.verify(unix_time()).unwrap();
                Ok(response.clone())
            })
    };
    assert!(matches!(
        locate(None, &|_| panic!()),
        Err(Failure::Channel(err)) if err.kind == ChannelErrorKind::PairCodeInvalid
    ));
    let mut wrong = location(host);
    wrong["cert"] = STANDARD.encode(client.cert_der()).into();
    assert!(matches!(
        locate(Some(wrong), &|_| panic!()),
        Err(Failure::Identity)
    ));
    assert!(matches!(
        locate(Some(location(host)), &|id| {
            assert_eq!(id, host.fingerprint());
            false
        }),
        Err(Failure::Busy)
    ));
    let mut sent = 0;
    let error = exchange::<()>(&cancel, Exchange::Pair, || {
        sent += 1;
        Err(io::ErrorKind::ConnectionReset.into())
    });
    assert_eq!(sent, 1);
    assert!(matches!(error, Err(Failure::Channel(err)) if err.kind == ChannelErrorKind::Network));
    assert!(matches!(
        locate(Some(location(host)), &|_| {
            cancel.cancel();
            true
        }),
        Err(Failure::Cancelled)
    ));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn temporary_ice_bridge_authenticates_both_peers_and_forwards_control() {
    let _guard = BRIDGES.lock().await;
    exercise_pair(None).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[ignore = "requires FLASHLINK_TEST_TURN_SERVER and FLASHLINK_TEST_TURN_IP"]
async fn turn_pairing_and_automatic_handoff_over_pinned_signaling() {
    let _guard = BRIDGES.lock().await;
    use std::{
        io::{BufRead, BufReader, Write},
        process::{Child, Command, Stdio},
    };
    struct Fixture(Child);
    impl Drop for Fixture {
        fn drop(&mut self) {
            drop(self.0.stdin.take());
            let _ = self.0.wait();
        }
    }
    let ip: Ipv4Addr = std::env::var("FLASHLINK_TEST_TURN_IP")
        .unwrap()
        .parse()
        .unwrap();
    assert!(ip.is_private());
    let mut fixture = Fixture(
        Command::new(std::env::var_os("FLASHLINK_TEST_TURN_SERVER").unwrap())
            .arg(ip.to_string())
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap(),
    );
    let secret = gamestream::random_hex(32).unwrap();
    writeln!(fixture.0.stdin.as_mut().unwrap(), "{secret}").unwrap();
    let mut line = String::new();
    BufReader::new(fixture.0.stdout.take().unwrap())
        .read_line(&mut line)
        .unwrap();
    let mut input = json!({
        "mode":"relay", "address":format!("turn:{ip}:{}?transport=udp",line.trim()),
        "username":"flashlink-test", "password":secret
    });
    let settings: Settings = serde_json::from_value(input.clone()).unwrap();
    let cancel = Request::default();
    let signal = Signal::new(&cancel, &settings).unwrap();
    exercise_pair(signal.turn.as_ref()).await;

    let server = PinnedServer::new();
    input["profile"] = server.profile.clone().into();
    input["mode"] = "auto".into();
    exercise_handoff(ip, server, serde_json::from_value(input).unwrap()).await;
}

async fn exercise_pair(turn: Option<&Turn<'_>>) {
    let (client, host) = devices();
    let cancel = Request::default();
    let mut service = Coordinator::embedded().unwrap();
    service.stun = STUN.into();
    service.stun_alternate = None;
    let sidecar = tokio::net::TcpListener::bind((Ipv4Addr::LOCALHOST, 0))
        .await
        .unwrap();
    let sidecar_port = sidecar.local_addr().unwrap().port();
    let (_grant, authorized) = watch::channel(true);
    let handshake = Handshake::new(client, &cancel).unwrap();
    let nonce = handshake.nonce.clone();
    let mut answer = None;
    let mut task = None;
    let mut operations = vec![];
    let send = |msg: &Envelope| {
        msg.verify(unix_time()).unwrap();
        assert_eq!(msg.session, nonce);
        operations.push(msg.op.clone());
        match msg.op.as_str() {
            "pair-locate" => Ok(Some(location(host))),
            "pair-offer" => {
                let (description, relay) = NetworkIce::verify_pair_offer(
                    msg,
                    &nonce,
                    host.fingerprint(),
                    client.fingerprint(),
                    CODE,
                )
                .unwrap();
                assert_eq!(relay, turn.is_some());
                let agent = if let Some(turn) = turn {
                    assert!(!msg.data.contains(turn.password));
                    assert!(!msg.data.contains(turn.username));
                    Agent::answer_turn(description, STUN)
                } else {
                    Agent::answer(description, STUN)
                }
                .unwrap();
                let data =
                    ice::pair_answer_data(&msg.data, &agent.description().unwrap(), BASE).unwrap();
                let response = host
                    .wan_identity()
                    .unwrap()
                    .sign(
                        "pair-answer",
                        host.fingerprint(),
                        client.fingerprint(),
                        &nonce,
                        &data,
                    )
                    .unwrap();
                answer = Some(json!(response));
                let offer = msg.clone();
                let permit = authorized.clone();
                task = Some(tokio::spawn(async move {
                    let identity = host.tunnel_identity().unwrap();
                    let session = NetworkIce::verify_pair(
                        &offer,
                        &response,
                        &offer.session,
                        host.fingerprint(),
                        client.fingerprint(),
                        BASE,
                        CODE,
                    )
                    .unwrap();
                    let (session, path) = session.nominate(agent, &identity).await.unwrap();
                    let config = HostBridgeConfig {
                        base_port: BASE,
                        sidecar_port,
                        bind_addr: path.local_addr().unwrap(),
                        expected_client_fingerprint: client.fingerprint().into(),
                        // Match BridgePurpose::Pair in host-core/wan/ice.rs.
                        // The paired-stream source (127.0.0.2) is neither
                        // the pairing source nor available on every Mac.
                        tuning: TransportTuning {
                            host_loopback_source: Ipv4Addr::LOCALHOST,
                            require_host_loopback_source: true,
                            ..TransportTuning::paired_streaming()
                        },
                    };
                    HostBridge::start_ice(&identity, config, path, session, permit)
                        .await
                        .unwrap()
                }));
                Ok(None)
            }
            "pair-read" => Ok(answer.take()),
            _ => panic!("unexpected operation"),
        }
    };
    let pair = handshake
        .pair(&service, CODE, turn, &|id| id == host.fingerprint(), send)
        .unwrap();
    let host_bridge = timeout(Duration::from_secs(5), task.unwrap())
        .await
        .unwrap()
        .unwrap();
    assert_eq!(operations, ["pair-locate", "pair-offer", "pair-read"]);
    assert_eq!(pair.id, host.fingerprint());
    assert_eq!(pair.certificate, host.cert_der());
    assert_eq!(pair.name, "书房电脑");
    assert_eq!(pair.bridge.relay, turn.is_some());
    assert_eq!(pair.bridge.playback_state(), 1);
    assert!(!pair.bridge.backup);
    assert_eq!(pair.bridge.tunnel.video_packet_size(), None);
    timeout(Duration::from_secs(5), async {
        let mut sender =
            tokio::net::TcpStream::connect((Ipv4Addr::LOCALHOST, pair.bridge.local_base - 8))
                .await
                .unwrap();
        sender.write_all(b"test").await.unwrap();
        let (mut receiver, peer) = sidecar.accept().await.unwrap();
        assert_eq!(peer.ip(), Ipv4Addr::LOCALHOST);
        let mut bytes = [0; 4];
        receiver.read_exact(&mut bytes).await.unwrap();
        assert_eq!(bytes, *b"test");
    })
    .await
    .unwrap();
    pair.bridge.tunnel.close();
    host_bridge.shutdown().await;
}

struct PinnedServer {
    listener: TcpListener,
    tls: Arc<rustls::ServerConfig>,
    _stun: UdpSocket,
    profile: String,
}

impl PinnedServer {
    fn new() -> Self {
        use rustls::{pki_types::PrivatePkcs8KeyDer, ServerConfig};
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
        listener.set_nonblocking(true).unwrap();
        let tls = rcgen::generate_simple_self_signed(vec!["127.0.0.1".into()]).unwrap();
        // Keep STUN bound but silent. A closed port may emit ICMP, which
        // correctly vetoes silent ICE handoff on Windows.
        let stun = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
        let profile = json!({
            "url": format!("https://{}", listener.local_addr().unwrap()),
            "stun":format!("stun:{}", stun.local_addr().unwrap()),
            "certSha256":pairing::fingerprint(tls.cert.der()),
            "caPem":tls.cert.pem(),
        })
        .to_string();
        let tls = Arc::new(
            ServerConfig::builder()
                .with_no_client_auth()
                .with_single_cert(
                    vec![tls.cert.der().clone()],
                    PrivatePkcs8KeyDer::from(tls.key_pair.serialize_der()).into(),
                )
                .unwrap(),
        );
        Self {
            listener,
            tls,
            _stun: stun,
            profile,
        }
    }

    fn reply(&self, status: u16, response: Option<Value>) -> Option<Envelope> {
        use rustls::{ServerConnection, StreamOwned};
        use std::io::{BufRead, BufReader, Read, Write};
        let end = Instant::now() + Duration::from_secs(10);
        let socket = loop {
            match self.listener.accept() {
                Ok((socket, _)) => break socket,
                Err(e) if e.kind() == io::ErrorKind::WouldBlock && Instant::now() < end => {
                    std::thread::sleep(Duration::from_millis(5))
                }
                Err(e) => panic!("waiting for coordinator request: {e}"),
            }
        };
        socket.set_nonblocking(false).unwrap();
        socket
            .set_read_timeout(Some(Duration::from_secs(5)))
            .unwrap();
        let mut conn = StreamOwned::new(ServerConnection::new(self.tls.clone()).unwrap(), socket);
        let mut reader = BufReader::new(&mut conn);
        let mut line = String::new();
        let mut size = None;
        loop {
            line.clear();
            assert!(reader.read_line(&mut line).unwrap() > 0);
            if let Some(length) = line.strip_prefix("Content-Length: ") {
                size = Some(length.trim().parse::<usize>().unwrap());
            }
            if line == "\r\n" {
                break;
            }
        }
        let request = size.map(|size| {
            let mut data = vec![0; size];
            reader.read_exact(&mut data).unwrap();
            let msg: Envelope = serde_json::from_slice(&data).unwrap();
            msg.verify(unix_time()).unwrap();
            msg
        });
        let body = response.map(|v| v.to_string()).unwrap_or_default();
        write!(
            conn,
            "HTTP/1.1 {status} test\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
            body.len()
        )
        .unwrap();
        conn.flush().unwrap();
        request
    }
}

#[test]
fn rejects_bad_pins_and_disabled_relay_before_sending() {
    let (client, host) = devices();
    let cancel = Request::default();
    let server = PinnedServer::new();
    let settings_for = |profile| {
        serde_json::from_value::<Settings>(json!({"mode":"direct","profile":profile})).unwrap()
    };
    let disabled = settings_for(server.profile.clone());
    assert!(matches!(
        open(client, host.fingerprint(), host.cert_der(), &cancel, false, &disabled, true),
        Err(Failure::Channel(e)) if e.kind == ChannelErrorKind::RelayFailed && !e.transient()
    ));
    let mut profile: Value = serde_json::from_str(&server.profile).unwrap();
    profile["certSha256"] = "0".repeat(64).into();
    let invalid = settings_for(profile.to_string());
    assert_eq!(invalid.validate(), Err(-17));
    assert!(matches!(Signal::new(&cancel, &invalid),
        Err(Failure::Channel(e)) if e.kind == ChannelErrorKind::SignalingUnavailable));
    assert!(matches!(server.listener.accept(), Err(e) if e.kind() == io::ErrorKind::WouldBlock));
}

#[test]
fn windows_1_3_registration_is_not_a_clock_or_network_error() {
    use crate::lan_ffi::{status, WAN_NO_QUIC, WAN_RATE_LIMIT, WAN_SETUP, WAN_SIGNAL_AUTH};
    let (client, host) = devices();
    let cancel = Request::default();
    let server = PinnedServer::new();
    let settings: Settings = serde_json::from_value(json!({
        "mode":"direct", "profile":server.profile
    }))
    .unwrap();
    // v1.3.0 registers pair-open with "turn" and polls with poll-turn.
    // The current coordinator returns TURN flags, but no QUIC flags.
    let mut legacy = location(host);
    for flag in ["pairQuicV1", "pairQuicOnlyV1"] {
        legacy.as_object_mut().unwrap().remove(flag);
    }
    std::thread::scope(|scope| {
        scope.spawn(|| {
            let caps = json!({"protocol":2,"capabilities":[ice::PAIR_CAPABILITY, ice::CAPABILITY]});
            assert!(server.reply(200, Some(caps.clone())).is_none());
            let pair = server.reply(200, Some(legacy)).unwrap();
            assert_eq!(pair.op, "pair-locate");
            let paired = json!({"base":BASE, "clientTurnSupported":true, "relaySupported":true});
            assert!(server.reply(200, Some(caps.clone())).is_none());
            assert_eq!(server.reply(200, Some(paired)).unwrap().op, "locate");
            for code in [401, 429, 503] {
                assert!(server.reply(200, Some(caps.clone())).is_none());
                assert_eq!(server.reply(code, None).unwrap().op, "pair-locate");
            }
        });
        let pair = || {
            let result = open_pair(
                client,
                pairing::OneTimeCode::new(CODE.into()),
                &cancel,
                &|_| panic!("no claim for an unsupported computer"),
                &settings,
            );
            status(result.err().expect("pairing must stop before the offer"))
        };
        assert_eq!(pair(), WAN_NO_QUIC);
        let result = open(
            client,
            host.fingerprint(),
            host.cert_der(),
            &cancel,
            false,
            &settings,
            false,
        );
        assert_eq!(status(result.err().expect("no legacy bridge")), WAN_NO_QUIC);
        assert_eq!(pair(), WAN_SIGNAL_AUTH);
        assert_eq!(pair(), WAN_RATE_LIMIT);
        assert_eq!(pair(), WAN_SETUP);
    });
}

#[test]
fn legacy_service_stops_before_any_code_or_identity_is_sent() {
    use crate::lan_ffi::{status, WAN_SIGNAL_CAPABILITIES};
    let (client, host) = devices();
    let cancel = Request::default();
    let server = PinnedServer::new();
    let settings: Settings = serde_json::from_value(json!({
        "mode":"direct", "profile":server.profile
    }))
    .unwrap();
    std::thread::scope(|scope| {
        scope.spawn(|| {
            let legacy = json!(["paired-v2", "client-turn", "pair-code-v1"]);
            for flags in [
                legacy.clone(),
                json!([ice::CAPABILITY]),
                json!([ice::PAIR_CAPABILITY]),
                legacy,
            ] {
                let caps = json!({"protocol":2, "capabilities":flags});
                assert!(server.reply(200, Some(caps)).is_none());
            }
        });
        for _ in 0..3 {
            let result = open_pair(
                client,
                pairing::OneTimeCode::new(CODE.into()),
                &cancel,
                &|_| panic!("a GET cannot claim a device"),
                &settings,
            );
            assert_eq!(status(result.err().unwrap()), WAN_SIGNAL_CAPABILITIES);
        }
        let result = open(
            client,
            host.fingerprint(),
            host.cert_der(),
            &cancel,
            false,
            &settings,
            false,
        );
        assert_eq!(status(result.err().unwrap()), WAN_SIGNAL_CAPABILITIES);
    });
    assert!(matches!(server.listener.accept(), Err(e) if e.kind() == io::ErrorKind::WouldBlock));
}

#[test]
fn only_new_grants_retry_a_missing_registration_over_pinned_https() {
    let (client, host) = devices();
    let cancel = Request::default();
    let attempt = Handshake::new(client, &cancel).unwrap();
    let locate = attempt.sign("locate", host.fingerprint(), "").unwrap();
    let pair = attempt
        .sign("pair-locate", pairing::UNPAIRED_HOST_SENTINEL, CODE)
        .unwrap();
    let server = PinnedServer::new();
    let settings: Settings = serde_json::from_value(json!({
        "mode":"direct", "profile":server.profile
    }))
    .unwrap();
    settings.validate().unwrap();
    let signal = Signal::new(&cancel, &settings).unwrap();
    std::thread::scope(|scope| {
        scope.spawn(|| {
            for (expected, status) in [(&pair, 404), (&locate, 404), (&locate, 404), (&locate, 204)]
            {
                let request = server.reply(status, None).unwrap();
                assert!(serde_json::to_value(request).unwrap() == json!(expected));
            }
        });
        assert!(matches!(
            signal.send(&pair, Exchange::Pair),
            Err(Failure::Channel(e)) if e.kind == ChannelErrorKind::PairCodeInvalid
        ));
        assert!(matches!(
            signal.send(&locate, Exchange::Normal),
            Err(Failure::Channel(e)) if e.kind == ChannelErrorKind::HostOffline
        ));
        assert_eq!(signal.send(&locate, Exchange::Registration), Ok(None));
    });
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn fixed_quic_pins_the_signed_endpoint_and_port_block() {
    let _serial = BRIDGES.lock().await;
    let (client, host) = devices();
    let h = host.fingerprint();
    let c = client.fingerprint();
    let socket = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
    let addr = socket.local_addr().unwrap();
    let (_grant, authorized) = watch::channel(true);
    let cancel = Request::default();
    let mut listener = Some((socket, authorized));
    for (expected, base) in [
        ("127.0.0.1:1".parse().unwrap(), BASE),
        (addr, BASE + 1),
        (addr, BASE),
    ] {
        let mut bridge = None;
        let mut signed = None;
        let result = Handshake::new(client, &cancel).unwrap().fixed(
            h,
            host.cert_der(),
            base,
            expected,
            |msg| {
                if msg.op == "read" {
                    return Ok(signed.take());
                }
                assert_eq!(msg.op, "offer");
                assert_eq!(msg.data, quic::OFFER);
                let answer = host
                    .wan_identity()
                    .unwrap()
                    .sign(
                        "answer",
                        h,
                        c,
                        &msg.session,
                        &quic::answer_data(addr, BASE).unwrap(),
                    )
                    .unwrap();
                if expected == addr && base == BASE {
                    let session =
                        flashlink_wan_tunnel::PairedSession::verify(msg, &answer, &msg.session)
                            .unwrap();
                    let (socket, permit) = listener.take().unwrap();
                    let config = HostBridgeConfig {
                        base_port: BASE,
                        sidecar_port: BASE - 8,
                        bind_addr: addr,
                        expected_client_fingerprint: c.into(),
                        tuning: TransportTuning::paired_streaming(),
                    };
                    bridge = Some(tokio::spawn(async move {
                        HostBridge::start_bound(
                            &host.tunnel_identity().unwrap(),
                            config,
                            socket,
                            session,
                            permit,
                        )
                        .await
                        .unwrap()
                    }));
                }
                signed = Some(json!(answer));
                Ok(None)
            },
        );
        if let Some(server) = bridge {
            let opened = result.unwrap().ready().unwrap();
            assert!(opened.fixed && !opened.relay && !opened.backup);
            let host = server.await.unwrap();
            assert_eq!(opened.playback_state(), 1);
            opened.tunnel.close();
            host.shutdown().await;
        } else {
            assert!(matches!(result, Err(Failure::Identity)));
        }
    }
}

// The first signed answer points to a silent socket on this machine. The
// second uses the local TURN fixture. Both go through the real WAN open
// entry point, including pinned TLS, fresh locate and capability probes.
async fn exercise_handoff(ip: Ipv4Addr, server: PinnedServer, settings: Settings) {
    let (client, host) = devices();
    let h = host.fingerprint();
    let c = client.fingerprint();
    let (_grant, authorized) = watch::channel(true);
    let task = tokio::task::spawn_blocking(move || {
        let sink = UdpSocket::bind((ip, 0)).unwrap();
        let port = sink.local_addr().unwrap().port();
        let mut previous = String::new();
        let mut host_task = None;
        for relay in [false, true] {
            let caps = json!({"protocol":flashlink_wan_signaling::PROTOCOL_VERSION,
                "capabilities":[ice::CAPABILITY, ice::TURN_CAPABILITY]});
            assert!(server.reply(200, Some(caps)).is_none());
            let locate = server
                .reply(
                    200,
                    Some(json!({
                        "base":BASE, "pairedQuicIceV1":true, "pairedQuicIceTurnV1":true,
                        "clientTurnSupported":true, "relaySupported":true
                    })),
                )
                .unwrap();
            assert_eq!(locate.op, "locate");
            assert_ne!(locate.session, previous);
            previous = locate.session;
            let offer = server.reply(204, None).unwrap();
            let mut agent = None;
            let data = if relay {
                let desc = NetworkIce::verify_turn_offer(&offer, &previous, h, c).unwrap();
                let host_agent = Agent::answer_turn(desc, STUN).unwrap();
                let data =
                    ice::turn_answer_data(&offer.data, &host_agent.description().unwrap(), BASE)
                        .unwrap();
                agent = Some(host_agent);
                data
            } else {
                NetworkIce::verify_offer(&offer, &previous, h, c).unwrap();
                let desc = format!(
                    "a=ice-ufrag:Hr45\r\na=ice-pwd:0123456789abcdefghij+/\r\n\
                    a=candidate:1 1 UDP 2130706431 {ip} {port} typ host\r\n\
                    a=end-of-candidates\r\na=ice-options:ice2\r\n"
                );
                ice::answer_data(&offer.data, &desc, BASE).unwrap()
            };
            let answer = host
                .wan_identity()
                .unwrap()
                .sign("answer", h, c, &previous, &data)
                .unwrap();
            let read = server.reply(200, Some(json!(answer))).unwrap();
            assert_eq!(read.op, "read");
            assert_eq!(read.session, previous);
            if let Some(agent) = agent {
                let permit = authorized.clone();
                host_task = Some(tokio::spawn(async move {
                    let identity = host.tunnel_identity().unwrap();
                    let session =
                        NetworkIce::verify_turn(&offer, &answer, &offer.session, h, c, BASE)
                            .unwrap();
                    let (session, path) = session.nominate(agent, &identity).await.unwrap();
                    let config = HostBridgeConfig {
                        base_port: BASE,
                        sidecar_port: BASE - 8,
                        bind_addr: path.local_addr().unwrap(),
                        expected_client_fingerprint: c.into(),
                        tuning: TransportTuning::paired_streaming(),
                    };
                    HostBridge::start_ice(&identity, config, path, session, permit)
                        .await
                        .unwrap()
                }));
            }
        }
        host_task.unwrap()
    });
    let opened = open(
        client,
        h,
        host.cert_der(),
        &Request::default(),
        false,
        &settings,
        false,
    )
    .unwrap();
    assert!(opened.relay && !opened.backup);
    assert!(opened.tunnel.stats().contains("path=personal_turn"));
    assert_eq!(opened.playback_state(), 1);
    let bridge = task.await.unwrap().await.unwrap();
    opened.tunnel.close();
    assert_eq!(opened.playback_state(), -2);
    bridge.shutdown().await;
}
