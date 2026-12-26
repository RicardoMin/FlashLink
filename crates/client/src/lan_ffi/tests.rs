// SPDX-License-Identifier: GPL-3.0-only
//! Exercise the same blocking ABI as Swift, with no files or external network.
use super::*;
use crate::identity::cert_fingerprint;
use crate::{c_api::fl_client_session_prepare, fl_client_begin, fl_client_event};
use rustls::pki_types::{CertificateDer, PrivatePkcs8KeyDer};
use rustls::server::WebPkiClientVerifier;
use rustls::{RootCertStore, ServerConfig, ServerConnection, StreamOwned};
use serde_json::{json, Value};
use std::io::{BufRead, BufReader, ErrorKind, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::thread;
use std::time::Instant;

const ADDRESS: &str = "127.0.0.1";
const UUID: &str = "dc857a09-efde-47b8-9cbb-e0c868065234";

type Notifications = Vec<(i32, Vec<u8>)>;

extern "C" fn notify(ctx: *mut c_void, kind: i32, bytes: *const u8, len: usize) -> i32 {
    // SAFETY: the caller lends the event vector and payload for this synchronous call.
    unsafe {
        let events = &mut *ctx.cast::<Notifications>();
        events.push((kind, std::slice::from_raw_parts(bytes, len).to_vec()));
    }
    i32::from(kind == 1)
}

fn accept(listener: &TcpListener, path: &str) -> TcpStream {
    let timeout = Duration::from_secs(5);
    let deadline = Instant::now() + timeout;
    let socket = loop {
        match listener.accept() {
            Ok((socket, _)) => break socket,
            Err(e) if e.kind() == ErrorKind::WouldBlock && Instant::now() < deadline => {
                thread::sleep(Duration::from_millis(5));
            }
            Err(e) => panic!("waiting for {path}: {e}"),
        }
    };
    socket.set_nonblocking(false).unwrap();
    socket.set_read_timeout(Some(timeout)).unwrap();
    socket.set_write_timeout(Some(timeout)).unwrap();
    socket
}

fn respond(
    conn: &mut (impl Read + Write),
    client: &ClientIdentity,
    path: &str,
    body: &str,
) -> String {
    let mut reader = BufReader::new(&mut *conn);
    let mut line = String::new();
    reader.read_line(&mut line).unwrap();
    let request = line
        .strip_prefix("GET ")
        .unwrap()
        .split_ascii_whitespace()
        .next()
        .unwrap();
    let (actual, query) = request.split_once('?').unwrap();
    assert_eq!(actual, path);
    assert!(query
        .split('&')
        .any(|v| v.strip_prefix("uniqueid=") == Some(client.unique_id())));
    for header in reader.lines() {
        if header.unwrap().is_empty() {
            break;
        }
    }
    let xml = format!(r#"<root status_code="200">{body}</root>"#);
    write!(
        conn,
        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{xml}",
        xml.len()
    )
    .unwrap();
    conn.flush().unwrap();
    query.to_owned()
}

fn invoke(
    identity: &[u8],
    target: &Value,
    saved: Option<&Value>,
    cancel: bool,
    events: &mut Notifications,
) -> Result<Value, i32> {
    let input = serde_json::to_vec(target).unwrap();
    let record = saved
        .map(|s| serde_json::to_vec(s).unwrap())
        .unwrap_or_default();
    let req = unsafe { fl_client_begin(ADDRESS.as_ptr(), ADDRESS.len()) };
    assert!(req > 0);
    let attempt = fl_client_session_prepare(req, 0, 1, 0);
    assert!(attempt > 0);
    if cancel {
        fl_client_lan_cancel(req, attempt);
    }
    let mut output = [0u8; 8192];
    // SAFETY: all buffers and callback state live until the blocking call returns.
    let n = unsafe {
        fl_client_lan_launch(
            req,
            attempt,
            input.as_ptr(),
            input.len(),
            identity.as_ptr(),
            identity.len(),
            record.as_ptr(),
            record.len(),
            std::ptr::from_mut(events).cast(),
            Some(notify),
            output.as_mut_ptr(),
            output.len(),
        )
    };
    assert_eq!(fl_client_event(req, 2), 1);
    if n <= 0 {
        assert!(output.iter().all(|&b| b == 0));
        return Err(n);
    }
    Ok(serde_json::from_slice(&output[..n as usize]).unwrap())
}

fn deny_pairing(
    consent: &TcpListener,
    http: &TcpListener,
    consent_tls: &Arc<ServerConfig>,
    client: &ClientIdentity,
    show_code: bool,
) -> String {
    let mut conn = StreamOwned::new(
        ServerConnection::new(consent_tls.clone()).unwrap(),
        accept(consent, "consent"),
    );
    let mut line = String::new();
    BufReader::new(&mut conn).read_line(&mut line).unwrap();
    let fields: Vec<_> = line.split_ascii_whitespace().collect();
    assert_eq!(fields.len(), 4);
    assert_eq!(fields[0], "FLASHLINK_PAIR/1");
    let (token, pin) = (fields[1], fields[2]);
    assert_eq!(token.len(), 32);
    assert!(token
        .bytes()
        .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b)));
    assert_eq!(fields[3], "iPad");
    conn.write_all(if show_code { b"OK\n" } else { b"NO\n" })
        .unwrap();
    conn.flush().unwrap();
    if show_code {
        respond(
            &mut accept(http, "/serverinfo"),
            client,
            "/serverinfo",
            &format!("<uniqueid>{UUID}</uniqueid><PairStatus>0</PairStatus>"),
        );
        let query = respond(
            &mut accept(http, "/pair"),
            client,
            "/pair",
            "<paired>0</paired>",
        );
        assert!(query.contains(&format!("devicename=FlashLink-{token}&")));
        assert!(query.contains("phrase=getservercert&"));
        assert!(query.contains(&format!(
            "clientcert={}",
            gamestream::hex_upper(client.cert_pem())
        )));
    }
    pin.to_owned()
}

