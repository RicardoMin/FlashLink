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
        open_pair(client, pairing::OneTimeCode::new("12345678".into()), &cancel, &|_| panic!()),
        Err(Failure::Channel(err)) if err.kind == ChannelErrorKind::PairCodeInvalid
    ));
    let mut service = Coordinator::embedded().unwrap();
    service.stun = STUN.into();
    service.stun_alternate = None;
    let locate = |response: Option<Value>, available: &dyn Fn(&str) -> bool| {
        Handshake::new(client, &cancel)
            .unwrap()
            .pair(&service, CODE, available, |msg| {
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
    let pair = handshake
        .pair(&service, CODE, &|id| id == host.fingerprint(), |msg| {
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
                    assert!(!relay);
                    let agent = Agent::answer(description, STUN).unwrap();
                    let data =
                        ice::pair_answer_data(&msg.data, &agent.description().unwrap(), BASE)
                            .unwrap();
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
        })
        .unwrap();
    let host_bridge = timeout(Duration::from_secs(5), task.unwrap())
        .await
        .unwrap()
        .unwrap();
    assert_eq!(operations, ["pair-locate", "pair-offer", "pair-read"]);
    assert_eq!(pair.id, host.fingerprint());
    assert_eq!(pair.certificate, host.cert_der());
    assert_eq!(pair.name, "书房电脑");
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

#[test]
fn only_new_grants_retry_a_missing_registration_over_pinned_https() {
    use rustls::{pki_types::PrivatePkcs8KeyDer, ServerConfig, ServerConnection, StreamOwned};
    use std::{
        io::{BufRead, BufReader, Read, Write},
        thread,
    };

    let (client, host) = devices();
    let cancel = Request::default();
    let attempt = Handshake::new(client, &cancel).unwrap();
    let locate = attempt.sign("locate", host.fingerprint(), "").unwrap();
    let pair = attempt
        .sign("pair-locate", pairing::UNPAIRED_HOST_SENTINEL, CODE)
        .unwrap();
    let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
    listener.set_nonblocking(true).unwrap();
    let tls = rcgen::generate_simple_self_signed(vec!["127.0.0.1".into()]).unwrap();
    let config = json!({
        "url": format!("https://{}", listener.local_addr().unwrap()),
        "stun":STUN,
        "certSha256":pairing::fingerprint(tls.cert.der()),
        "caPem":tls.cert.pem(),
    });
    let signal = Signal {
        service: Coordinator::from_profile(&serde_json::to_vec(&config).unwrap()).unwrap(),
        cancel: &cancel,
    };
    let server = Arc::new(
        ServerConfig::builder()
            .with_no_client_auth()
            .with_single_cert(
                vec![tls.cert.der().clone()],
                PrivatePkcs8KeyDer::from(tls.key_pair.serialize_der()).into(),
            )
            .unwrap(),
    );

    thread::scope(|scope| {
        scope.spawn(|| {
            // Verify the entire original signed envelope, including nonce.
            for (expected, status) in [(&pair, 404), (&locate, 404), (&locate, 404), (&locate, 204)]
            {
                let end = Instant::now() + Duration::from_secs(5);
                let socket = loop {
                    match listener.accept() {
                        Ok((socket, _)) => break socket,
                        Err(e) if e.kind() == io::ErrorKind::WouldBlock && Instant::now() < end => {
                            thread::sleep(Duration::from_millis(5))
                        }
                        Err(e) => panic!("waiting for coordinator request: {e}"),
                    }
                };
                socket.set_nonblocking(false).unwrap();
                socket
                    .set_read_timeout(Some(Duration::from_secs(5)))
                    .unwrap();
                let mut conn =
                    StreamOwned::new(ServerConnection::new(server.clone()).unwrap(), socket);
                let mut reader = BufReader::new(&mut conn);
                let mut line = String::new();
                loop {
                    line.clear();
                    assert!(reader.read_line(&mut line).unwrap() > 0);
                    if line == "\r\n" {
                        break;
                    }
                }
                let body = serde_json::to_vec(expected).unwrap();
                let mut data = vec![0; body.len()];
                reader.read_exact(&mut data).unwrap();
                assert!(body == data);
                write!(
                    conn,
                    "HTTP/1.1 {status} test\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                )
                .unwrap();
                conn.flush().unwrap();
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
