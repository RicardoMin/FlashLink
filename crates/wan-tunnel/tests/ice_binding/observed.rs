// SPDX-License-Identifier: GPL-3.0-only
//! Use real libjuice sockets and signed descriptions. All traffic stays local.
use super::{client, host, ice, sign, BASE, IP, SESSION};
use flashlink_wan_signaling::ice as wire;
use flashlink_wan_tunnel::{ice_agent::Agent, NetworkIce, TunnelError};
use std::net::{Ipv4Addr, SocketAddr, UdpSocket};
use std::thread;
use std::time::{Duration, Instant};

fn observer(mapped_port: u16) -> (String, thread::JoinHandle<SocketAddr>) {
    delayed_observer(Ipv4Addr::new(203, 0, 113, 5), mapped_port, 0, 0)
}

fn delayed_observer(
    mapped_ip: Ipv4Addr,
    mapped_port: u16,
    drop_count: usize,
    delay_ms: u64,
) -> (String, thread::JoinHandle<SocketAddr>) {
    let socket = UdpSocket::bind((IP, 0)).unwrap();
    let url = format!("stun:{}", socket.local_addr().unwrap());
    socket
        .set_read_timeout(Some(Duration::from_secs(3)))
        .unwrap();
    let observed = thread::spawn(move || {
        let mut packet = [0; 1024];
        for _ in 0..drop_count {
            socket.recv_from(&mut packet).unwrap();
        }
        let (size, src) = socket.recv_from(&mut packet).unwrap();
        assert!(size >= 20 && packet[..2] == [0, 1]);
        thread::sleep(Duration::from_millis(delay_ms));
        let mut reply = vec![1, 1, 0, 12];
        reply.extend_from_slice(&packet[4..20]);
        reply.extend_from_slice(&[0, 0x20, 0, 8, 0, 1]);
        reply.extend_from_slice(&(mapped_port ^ 0x2112).to_be_bytes());
        reply.extend_from_slice(&(u32::from(mapped_ip) ^ 0x2112a442).to_be_bytes());
        socket.send_to(&reply, src).unwrap();
        src
    });
    (url, observed)
}