#[test]
fn lan_pairing_denial_and_verified_desktop_launch_or_resume() {
    let mut identity = vec![0; 16_384];
    let n = unsafe { fl_client_lan_identity(identity.as_mut_ptr(), identity.len()) };
    assert!(n > 0);
    identity.truncate(n as usize);
    let client = ClientIdentity::from_saved(&identity).unwrap();
    let mut roots = RootCertStore::empty();
    roots
        .add(CertificateDer::from(client.cert_der().to_vec()))
        .unwrap();
    let verifier = WebPkiClientVerifier::builder(Arc::new(roots))
        .build()
        .unwrap();
    let server = rcgen::generate_simple_self_signed(vec!["localhost".into()]).unwrap();
    let cert = server.cert.der();
    let tls = Arc::new(
        ServerConfig::builder()
            .with_client_cert_verifier(verifier)
            .with_single_cert(
                vec![cert.clone()],
                PrivatePkcs8KeyDer::from(server.key_pair.serialize_der()).into(),
            )
            .unwrap(),
    );
    // The consent channel pins the host before the client has been approved.
    let consent_tls = Arc::new(
        ServerConfig::builder()
            .with_no_client_auth()
            .with_single_cert(
                vec![cert.clone()],
                PrivatePkcs8KeyDer::from(server.key_pair.serialize_der()).into(),
            )
            .unwrap(),
    );
    // GameStream HTTPS is base - 5, consent is base - 8, RTSP is base + 21.
    let (listener, consent, http, base) = (0..64)
        .find_map(|_| {
            let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
            let https = listener.local_addr().unwrap().port();
            if !(1027..=65509).contains(&https) {
                return None;
            }
            let consent = TcpListener::bind((Ipv4Addr::LOCALHOST, https - 3)).ok()?;
            let http = TcpListener::bind((Ipv4Addr::LOCALHOST, https + 5)).ok()?;
            Some((listener, consent, http, https + 5))
        })
        .expect("three available loopback ports at the GameStream offsets");
    for socket in [&listener, &consent, &http] {
        socket.set_nonblocking(true).unwrap();
    }
    let url = format!("rtspenc://{ADDRESS}:{}", base + 21);
    let input = json!({
        "address": ADDRESS, "port": base, "id": cert_fingerprint(cert.as_ref()),
        "pairing": false, "device_name": "iPad"
    });
    let record = json!({
        "uuid": UUID, "certificate": cert.as_ref(), "client_id": client.fingerprint()
    });
    // One test owns the process-wide C API seat. Each attempt must release it.
    let assert_idle = || {
        for socket in [&listener, &consent, &http] {
            assert!(matches!(socket.accept(), Err(e) if e.kind() == ErrorKind::WouldBlock));
        }
    };
    // The PC may decline immediately, or after showing a confirmation code.
    // Neither response may trigger a save notification or a launch.
    let mut first = input.clone();
    first["pairing"] = json!(true);
    first["settings"] = json!({"quality":"economy", "play_local_audio":false});
    for invalid in [
        Value::Null,
        json!({}),
        json!(["economy", false]),
        json!({"quality":"economy"}),
        json!({"play_local_audio":true}),
        json!({"quality":"4k", "play_local_audio":false}),
        json!({"quality":"Balanced", "play_local_audio":true}),
        json!({"quality":{"clarity":null}, "play_local_audio":true}),
        json!({"quality":"economy", "play_local_audio":1}),
        json!({"quality":"clarity", "play_local_audio":"false"}),
        json!({"quality":"balanced", "play_local_audio":true, "bitrate_kbps":100000}),
    ] {
        let mut bad = first.clone();
        bad["settings"] = invalid;
        let mut events = Notifications::new();
        assert_eq!(
            invoke(&identity, &bad, None, false, &mut events).err(),
            Some(INVALID)
        );
        assert!(events.is_empty());
    }
    assert_idle();
    for show_code in [false, true] {
        let mut events = Notifications::new();
        let pin = thread::scope(|scope| {
            let host =
                scope.spawn(|| deny_pairing(&consent, &http, &consent_tls, &client, show_code));
            assert_eq!(
                invoke(&identity, &first, None, false, &mut events).err(),
                Some(AUTHORIZATION)
            );
            host.join().unwrap()
        });
        if show_code {
            let code = pairing::confirmation_code(first["id"].as_str().unwrap(), &pin).unwrap();
            assert_eq!(events, [(1, code.into_bytes())]);
        } else {
            assert!(events.is_empty());
        }
        assert_idle();
    }

    let launch = |target: &Value, saved: &Value, cancel: bool| {
        let mut events = Notifications::new();
        let result = invoke(&identity, target, Some(saved), cancel, &mut events);
        assert!(events.is_empty());
        result
    };
    assert_eq!(launch(&input, &record, true).err(), Some(CANCELLED));
    for port in [0, 1031, 65515] {
        let mut bad = input.clone();
        bad["port"] = json!(port);
        assert_eq!(launch(&bad, &record, false).err(), Some(INVALID));
    }
    let mut bad = input.clone();
    bad["id"] = json!("0".repeat(64));
    assert_eq!(launch(&bad, &record, false).err(), Some(IDENTITY));
    let mut foreign = record.clone();
    foreign["client_id"] = json!("0".repeat(64));
    assert_eq!(launch(&input, &foreign, false).err(), Some(IDENTITY));
    assert_idle();

    let reply = |path, body: &str| {
        let mut conn = StreamOwned::new(
            ServerConnection::new(tls.clone()).unwrap(),
            accept(&listener, path),
        );
        let query = respond(&mut conn, &client, path, body);
        let peer = conn.conn.peer_certificates().unwrap();
        assert_eq!(peer[0].as_ref(), client.cert_der());
        query
    };
    // A valid TLS connection alone never permits launching on a revoked or replaced host.
    for (uuid, paired, failure) in [(UUID, 0, REVOKED), ("other", 1, IDENTITY)] {
        let info = format!("<uniqueid>{uuid}</uniqueid><PairStatus>{paired}</PairStatus>");
        thread::scope(|scope| {
            scope.spawn(|| reply("/serverinfo", &info));
            assert_eq!(launch(&input, &record, false).err(), Some(failure));
        });
        assert_idle();
    }

    // Older native callers omit settings entirely. Explicit profiles must reach
    // both the GameStream request and the player handoff on launch and resume.
    for (quality, audio, width, height, fps, bitrate) in [
        (None, true, 1920, 1080, 60, 15_000),
        (Some("economy"), false, 1280, 720, 30, 5_000),
        (Some("balanced"), false, 1920, 1080, 60, 15_000),
        (Some("clarity"), true, 1920, 1080, 60, 30_000),
    ] {
        let mut target = input.clone();
        if let Some(quality) = quality {
            target["settings"] = json!({"quality":quality, "play_local_audio":audio});
        }
        for (running, verb, tag) in [(0, "/launch", "gamesession"), (42, "/resume", "resume")] {
            let info = format!(
            "<uniqueid>{UUID}</uniqueid><PairStatus>1</PairStatus><currentgame>{running}</currentgame>"
        );
            let (payload, query) = thread::scope(|scope| {
                let server = scope.spawn(|| {
                    reply("/serverinfo", &info);
                    reply(
                        "/applist",
                        "<App><ID>42</ID><AppTitle>Desktop</AppTitle></App>",
                    );
                    reply(
                        verb,
                        &format!("<{tag}>1</{tag}><sessionUrl0>{url}</sessionUrl0>"),
                    )
                });
                let payload = launch(&target, &record, false);
                (payload.unwrap(), server.join().unwrap())
            });
            assert_eq!(payload["address"], ADDRESS);
            assert_eq!(payload["rtsp_url"], url);
            assert_eq!(payload["width"], width);
            assert_eq!(payload["height"], height);
            assert_eq!(payload["fps"], fps);
            assert_eq!(payload["bitrate_kbps"], bitrate);
            let param = |name| {
                query
                    .split('&')
                    .find_map(|item| item.strip_prefix(name))
                    .unwrap()
            };
            assert_eq!(param("appid="), "42");
            assert_eq!(param("mode="), format!("{width}x{height}x{fps}"));
            assert_eq!(param("localAudioPlayMode="), if audio { "1" } else { "0" });
            assert_eq!(param("corever="), "1");
            assert_eq!(param("rikey=").len(), 32);
            assert!(payload["aes_key_hex"] == param("rikey="));
            assert!(payload["aes_iv_u32"] == param("rikeyid=").parse::<u32>().unwrap());
        }
    }
}
