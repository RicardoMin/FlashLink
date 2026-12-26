// SPDX-License-Identifier: GPL-3.0-only
//! Entry point for tools/wan-probe/test_windows_pair_quic.py.
use super::*;
use crate::client::identity::parse_cert_pem;
use std::env;
use std::io::Write;

fn command() -> String {
    let mut line = String::new();
    io::stdin().read_line(&mut line).unwrap();
    line.trim().to_owned()
}

#[test]
#[ignore = "requires a disposable Windows host, client and HTTPS service"]
fn windows_pair_code_probe() {
    let case = env::var("FLASHLINK_TEST_CASE").unwrap();
    let dir = PathBuf::from(env::var_os("FLASHLINK_TEST_DIR").unwrap());
    let profile = dir.join("client-profile.json");
    assert_eq!(env::var_os("FLASHLINK_WAN_CONFIG").unwrap(), profile);
    let read = |file: &str| fs::read(dir.join(file)).unwrap();
    let config: serde_json::Value = serde_json::from_slice(&read("client-profile.json")).unwrap();
    assert!(config["url"]
        .as_str()
        .unwrap()
        .starts_with("https://127.0.0.1:"));
    assert!(config["stun"]
        .as_str()
        .unwrap()
        .starts_with("stun:127.0.0.1:"));
    let identity = ClientIdentity::from_pem(
        read("client.key"),
        read("client.pem"),
        "1234567890abcdef".into(),
    )
    .unwrap();
    let turn = dir
        .join("turn.json")
        .exists()
        .then(|| serde_json::from_slice::<PersonalTurnConfig>(&read("turn.json")).unwrap());
    let code = command();
    let cancel = Request::default();
    let legacy = matches!(case.as_str(), "legacy" | "legacy_signal" | "compat");
    let start = Instant::now();
    let result = open_pairing_session(
        &dir,
        &dir,
        || {
            assert!(legacy, "attempted an unauthorized fallback to the bridge");
            Ok(PathBuf::from(env::var_os("FLASHLINK_TEST_BRIDGE").unwrap()))
        },
        &identity,
        &code,
        turn.as_ref(),
        matches!(case.as_str(), "compat" | "compat_only"),
        &cancel,
        &|_| {
            // The direct gather callback runs after locate, before any offer.
            if case == "cancel" {
                cancel.cancel();
            }
        },
    );
    if matches!(
        case.as_str(),
        "badpin" | "badturn" | "badcode" | "cancel" | "compat_only" | "no_common"
    ) {
        let Err(error) = result else {
            panic!("unexpected pairing")
        };
        match case.as_str() {
            "cancel" => {
                assert_eq!(error, Failure::Cancelled);
                // No pair-offer means no claim even when a gather started.
                assert!(locate_pair(&dir, &identity, &code, &Request::default()).is_ok());
            }
            "badpin" => assert!(
                matches!(error, Failure::Channel(e) if e.kind == WanErrorKind::SignalingUnavailable)
            ),
            "badturn" => {
                assert!(matches!(error, Failure::Channel(e) if e.kind == WanErrorKind::RelayFailed))
            }
            "badcode" => assert!(
                matches!(error, Failure::Channel(e) if e.kind == WanErrorKind::PairCodeInvalid)
            ),
            _ => assert!(matches!(error, Failure::Setup(_))),
        }
        println!("pair_probe rejected");
        return;
    }
    let (host, tunnel) = result.unwrap();
    let ready = start.elapsed().as_millis();
    assert_eq!(
        host.host_cert_der,
        parse_cert_pem(&read("host.pem")).unwrap()
    );
    assert_eq!(
        tunnel.link.carrier,
        if legacy {
            Carrier::BridgeV1
        } else {
            Carrier::QuicV2
        }
    );
    assert_eq!(tunnel.link.path == NetworkPath::Relay, case == "relay");
    assert!(!tunnel.diagnostic_summary().contains(&code));
    // A new nonce cannot locate the host with an already claimed code.
    assert!(
        matches!(locate_pair(&dir, &identity, &code, &cancel), Err(e) if e.kind == WanErrorKind::PairCodeInvalid)
    );
    let local = tunnel.local_base;
    if matches!(case.as_str(), "authorize" | "relay") {
        // The control listener is the real host implementation. Validate its
        // pinned TLS acknowledgement before the fixture can grant access.
        let gs = crate::client::gamestream::GameStreamClient::new(&identity, "127.0.0.1", local, None);
        let certificate = gs.send_consent_request(
            &host.host_id,
            &crate::client::gamestream::random_hex(16).unwrap(),
            &crate::client::random_pin().unwrap(),
            "Windows QUIC fixture",
        )
        .unwrap();
        assert_eq!(certificate, host.host_cert_der);
    }
    if !legacy {
        // A temporary client cannot expose listeners for RTSP or UDP.
        TcpListener::bind((Ipv4Addr::LOCALHOST, local + 21)).unwrap();
        for off in [9, 10, 11] {
            UdpSocket::bind((Ipv4Addr::LOCALHOST, local + off)).unwrap();
        }
    }
    println!(
        "pair_probe ready {ready} {local} {} {}",
        tunnel.link.carrier.name(),
        tunnel.link.path.name()
    );
    io::stdout().flush().unwrap();
    match command().as_str() {
        "closed" => {
            let Backend::Quic(quic) = &tunnel.backend else {
                panic!("expected QUIC")
            };
            let end = Instant::now() + Duration::from_secs(if case == "revoke" { 2 } else { 10 });
            while quic.close_reason().is_none() && Instant::now() < end {
                thread::sleep(Duration::from_millis(20));
            }
            use flashlink_wan_tunnel::TunnelError;
            if case == "revoke" {
                assert_eq!(quic.close_reason(), Some(TunnelError::Revoked));
                assert_eq!(tunnel.check_grant(), Err(Failure::Revoked));
            } else {
                assert_eq!(quic.close_reason(), Some(TunnelError::Closed));
                assert!(tunnel.check_grant().is_err());
            }
        }
        "authorize" => {
            drop(tunnel);
            let request = PairedRequest {
                state_dir: &dir,
                signal_config_dir: &dir,
                identity: &identity,
                host_id: &host.host_id,
                host_cert_der: &host.host_cert_der,
                turn: turn.as_ref(),
                compatibility: false,
                wait_for_registration: true,
                cancel: &cancel,
                progress: &|_| {},
            };
            let paired =
                open_paired_session(request, || panic!("unexpected bridge fallback")).unwrap();
            assert_eq!(paired.link.carrier, Carrier::QuicV2);
            println!("pair_probe paired {}", paired.handle.local_base);
            io::stdout().flush().unwrap();
            assert_eq!(command(), "close");
        }
        "close" => drop(tunnel),
        _ => panic!("unexpected command"),
    }
}