// Exercise discovery, signed direct nomination and the authenticated QUIC
// READY exchange on one machine. The simulated NAT points at an inert local
// socket so that even a connectivity check to the mapped address stays local.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[ignore = "local direct-path latency comparison, requires an IPv4 interface"]
async fn stun_direct_timings() {
    use flashlink_wan_tunnel::{ClientBridge, ClientBridgeConfig, HostBridge, HostBridgeConfig};
    use tokio::sync::watch;
    let hid = host().tunnel();
    let cid = client().tunnel();
    let (stun, ready) = observer(50000);
    let sample = Agent::offer(&stun).unwrap().description().unwrap();
    ready.join().unwrap();
    let local = wire::candidates(&sample)
        .unwrap()
        .into_iter()
        .find_map(|a| match a.ip() {
            std::net::IpAddr::V4(ip) if !ip.is_documentation() => Some(ip),
            _ => None,
        })
        .unwrap();
    let sink = UdpSocket::bind((local, 0)).unwrap();
    let port = sink.local_addr().unwrap().port();
    let silent = UdpSocket::bind((IP, 0)).unwrap();
    let silent_url = format!("stun:{}", silent.local_addr().unwrap());
    for (name, losses, delay_ms) in [
        ("fast", 0, 0),
        ("retry", 1, 50),
        ("slow", 1, 850),
        ("alternate", 0, 0),
        ("silent", 0, 0),
    ] {
        let (primary, alternate, worker) = match name {
            "silent" => (silent_url.clone(), String::new(), None),
            "alternate" => {
                let (url, worker) = delayed_observer(local, port, 0, 0);
                (silent_url.clone(), url, Some(worker))
            }
            _ => {
                let (url, worker) = delayed_observer(local, port, losses, delay_ms);
                (url, String::new(), Some(worker))
            }
        };
        let start = Instant::now();
        let viewer = Agent::offer_observed(&primary, &alternate).unwrap();
        let gather = start.elapsed();
        let desc = viewer.description().unwrap();
        let mapped = wire::candidates(&desc)
            .unwrap()
            .contains(&sink.local_addr().unwrap());
        // Report missing mappings even on the old policy. The non-ignored
        // tests below enforce the expected coverage on the current policy.
        let offer = sign("offer", &wire::offer_data(&desc).unwrap());
        let remote =
            NetworkIce::verify_offer(&offer, SESSION, hid.fingerprint(), cid.fingerprint())
                .unwrap();
        let (url, host_worker) = delayed_observer(local, port, 0, 0);
        let server = Agent::answer_observed(remote, &url, "").unwrap();
        let base = 29300;
        let reply = wire::answer_data(&offer.data, &server.description().unwrap(), base).unwrap();
        let answer = sign("answer", &reply);
        let verify = || {
            NetworkIce::verify(
                &offer,
                &answer,
                SESSION,
                hid.fingerprint(),
                cid.fingerprint(),
                base,
            )
            .unwrap()
        };
        let (h, c) = (verify(), verify());
        let checks = Instant::now();
        let (h, c) = tokio::join!(h.nominate(server, &hid), c.nominate(viewer, &cid));
        let (room, h) = h.unwrap();
        let (session, c) = c.unwrap();
        let nomination = checks.elapsed();
        let (_permit, authorized) = watch::channel(true);
        let start_quic = Instant::now();
        let server = HostBridge::start_ice(
            &hid,
            HostBridgeConfig {
                base_port: base,
                sidecar_port: 1,
                bind_addr: h.local_addr().unwrap(),
                expected_client_fingerprint: cid.fingerprint().into(),
                tuning: Default::default(),
            },
            h,
            room,
            authorized,
        )
        .await
        .unwrap();
        let viewer = ClientBridge::connect_ice(
            &cid,
            ClientBridgeConfig {
                base_port: 31700,
                bind_addr: c.local_addr().unwrap(),
                remote_addr: c.peer_addr().unwrap(),
                expected_host_fingerprint: hid.fingerprint().into(),
                tuning: Default::default(),
            },
            c,
            session,
        )
        .await
        .unwrap();
        assert!(viewer.video_packet_size().is_some());
        eprintln!(
            "stun={name} mapped={mapped} gather_ms={} nomination_ms={} handshake_ms={} total_ms={}",
            gather.as_millis(),
            nomination.as_millis(),
            start_quic.elapsed().as_millis(),
            start.elapsed().as_millis()
        );
        viewer.shutdown().await;
        server.shutdown().await;
        host_worker.join().unwrap();
        if let Some(worker) = worker {
            worker.join().unwrap();
        }
    }
}

#[test]
fn two_observers_compare_the_same_socket_without_guessing_a_nat_type() {
    for (port, expected) in [(50000, "same"), (50001, "changed")] {
        let (primary, a) = observer(50000);
        let (alternate, b) = observer(port);
        let agent = Agent::offer_observed(&primary, &alternate).unwrap();
        assert_eq!(a.join().unwrap(), b.join().unwrap());
        assert_eq!(agent.mapping(), expected);
    }
    let (primary, a) = observer(50000);
    let agent = Agent::offer_observed(&primary, &primary).unwrap();
    a.join().unwrap();
    assert_eq!(agent.mapping(), "primary_only");

    let silent = UdpSocket::bind((IP, 0)).unwrap();
    let silent_url = format!("stun:{}", silent.local_addr().unwrap());
    let (primary, a) = observer(50000);
    let started = std::time::Instant::now();
    let agent = Agent::offer_observed(&primary, &silent_url).unwrap();
    a.join().unwrap();
    assert_eq!(agent.mapping(), "primary_only");
    assert!(started.elapsed() < Duration::from_millis(800));

    let (alternate, b) = observer(50001);
    let started = Instant::now();
    let agent = Agent::offer_observed(&silent_url, &alternate).unwrap();
    let elapsed = started.elapsed();
    b.join().unwrap();
    assert_eq!(agent.mapping(), "alternate_only");
    assert!(agent
        .description()
        .unwrap()
        .contains("203.0.113.5 50001 typ srflx"));
    assert!(
        (Duration::from_millis(500)..Duration::from_millis(1000)).contains(&elapsed),
        "{elapsed:?}"
    );
}

#[test]
fn slow_stun_is_included_before_the_signed_snapshot_is_frozen() {
    let mapped = Ipv4Addr::new(203, 0, 113, 5);
    for (losses, delay) in [(1, 850), (2, 30)] {
        let (primary, worker) = delayed_observer(mapped, 50000, losses, delay);
        let agent = Agent::offer_observed(&primary, "").unwrap();
        worker.join().unwrap();
        assert_eq!(agent.mapping(), "primary_only");
        let sdp = agent.description().unwrap();
        assert!(sdp.contains("203.0.113.5 50000 typ srflx"));
        assert!(wire::offer_data(&sdp).is_ok());
    }
}

#[test]
fn alternate_allows_a_primary_retry_and_must_survive_candidate_filtering() {
    for (alternate_port, delay) in [(50001, 30), (80, 320)] {
        let (primary, a) = delayed_observer(Ipv4Addr::new(203, 0, 113, 5), 50000, 1, delay);
        let (alternate, b) = observer(alternate_port);
        let agent = Agent::offer_observed(&primary, &alternate).unwrap();
        assert_eq!(a.join().unwrap(), b.join().unwrap());
        let sdp = agent.description().unwrap();
        assert!(sdp.contains("203.0.113.5 50000 typ srflx"));
        assert!(!sdp.contains("203.0.113.5 80 typ srflx"));
    }
}

#[derive(Clone, Copy)]
enum Peer {
    Silent,
    Empty,
    Oversized,
    Malformed,
    WrongCredentials,
}

async fn probe(peer: Peer, mixed: bool) -> TunnelError {
    let (primary, a) = observer(50000);
    let agent = Agent::offer_observed(&primary, "").unwrap();
    a.join().unwrap();
    assert_eq!(agent.mapping(), "primary_only");
    let description = agent.description().unwrap();
    let here = wire::candidates(&description)
        .unwrap()
        .into_iter()
        .filter(|a| a.ip().to_string() != "203.0.113.5")
        // Match the IPv4 observer on dual-stack hosts whenever possible.
        .min_by_key(SocketAddr::is_ipv6)
        .unwrap();
    let sink = UdpSocket::bind((here.ip(), 0)).unwrap();
    sink.set_read_timeout(Some(Duration::from_secs(4))).unwrap();
    let remote =
        ice(sink.local_addr().unwrap().port(), "Hr45").replace("127.0.0.1", &here.ip().to_string());
    let offer = sign("offer", &wire::offer_data(&description).unwrap());
    let answer = sign(
        "answer",
        &wire::answer_data(&offer.data, &remote, BASE).unwrap(),
    );
    let transcript = NetworkIce::verify(
        &offer,
        &answer,
        SESSION,
        host().signing.id(),
        client().signing.id(),
        BASE,
    )
    .unwrap();
    let fixture = thread::spawn(move || {
        let mut buf = [0; 2048];
        let (n, src) = sink.recv_from(&mut buf).unwrap();
        assert!(n >= 20 && buf[..2] == [0, 1]);
        match peer {
            Peer::Silent => {}
            Peer::Empty => {
                sink.send_to(&[], src).unwrap();
            }
            Peer::Oversized => {
                sink.send_to(&[0; 4097], src).unwrap();
            }
            Peer::Malformed => {
                sink.send_to(b"bad", src).unwrap();
            }
            Peer::WrongCredentials => {
                // The outgoing request uses the remote password, not the
                // local one. Echoing it fails the receiver's integrity check.
                sink.send_to(&buf[..n], src).unwrap();
            }
        }
        sink // keep the endpoint bound across retransmissions
    });
    let expect_silence = mixed && matches!(peer, Peer::Silent);
    let agent = if mixed {
        agent.with_silent_relay()
    } else {
        agent
    };
    let started = std::time::Instant::now();
    let result = transcript.nominate(agent, &client().tunnel()).await;
    assert!(started.elapsed() >= Duration::from_secs(if expect_silence { 3 } else { 10 }));
    fixture.join().unwrap();
    result.err().expect("no peer completed ICE")
}

#[tokio::test]
async fn only_verified_direct_checks_without_any_peer_traffic_report_silence() {
    let (silent, empty, oversized, malformed, auth, direct_only) = tokio::join!(
        probe(Peer::Silent, true),
        probe(Peer::Empty, true),
        probe(Peer::Oversized, true),
        probe(Peer::Malformed, true),
        probe(Peer::WrongCredentials, true),
        probe(Peer::Silent, false)
    );
    assert_eq!(silent, TunnelError::IceNoResponse);
    assert_eq!(empty, TunnelError::Network);
    assert_eq!(oversized, TunnelError::Network);
    assert_eq!(malformed, TunnelError::Network);
    assert_eq!(auth, TunnelError::Network);
    assert_eq!(direct_only, TunnelError::Network);
}
