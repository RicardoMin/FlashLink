// SPDX-License-Identifier: GPL-3.0-only
//! Exercise the same blocking ABI as Swift, with no files or external network.
use super::*;
use crate::c_api::{
    fl_client_session_cancel, fl_client_session_event, fl_client_session_finished,
    fl_client_session_open_link, fl_client_session_prepare, ACCEPTED, IGNORED, STOP,
};
use crate::identity::cert_fingerprint;
use crate::{fl_client_begin, fl_client_event};
use rustls::pki_types::{CertificateDer, PrivatePkcs8KeyDer};
use rustls::server::WebPkiClientVerifier;
use rustls::{RootCertStore, ServerConfig, ServerConnection, StreamOwned};
use serde_json::{json, Value};
use std::io::{BufRead, BufReader, ErrorKind, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::atomic::{AtomicBool, Ordering};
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
    let req = unsafe { fl_client_begin(ADDRESS.as_ptr(), ADDRESS.len()) };
    assert!(req > 0);
    let attempt = fl_client_session_prepare(req, 0, 1, 0);
    assert!(attempt > 0);
    if cancel {
        fl_client_lan_cancel(req, attempt);
    }
    let result = invoke_attempt(req, attempt, identity, target, saved, events);
    assert_eq!(fl_client_event(req, 2), 1);
    result
}

fn invoke_attempt(
    req: i64,
    attempt: i64,
    identity: &[u8],
    target: &Value,
    saved: Option<&Value>,
    events: &mut Notifications,
) -> Result<Value, i32> {
    let input = serde_json::to_vec(target).unwrap();
    let record = saved
        .map(|s| serde_json::to_vec(s).unwrap())
        .unwrap_or_default();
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
    if n <= 0 {
        assert!(output.iter().all(|&b| b == 0));
        return Err(n);
    }
    Ok(serde_json::from_slice(&output[..n as usize]).unwrap())
}

fn open_direct(req: i64, attempt: i64, now: i64) -> i64 {
    // SAFETY: selected is a static UTF-8 string of exactly three bytes.
    unsafe { fl_client_session_open_link(req, attempt, 1, now, b"lan".as_ptr(), 3) }
}

fn invoke_control(
    req: i64,
    attempt: i64,
    identity: &[u8],
    target: &Value,
    saved: &Value,
    cancel: &AtomicBool,
) -> Result<Value, i32> {
    let bytes = invoke_control_bytes(req, attempt, identity, target, saved, cancel)?;
    Ok(serde_json::from_slice(&bytes).unwrap())
}

fn invoke_control_bytes(
    req: i64,
    attempt: i64,
    identity: &[u8],
    target: &Value,
    saved: &Value,
    cancel: &AtomicBool,
) -> Result<Vec<u8>, i32> {
    unsafe extern "C" fn cancelled(ctx: *mut c_void) -> i32 {
        i32::from(unsafe { &*ctx.cast::<AtomicBool>() }.load(Ordering::Acquire))
    }
    let input = serde_json::to_vec(target).unwrap();
    let record = serde_json::to_vec(saved).unwrap();
    let mut output = [0u8; 32768];
    // SAFETY: the buffers and shared cancellation flag outlive this synchronous call.
    let n = unsafe {
        control::fl_client_lan_control(
            req,
            attempt,
            input.as_ptr(),
            input.len(),
            identity.as_ptr(),
            identity.len(),
            record.as_ptr(),
            record.len(),
            std::ptr::from_ref(cancel).cast_mut().cast(),
            Some(cancelled),
            output.as_mut_ptr(),
            output.len(),
        )
    };
    if n <= 0 {
        assert!(output.iter().all(|&b| b == 0));
        return Err(n);
    }
    Ok(output[..n as usize].to_vec())
}

// Shares the launch test's process-wide C API seat and paired TLS listener.
fn exercise_controls(
    (req, attempt): (i64, i64),
    identity: &[u8],
    saved: &Value,
    (address, base): (&str, u16),
    tls: &Arc<ServerConfig>,
    listener: &TcpListener,
) {
    let client = ClientIdentity::from_saved(identity).unwrap();
    let record: Record = serde_json::from_value(saved.clone()).unwrap();
    let target = json!({"address":address, "id":cert_fingerprint(&record.certificate),
        "port":base, "action":"heartbeat"});
    let cancel = AtomicBool::new(false);
    let heartbeat = || invoke_control(req, attempt, identity, &target, saved, &cancel);
    // A running player without its first frame must not publish a heartbeat.
    assert_eq!(heartbeat(), Err(CANCELLED));
    assert_eq!(fl_client_session_event(req, attempt, 2, 1_950, 0), ACCEPTED);
    for (request, generation) in [(req + 1, attempt), (req, attempt - 1)] {
        assert_eq!(
            invoke_control(request, generation, identity, &target, saved, &cancel),
            Err(CANCELLED)
        );
    }
    for (field, value) in [
        ("address", json!("192.168.1.3")),
        ("port", json!(base - 1)),
        ("id", json!("0".repeat(64))),
    ] {
        let mut bad = target.clone();
        bad[field] = value;
        assert_eq!(
            invoke_control(req, attempt, identity, &bad, saved, &cancel),
            Err(IDENTITY)
        );
    }
    for field in ["uuid", "client_id"] {
        let mut foreign = saved.clone();
        foreign[field] = json!("foreign");
        assert_eq!(
            invoke_control(req, attempt, identity, &target, &foreign, &cancel),
            Err(IDENTITY)
        );
    }
    cancel.store(true, Ordering::Release);
    assert_eq!(heartbeat(), Err(CANCELLED));
    cancel.store(false, Ordering::Release);
    assert!(matches!(listener.accept(), Err(e) if e.kind() == ErrorKind::WouldBlock));

    // Cancel after connecting but before the server answers the ClientHello.
    // No application data, even for a valid certificate, may reach this host.
    thread::scope(|scope| {
        let pending = scope.spawn(heartbeat);
        let mut conn = StreamOwned::new(
            ServerConnection::new(tls.clone()).unwrap(),
            accept(listener, "cancel during handshake"),
        );
        cancel.store(true, Ordering::Release);
        assert!(!matches!(conn.read(&mut [0]), Ok(1)));
        assert_eq!(pending.join().unwrap(), Err(CANCELLED));
    });
    cancel.store(false, Ordering::Release);

    // A device now answering at the same address cannot receive the command.
    let other = rcgen::generate_simple_self_signed(vec!["localhost".into()]).unwrap();
    let replaced = ServerConfig::builder()
        .with_no_client_auth()
        .with_single_cert(
            vec![other.cert.der().clone()],
            PrivatePkcs8KeyDer::from(other.key_pair.serialize_der()).into(),
        )
        .unwrap();
    thread::scope(|scope| {
        scope.spawn(move || {
            let mut conn = StreamOwned::new(
                ServerConnection::new(Arc::new(replaced)).unwrap(),
                accept(listener, "pin"),
            );
            assert!(conn.read(&mut [0]).is_err());
        });
        assert_eq!(heartbeat(), Err(IDENTITY));
    });

    let receive = |expected: &str| {
        let mut conn = StreamOwned::new(
            ServerConnection::new(tls.clone()).unwrap(),
            accept(listener, expected),
        );
        let mut line = String::new();
        BufReader::new((&mut conn).take(512))
            .read_line(&mut line)
            .unwrap();
        assert_eq!(line, expected);
        assert_eq!(conn.conn.alpn_protocol(), None);
        assert_eq!(
            conn.conn.peer_certificates().unwrap()[0].as_ref(),
            client.cert_der()
        );
        conn
    };
    let mut shortcut = target.clone();
    shortcut["action"] = json!("shortcut");
    let token = "0123456789abcdef".repeat(2);
    for (verb, reply, result) in [
        (
            "start",
            "SHORTCUT/1 APPROVAL\n",
            json!({"status":"APPROVAL"}),
        ),
        (
            "poll",
            "SHORTCUT/1 OK 0 10\n",
            json!({"status":"OK","vk":0,"modifiers":10}),
        ),
        (
            "cancel",
            "SHORTCUT/1 CANCELLED\n",
            json!({"status":"CANCELLED"}),
        ),
    ] {
        shortcut["capture"] = json!({"verb":verb,"token":token});
        thread::scope(|scope| {
            scope.spawn(|| {
                receive(&format!("FLASHLINK_SHORTCUT/1 {verb} {token}\n"))
                    .write_all(reply.as_bytes())
                    .unwrap()
            });
            assert_eq!(
                invoke_control(req, attempt, identity, &shortcut, saved, &cancel),
                Ok(result)
            );
        });
    }
    // A late NO must not trigger a second connection or pin this generation
    // to the old protocol after the caller has cancelled its heartbeat.
    thread::scope(|scope| {
        let pending = scope.spawn(heartbeat);
        let mut held = receive("FLASHLINK_STREAM/3\n");
        cancel.store(true, Ordering::Release);
        let _ = held.write_all(b"NO\n");
        assert_eq!(pending.join().unwrap(), Err(CANCELLED));
    });
    cancel.store(false, Ordering::Release);
    assert!(matches!(listener.accept(), Err(e) if e.kind() == ErrorKind::WouldBlock));

    // A malformed desktop reply is not permission to retry an older wire
    // format. Only a bare NO can select v1 for this play attempt.
    thread::scope(|scope| {
        scope.spawn(|| {
            receive("FLASHLINK_STREAM/3\n").write_all(b"OK\n").unwrap();
        });
        assert_eq!(heartbeat(), Err(PROTOCOL));
    });
    assert!(matches!(listener.accept(), Err(e) if e.kind() == ErrorKind::WouldBlock));
    thread::scope(|scope| {
        scope.spawn(|| {
            receive("FLASHLINK_STREAM/3\n").write_all(b"NO\n").unwrap();
            receive("FLASHLINK_STREAM/1\n").write_all(b"OK\n").unwrap();
        });
        assert_eq!(heartbeat(), Ok(json!({"status":"ok"})));
    });
    for (action, line, reply, result) in [
        (
            "heartbeat",
            "FLASHLINK_STREAM/1\n",
            "OK\n",
            json!({"status":"ok"}),
        ),
        (
            "query",
            "FLASHLINK_PRIVACY/1 query\n",
            "PRIVACY/1 OFF\n",
            json!({"status":"off"}),
        ),
        (
            "on",
            "FLASHLINK_PRIVACY/1 on\n",
            "PRIVACY/1 PREPARING\n",
            json!({"status":"preparing"}),
        ),
        (
            "query",
            "FLASHLINK_PRIVACY/1 query\n",
            "PRIVACY/1 ON\n",
            json!({"status":"on"}),
        ),
        (
            "off",
            "FLASHLINK_PRIVACY/1 off\n",
            "PRIVACY/1 UNAVAILABLE 主机忙\n",
            json!({"status":"unavailable", "reason":"主机忙"}),
        ),
        (
            "leave_restore",
            "FLASHLINK_PRIVACY/1 leave_restore\n",
            "PRIVACY/1 LEAVING\n",
            json!({"status":"leaving"}),
        ),
        (
            "leave_lock",
            "FLASHLINK_PRIVACY/1 leave_lock\n",
            "NO\n",
            json!({"status":"legacy"}),
        ),
        (
            "list",
            "FLASHLINK_DISPLAYS/1 list\n",
            "DISPLAYS/1 PRIVATE\n",
            json!({"status":"private"}),
        ),
        (
            "list",
            "FLASHLINK_DISPLAYS/1 list\n",
            "DISPLAYS/1 UNAVAILABLE\n",
            json!({"status":"unavailable"}),
        ),
        (
            "list",
            "FLASHLINK_DISPLAYS/1 list\n",
            "DISPLAYS/1 OK - 1\nX 内屏\n",
            json!({"status":"ok", "displays":[{"id":"X","name":"内屏"}]}),
        ),
        (
            "desktop",
            "FLASHLINK_DESKTOP/1 query\n",
            "DESKTOP/1 OK 1366 768 PRIMARY\n",
            json!({"status":"ok","desktop":{"size":{"width":1366,"height":768},"isVirtual":false,"modes":[]}}),
        ),
        (
            "desktop",
            "FLASHLINK_DESKTOP/1 query\n",
            "DESKTOP/1 OK 1920 1080 VIRTUAL 2048x1536 2560x1600\n",
            json!({"status":"ok","desktop":{
                "size":{"width":1920,"height":1080},"isVirtual":true,
                "modes":[{"width":2048,"height":1536},{"width":2560,"height":1600}]
            }}),
        ),
        (
            "virtual",
            "FLASHLINK_DESKTOP/1 virtual 2048 1536\n",
            "DESKTOP/1 UNAVAILABLE\n",
            json!({"status":"unavailable"}),
        ),
        (
            "virtual",
            "FLASHLINK_DESKTOP/1 virtual 2048 1536\n",
            "DESKTOP/1 OK 2048 1536 VIRTUAL\n",
            json!({"status":"ok","desktop":{"size":{"width":2048,"height":1536},"isVirtual":true,"modes":[]}}),
        ),
        (
            "select",
            "FLASHLINK_DISPLAYS/1 select abc-_9\n",
            "DISPLAYS/1 OK abc-_9 2\nX 内屏\nabc-_9 屏幕 2\n",
            json!({"status":"ok","current":"abc-_9","displays":[{"id":"X","name":"内屏"},{"id":"abc-_9","name":"屏幕 2"}]}),
        ),
    ] {
        let mut command = target.clone();
        command["action"] = json!(action);
        if action == "select" {
            command["display_id"] = json!("abc-_9");
        } else if action == "virtual" {
            command["width"] = json!(2048);
            command["height"] = json!(1536);
        }
        thread::scope(|scope| {
            scope.spawn(|| receive(line).write_all(reply.as_bytes()).unwrap());
            assert_eq!(
                invoke_control(req, attempt, identity, &command, saved, &cancel),
                Ok(result),
                "{action}"
            );
        });
    }

    // Holding back a menu response must not block a heartbeat. Cancel only
    // that menu, then retire the player while the next request is in flight.
    let mut list = target.clone();
    list["action"] = json!("list");
    let menu = AtomicBool::new(false);
    thread::scope(|scope| {
        let pending = scope.spawn(|| invoke_control(req, attempt, identity, &list, saved, &menu));
        let _held = receive("FLASHLINK_DISPLAYS/1 list\n");
        scope.spawn(|| receive("FLASHLINK_STREAM/1\n").write_all(b"OK\n").unwrap());
        assert_eq!(heartbeat(), Ok(json!({"status":"ok"})));
        menu.store(true, Ordering::Release);
        assert_eq!(pending.join().unwrap(), Err(CANCELLED));
    });
    thread::scope(|scope| {
        let pending = scope.spawn(heartbeat);
        let mut held = receive("FLASHLINK_STREAM/1\n");
        assert_eq!(fl_client_session_event(req, attempt, 5, 2_000, 0), ACCEPTED);
        let _ = held.write_all(b"OK\n");
        assert_eq!(pending.join().unwrap(), Err(CANCELLED));
    });
    assert_eq!(heartbeat(), Err(CANCELLED));
}

fn retry_after_frame_loss(req: i64, attempt: i64) -> i64 {
    assert_eq!(open_direct(req, attempt, 100), ACCEPTED);
    assert_eq!(fl_client_event(req, 1), 1);
    assert_eq!(fl_client_session_event(req, attempt, 1, 150, 0), ACCEPTED);
    assert_eq!(fl_client_session_event(req, attempt, 2, 200, 0), ACCEPTED);
    assert_eq!(fl_client_session_event(req, attempt, 3, 1_000, 0), 16_000);
    // The retry clock starts at release. Do not launch over a draining player.
    assert_eq!(fl_client_session_prepare(req, attempt, 3, 1_010), IGNORED);
    assert_eq!(
        fl_client_session_finished(req, attempt, 1_050, 1, 0),
        16_000
    );
    assert_eq!(fl_client_session_prepare(req, attempt, 3, 1_799), IGNORED);
    let next = fl_client_session_prepare(req, attempt, 3, 1_800);
    assert!(next > attempt);
    next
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

#[cfg(feature = "apple-wan")]
#[test]
fn wan_validation_and_launch_require_explicit_compatible_settings() {
    let check = |v: Value| {
        let bytes = serde_json::to_vec(&v).unwrap();
        unsafe { fl_client_wan_validate(bytes.as_ptr(), bytes.len()) }
    };
    assert_eq!(check(json!({"mode":"direct"})), 1);
    assert_eq!(check(json!({"mode":"auto"})), -18);
    assert_eq!(check(json!({"mode":"direct","profile":"{}"})), -17);
    assert_eq!(check(json!({"mode":"unknown"})), INVALID);
    assert_eq!(check(json!(["direct"])), INVALID);
    assert_eq!(
        check(json!({"mode":"relay","password":"a".repeat(MAX_INPUT)})),
        INVALID
    );
    let network = json!({"mode":"auto", "address":"turn.example.org:3478", "username":"demo", "password":"example"});
    assert_eq!(check(network.clone()), 1);
    let mut input = json!({
        "id":"a".repeat(64), "address":"192.168.0.4", "port":47989, "pairing":false,
        "device_name":"iPad", "network":network
    });
    let parse = |v: &Value| Target::parse(&serde_json::to_vec(v).unwrap(), true);
    assert_eq!(parse(&input).err(), Some(INVALID));
    input["wan"] = json!(true);
    input["force_relay"] = json!(true);
    assert!(parse(&input).is_ok());
    input["just_paired"] = json!(true);
    assert_eq!(parse(&input).err(), Some(INVALID));
    input["just_paired"] = json!(false);
    input["network"] = json!({"mode":"direct"});
    assert_eq!(parse(&input).err(), Some(INVALID));
    input["force_relay"] = json!(false);
    input["network"] = Value::Null;
    assert_eq!(parse(&input).err(), Some(INVALID));
}

#[test]
fn custom_video_requires_a_complete_bounded_profile() {
    let mode = json!({"quality":"custom", "width":3840, "height":2160, "fps":120,
                      "bitrate_kbps":150000, "play_local_audio":false});
    let parse = |v| serde_json::from_value::<StreamSettings>(v);
    assert_eq!(
        parse(mode.clone()).unwrap().video,
        (3840, 2160, 120, 150000)
    );
    for key in ["width", "height", "fps", "bitrate_kbps", "play_local_audio"] {
        let mut bad = mode.clone();
        bad.as_object_mut().unwrap().remove(key);
        assert!(parse(bad).is_err());
    }
    for (key, value) in [
        ("quality", json!("balanced")),
        ("width", json!(u32::MAX)),
        ("width", json!(385)),
        ("height", json!(3000)),
        ("height", json!(358)),
        ("fps", json!(0)),
        ("fps", json!(241)),
        ("bitrate_kbps", json!(499)),
        ("bitrate_kbps", json!(150001)),
        ("other", json!(true)),
    ] {
        let mut bad = mode.clone();
        bad[key] = value;
        assert!(parse(bad).is_err());
    }
}

// Run with the other single-seat cases. A native control disconnect may
// race the next QUIC poll. A closed channel must win even in that order.
#[cfg(feature = "apple-wan")]
fn closed_tunnel_suppresses_provisional_retry() {
    let req = unsafe { fl_client_begin(ADDRESS.as_ptr(), ADDRESS.len()) };
    let attempt = fl_client_session_prepare(req, 0, 1, 0);
    let pending = reserve(req, attempt, ADDRESS).unwrap();
    let tunnel = Arc::new(crate::quic_tunnel::QuicTunnel::new().unwrap());
    tunnel.close();
    assert!(pending
        .bridge
        .set(wan::Open {
            fixed: false,
            tunnel,
            local_base: 50000,
            remote_base: 48000,
            relay: false,
            backup: true
        })
        .is_ok());
    assert!(pending
        .peer
        .set(Peer {
            id: "test".into(),
            port: 48000,
            uuid: UUID.into(),
            client_id: "test".into()
        })
        .is_ok());
    assert_eq!(fl_client_wan_playback_state(req, attempt), 0);
    assert_eq!(
        c_api::session_open_link(req, attempt, 3, 100, "ice_direct"),
        ACCEPTED
    );
    assert_eq!(fl_client_wan_playback_state(req, attempt), -2);
    assert_eq!(fl_client_wan_playback_state(req, attempt + 1), 0);
    assert_eq!(fl_client_wan_playback_state(req + 1, attempt), 0);
    {
        let _guard = CLIENT.lock().unwrap();
        assert_eq!(fl_client_wan_playback_state(req, attempt), 0);
    }
    assert_eq!(fl_client_session_event(req, attempt, 1, 150, 0), ACCEPTED);
    assert_eq!(fl_client_session_event(req, attempt, 2, 200, 0), ACCEPTED);
    assert_eq!(fl_client_wan_playback_state(req, attempt), -2);
    assert_eq!(fl_client_session_event(req, attempt, 3, 1_000, 1), 66_000);
    assert_eq!(fl_client_wan_playback_state(req, attempt), 0);
    assert_eq!(fl_client_session_finished(req, attempt, 1_050, 1, 1), STOP);
    assert_eq!(fl_client_event(req, 2), 1);
    assert_eq!(fl_client_wan_playback_state(req, attempt), 0);
}

#[test]
fn lan_pairing_denial_and_verified_desktop_launch_or_resume() {
    #[cfg(feature = "apple-wan")]
    closed_tunnel_suppresses_provisional_retry();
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
    let mut wan_input = input.clone();
    wan_input["wan"] = json!(true);
    let mut registration = input.clone();
    registration["just_paired"] = json!(true);
    assert_eq!(launch(&registration, &record, false), Err(INVALID));
    registration["address"] = json!("");
    registration["just_paired"] = json!(false);
    assert_eq!(launch(&registration, &record, false), Err(INVALID));
    let mut wan_first = first.clone();
    wan_first["wan"] = json!(true);
    assert_eq!(
        invoke(&identity, &wan_first, None, false, &mut vec![]),
        Err(INVALID)
    );
    #[cfg(not(feature = "apple-wan"))]
    assert_eq!(launch(&wan_input, &record, false), Err(WAN_SETUP));
    #[cfg(feature = "apple-wan")]
    {
        assert_eq!(launch(&wan_input, &foreign, false), Err(IDENTITY));
        assert_eq!(launch(&wan_input, &record, true), Err(CANCELLED));
    }
    assert_idle();

    let reply = |path: &str, body: &str| {
        let mut conn = StreamOwned::new(
            ServerConnection::new(tls.clone()).unwrap(),
            accept(&listener, path),
        );
        let query = respond(&mut conn, &client, path, body);
        let peer = conn.conn.peer_certificates().unwrap();
        assert_eq!(peer[0].as_ref(), client.cert_der());
        query
    };
    let mut smart = input.clone();
    smart["smart"] = json!(true);
    let mut unreachable = smart.clone();
    let unused = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
    let port = unused.local_addr().unwrap().port();
    drop(unused);
    if port <= 65509 {
        unreachable["port"] = json!(port + 5);
        assert_eq!(launch(&unreachable, &record, false), Err(LAN_UNREACHABLE));
    }
    assert_idle();
    // A valid TLS connection alone never permits launching on a revoked or replaced host.
    for (uuid, paired, failure) in [(UUID, 0, REVOKED), ("other", 1, IDENTITY)] {
        let info = format!("<uniqueid>{uuid}</uniqueid><PairStatus>{paired}</PairStatus>");
        thread::scope(|scope| {
            scope.spawn(|| reply("/serverinfo", &info));
            assert_eq!(launch(&smart, &record, false).err(), Some(failure));
        });
        assert_idle();
    }

    let desktop = |running: i32| {
        let info = format!(
            "<uniqueid>{UUID}</uniqueid><PairStatus>1</PairStatus><currentgame>{running}</currentgame>"
        );
        reply("/serverinfo", &info);
        reply(
            "/applist",
            "<App><ID>42</ID><AppTitle>Desktop</AppTitle></App>",
        );
    };
    let sidecar = |response: &str| {
        let mut conn = StreamOwned::new(
            ServerConnection::new(tls.clone()).unwrap(),
            accept(&consent, "control"),
        );
        let mut line = String::new();
        BufReader::new((&mut conn).take(512))
            .read_line(&mut line)
            .unwrap();
        assert_eq!(
            conn.conn.peer_certificates().unwrap()[0].as_ref(),
            client.cert_der()
        );
        conn.write_all(response.as_bytes()).unwrap();
        line
    };
    let cancelled = AtomicBool::new(false);
    let mut command = json!({"id":input["id"],"address":ADDRESS,"port":base,"action":"cover"});
    // A cached image is never echoed unnecessarily. No player seat or public
    // signaling connection is needed for a paired LAN poster.
    let tag = "a".repeat(64);
    command["known"] = json!({"poster":tag,"motion":"-"});
    let header = format!("OK {tag} 0 - 0\n");
    thread::scope(|scope| {
        scope.spawn(|| {
            assert_eq!(
                sidecar(&format!("COVER/1 {header}")),
                format!("FLASHLINK_COVER/1 {tag} -\n")
            )
        });
        assert_eq!(
            invoke_control_bytes(0, 0, &identity, &command, &record, &cancelled).unwrap(),
            header.as_bytes()
        );
    });
    command.as_object_mut().unwrap().remove("known");
    command["action"] = json!("heartbeat");
    assert_eq!(
        invoke_control(0, 0, &identity, &command, &record, &cancelled),
        Err(CANCELLED)
    );

    let mut modern = smart.clone();
    modern["settings"] = json!({"quality":"balanced","play_local_audio":false});
    modern["audio"] = json!({"route":"controller","after":"mute","volume":32,"muted":false});
    for rejected in [Some(AUDIO_IN_USE), Some(MUTE_UNCONFIRMED), None] {
        thread::scope(|scope| {
            scope.spawn(|| {
                desktop(0);
                assert_eq!(sidecar("OK\n"), "FLASHLINK_AUDIO_CAPS/2\n");
                let prepare = sidecar(match rejected {
                    Some(AUDIO_IN_USE) => "AUDIO_ROUTE_IN_USE\n",
                    Some(_) => "NO\n",
                    None => "OK\n",
                });
                let id = prepare
                    .split_whitespace()
                    .nth(1)
                    .unwrap()
                    .parse::<u64>()
                    .unwrap();
                assert_eq!(
                    prepare,
                    format!("FLASHLINK_STREAM/2 {id} 1 prepare controller mute 32 0\n")
                );
                if rejected.is_some() {
                    assert_eq!(
                        sidecar("OK\n"),
                        format!(
                            "FLASHLINK_STREAM/2 {id} {} cancel controller mute 32 0\n",
                            u64::MAX
                        )
                    );
                    return;
                }
                // Hold the desktop launch until the client has renewed the
                // temporary mute. Its first live report must still supersede it.
                assert_eq!(sidecar("OK\n"), prepare);
                let query = reply(
                    "/launch",
                    &format!("<gamesession>1</gamesession><sessionUrl0>{url}</sessionUrl0>"),
                );
                assert!(query.contains("localAudioPlayMode=1"));
                for (sequence, response) in [
                    (2, "RESTRICTED OK\n"),
                    (3, "RESTRICTED NO\n"),
                    (4, "READY OK\n"),
                    (5, "NO\n"),
                ] {
                    assert_eq!(
                        sidecar(response),
                        format!("FLASHLINK_STREAM/3 {id} {sequence} live controller mute 32 0\n")
                    );
                }
                assert_eq!(
                    sidecar("OK\n"),
                    format!("FLASHLINK_STREAM/2 {id} 6 end controller mute 32 0\n")
                );
            });
            if let Some(code) = rejected {
                assert_eq!(launch(&modern, &record, false), Err(code));
                return;
            }
            let req = unsafe { fl_client_begin(ADDRESS.as_ptr(), ADDRESS.len()) };
            let attempt = fl_client_session_prepare(req, 0, 1, 0);
            let payload =
                invoke_attempt(req, attempt, &identity, &modern, Some(&record), &mut vec![])
                    .unwrap();
            assert_eq!(payload["audio_capability"], 2);
            #[cfg(feature = "apple-wan")]
            {
                // SAFETY: the two-byte path literal lives throughout the call.
                let wrong = unsafe {
                    fl_client_session_open_link(req, attempt, 2, 1_800, b"ip".as_ptr(), 2)
                };
                assert_eq!(wrong, IGNORED);
            }
            assert_eq!(open_direct(req, attempt, 1_900), ACCEPTED);
            assert_eq!(fl_client_session_event(req, attempt, 2, 1_950, 0), ACCEPTED);
            command["sample"] = modern["audio"].clone();
            command["action"] = json!("live");
            for expected in [
                Ok(json!({"status":"ok","desktop_restricted":true})),
                Ok(json!({"status":"denied","desktop_restricted":true})),
                Ok(json!({"status":"ok","desktop_restricted":false})),
                // Do not downgrade after confirming a v3 peer.
                Err(PROTOCOL),
            ] {
                assert_eq!(
                    invoke_control(req, attempt, &identity, &command, &record, &cancelled),
                    expected
                );
            }
            command["action"] = json!("end");
            assert_eq!(
                invoke_control(req, attempt, &identity, &command, &record, &cancelled),
                Ok(json!({"status":"ok"}))
            );
            command["action"] = json!("live");
            assert_eq!(
                invoke_control(req, attempt, &identity, &command, &record, &cancelled),
                Err(CANCELLED)
            );
            assert_eq!(fl_client_session_event(req, attempt, 5, 2_000, 0), ACCEPTED);
            assert_eq!(fl_client_session_finished(req, attempt, 2_010, 0, 0), STOP);
            assert_eq!(fl_client_event(req, 2), 1);
        });
        assert_idle();
    }
    // Verify a mapped endpoint independently of the saved hint or bridge.
    // The mock loopback listener is supplied after numeric endpoint validation.
    #[cfg(feature = "apple-wan")]
    {
        let mut input = wan_input.clone();
        input["address"] = json!("");
        input["port"] = json!(47989);
        input["audio"] = json!({"route":"both","after":"sync","volume":50,"muted":false});
        let target = Target::parse(&serde_json::to_vec(&input).unwrap(), true).unwrap();
        let seat = seat_host("");
        let req = unsafe { fl_client_begin(seat.as_ptr(), seat.len()) };
        let attempt = fl_client_session_prepare(req, 0, 1, 0);
        let pending = reserve(req, attempt, seat).unwrap();
        let saved = serde_json::from_value(record.clone()).unwrap();
        let address = (Ipv4Addr::LOCALHOST, base).into();
        let info = format!(
            "<uniqueid>{UUID}</uniqueid><PairStatus>1</PairStatus><currentgame>0</currentgame>"
        );
        thread::scope(|scope| {
            scope.spawn(|| {
                reply("/serverinfo", &info);
                assert_eq!(sidecar("NO\n"), "FLASHLINK_AUDIO_CAPS/2\n");
                assert_eq!(sidecar("NO\n"), "FLASHLINK_AUDIO_CAPS/1\n");
            });
            assert!(wan::native::verify(&pending, &client, &saved, address)
                .unwrap()
                .is_none());
        });
        assert_idle();
        thread::scope(|scope| {
            scope.spawn(|| {
                reply("/serverinfo", &info);
                assert_eq!(sidecar("OK\n"), "FLASHLINK_AUDIO_CAPS/2\n");
                reply(
                    "/applist",
                    "<App><ID>42</ID><AppTitle>Desktop</AppTitle></App>",
                );
                reply(
                    "/launch",
                    &format!("<gamesession>1</gamesession><sessionUrl0>{url}</sessionUrl0>"),
                );
                assert_eq!(sidecar("PRIVACY/1 OFF\n"), "FLASHLINK_PRIVACY/1 query\n");
                // This older endpoint supports v2 audio, but not v3 desktop
                // reporting. Retry the exact lease and sequence once.
                let probe = sidecar("NO\n");
                let fields = probe.strip_prefix("FLASHLINK_STREAM/3 ").unwrap();
                assert!(fields.ends_with(" 2 live both sync 50 0\n"));
                assert_eq!(sidecar("OK\n"), format!("FLASHLINK_STREAM/2 {fields}"));
            });
            let verified = wan::native::verify(&pending, &client, &saved, address)
                .unwrap()
                .unwrap();
            pending.native.set(verified.endpoint).unwrap();
            let result = super::launch(
                &pending,
                &target,
                &client,
                saved,
                Some((verified.info, verified.capability)),
            )
            .unwrap();
            let params: Value = serde_json::from_slice(&result).unwrap();
            assert_eq!(params["native"], true);
            assert_eq!(params["native_base"], base);
            assert_eq!(params["rtsp_url"], url);
            assert_eq!(params["audio_capability"], 2);
            assert_eq!(open_direct(req, attempt, 5), IGNORED);
            let open =
                unsafe { fl_client_session_open_link(req, attempt, 2, 10, b"ip".as_ptr(), 2) };
            assert_eq!(open, ACCEPTED);
            assert_eq!(fl_client_session_event(req, attempt, 2, 12, 0), ACCEPTED);
            let query = json!({"address":"","port":47989,"id":input["id"],"action":"query"});
            assert_eq!(
                invoke_control(req, attempt, &identity, &query, &record, &cancelled),
                Ok(json!({"status":"off"}))
            );
            let live = json!({"address":"","port":47989,"id":input["id"],
                "action":"live","sample":input["audio"]});
            assert_eq!(
                invoke_control(req, attempt, &identity, &live, &record, &cancelled),
                Ok(json!({"status":"ok"}))
            );
            assert_eq!(fl_client_session_event(req, attempt, 5, 15, 0), ACCEPTED);
            assert_eq!(fl_client_session_finished(req, attempt, 25, 0, 0), STOP);
            assert_eq!(fl_client_event(req, 2), 1);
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
        (Some("custom"), false, 2560, 1600, 120, 42_125),
    ] {
        let mut target = input.clone();
        if let Some(quality) = quality {
            target["settings"] = json!({"quality":quality, "play_local_audio":audio});
            if quality == "custom" {
                target["settings"]["width"] = json!(width);
                target["settings"]["height"] = json!(height);
                target["settings"]["fps"] = json!(fps);
                target["settings"]["bitrate_kbps"] = json!(bitrate);
            }
        }
        let req = unsafe { fl_client_begin(ADDRESS.as_ptr(), ADDRESS.len()) };
        assert!(req > 0);
        let first = fl_client_session_prepare(req, 0, 1, 0);
        assert!(first > 0);
        let run = |attempt| {
            let mut events = Notifications::new();
            let result =
                invoke_attempt(req, attempt, &identity, &target, Some(&record), &mut events);
            assert!(
                events.is_empty(),
                "recovery must not request consent or save a record"
            );
            result
        };
        let mut attempt = first;
        let mut first_key = None;
        for (running, verb, tag) in [(0, "/launch", "gamesession"), (42, "/resume", "resume")] {
            let session_url = format!("{url}/{attempt}");
            let (payload, query) = thread::scope(|scope| {
                let server = scope.spawn(|| {
                    desktop(running);
                    if attempt != first {
                        // A delayed cancellation during the new mTLS exchange is harmless.
                        fl_client_lan_cancel(req, first);
                    }
                    reply(
                        verb,
                        &format!("<{tag}>1</{tag}><sessionUrl0>{session_url}</sessionUrl0>"),
                    )
                });
                let payload = run(attempt);
                (payload.unwrap(), server.join().unwrap())
            });
            assert_eq!(payload["address"], ADDRESS);
            assert_eq!(payload["rtsp_url"], session_url);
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
            assert_eq!(run(attempt).err(), Some(BUSY));
            if attempt == first {
                first_key = Some(param("rikey=").to_owned());
                attempt = retry_after_frame_loss(req, first);
                fl_client_lan_cancel(req, first);
                assert_eq!(run(first).err(), Some(INVALID));
                assert_eq!(open_direct(req, first, 1_801), IGNORED);
                assert_eq!(fl_client_session_cancel(req, first, 1_802), IGNORED);
                assert_idle();
            } else {
                assert!(first_key.as_deref() != Some(param("rikey=")));
                assert_eq!(open_direct(req, attempt, 1_900), ACCEPTED);
                assert_eq!(fl_client_wan_playback_state(req, attempt), 0);
                assert_eq!(fl_client_wan_playback_state(req, first), 0);
                if quality.is_none() {
                    exercise_controls(
                        (req, attempt),
                        &identity,
                        &record,
                        (ADDRESS, base),
                        &tls,
                        &consent,
                    );
                } else {
                    assert_eq!(fl_client_session_event(req, attempt, 2, 1_950, 0), ACCEPTED);
                    assert_eq!(fl_client_session_event(req, attempt, 5, 2_000, 0), ACCEPTED);
                }
                assert_eq!(fl_client_session_finished(req, attempt, 2_010, 0, 0), STOP);
            }
        }
        assert_eq!(fl_client_event(req, 2), 1);
        assert_idle();
    }

    // The pair API accepts only a code staged once on a dedicated seat.
    // None of these malformed or cancelled calls may reach signaling.
    let pair_seat = "pair.invalid";
    for stage in [false, true] {
        let req = unsafe { fl_client_begin(pair_seat.as_ptr(), pair_seat.len()) };
        if stage {
            assert!(c_api::session_stage_pair_code(req, "abcd-efgh"));
        }
        let attempt = fl_client_session_prepare(req, 0, 1, 0);
        let invoke_pair = |input: &[u8]| {
            let mut events = Notifications::new();
            let code = unsafe {
                pair::fl_client_wan_pair(
                    req,
                    attempt,
                    input.as_ptr(),
                    input.len(),
                    identity.as_ptr(),
                    identity.len(),
                    (&mut events as *mut Notifications).cast(),
                    Some(notify),
                )
            };
            assert!(events.is_empty());
            code
        };
        if cfg!(feature = "apple-wan") {
            assert_eq!(
                invoke_pair(br#"{"device_name":"iPad","code":"ABCDEFGH"}"#),
                INVALID
            );
            assert_eq!(invoke_pair(br#"["iPhone"]"#), INVALID);
            if stage {
                fl_client_lan_cancel(req, attempt);
            }
            assert_eq!(
                invoke_pair(br#"{"device_name":"iPad"}"#),
                if stage { CANCELLED } else { PAIR_CODE }
            );
        } else {
            assert_eq!(invoke_pair(br#"{"device_name":"iPad"}"#), WAN_SETUP);
        }
        assert_eq!(fl_client_session_cancel(req, attempt, 1), STOP);
        assert_eq!(fl_client_event(req, 2), 1);
        assert_idle();
    }

    #[cfg(feature = "apple-wan")]
    for mode in ["denied", "restore", "storage", "cancel-at-save"] {
        // Simulate the local endpoints supplied by the temporary QUIC bridge.
        // A restore must save without desktop launch or LAN pairchallenge.
        let req = unsafe { fl_client_begin(pair_seat.as_ptr(), pair_seat.len()) };
        assert!(c_api::session_stage_pair_code(req, "abcd efgh"));
        let attempt = fl_client_session_prepare(req, 0, 1, 0);
        let pending = reserve(req, attempt, pair_seat).unwrap();
        c_api::session_take_pair_code(req, attempt)
            .unwrap()
            .redeem(|c| assert_eq!(c, "ABCDEFGH"));
        assert!(c_api::session_take_pair_code(req, attempt).is_none());
        let id = input["id"].as_str().unwrap();
        let temporary = wan::PairOpen {
            id: id.into(),
            name: "办公电脑".into(),
            certificate: cert.to_vec(),
            bridge: wan::Open {
                fixed: false,
                relay: false,
                backup: false,
                tunnel: Arc::new(crate::quic_tunnel::QuicTunnel::new().unwrap()),
                local_base: base,
                remote_base: 47989,
            },
        };
        let events = std::cell::RefCell::new(Notifications::new());
        let (result, pin) = thread::scope(|scope| {
            let server = scope.spawn(|| {
                let paired = u8::from(mode != "denied");
                reply(
                    "/serverinfo",
                    &format!("<uniqueid>{UUID}</uniqueid><PairStatus>{paired}</PairStatus>"),
                );
                (mode == "denied")
                    .then(|| deny_pairing(&consent, &http, &consent_tls, &client, true))
            });
            let result = pair::authorize(&pending, &client, "iPad", temporary, &|kind, bytes| {
                events.borrow_mut().push((kind, bytes.to_vec()));
                if mode == "cancel-at-save" {
                    fl_client_lan_cancel(req, attempt);
                }
                mode != "storage"
            });
            (result, server.join().unwrap())
        });
        let events = events.into_inner();
        assert_eq!(events.len(), 1);
        if let Some(pin) = pin {
            assert_eq!(result, Err(Failure::PairingTimeout));
            assert_eq!(
                events[0],
                (
                    1,
                    pairing::confirmation_code(id, &pin).unwrap().into_bytes()
                )
            );
        } else {
            assert_eq!(events[0].0, 2);
            let packet: Value = serde_json::from_slice(&events[0].1).unwrap();
            assert_eq!(
                packet,
                json!({"id":id, "port":47989, "name":"办公电脑", "record":record})
            );
            if mode == "storage" {
                assert_eq!(status(result.unwrap_err()), STORAGE);
            } else if mode == "cancel-at-save" {
                assert!(pending.check().is_err());
            } else {
                result.unwrap();
            }
        }
        let committed = matches!(mode, "restore" | "cancel-at-save");
        assert_eq!(
            c_api::session_committed_host_id(req).as_deref(),
            committed.then_some(id)
        );
        assert!(pending.peer.get().is_none() && pending.bridge.get().is_none());
        assert_eq!(fl_client_session_cancel(req, attempt, 1), STOP);
        assert_eq!(fl_client_event(req, 2), 1);
        assert_idle();
    }

    // Supply the bridge's already-bound local endpoints in place of the
    // coordinator. Neither the saved address nor the remote base is reachable.
    #[cfg(feature = "apple-wan")]
    {
        let saved_port = 47989;
        wan_input["port"] = json!(saved_port);
        for (remote, url) in [
            (1032, "rtspenc://127.0.0.1:1053"),
            (65514, ""),
            (47989, "rtsp://192.168.50.7:48010"),
            (47989, "rtsp://127.0.0.1:48011"),
        ] {
            let address = if remote == 1032 { "" } else { "192.168.50.7" };
            wan_input["address"] = json!(address);
            wan_input["just_paired"] = json!(address.is_empty());
            let target = Target::parse(&serde_json::to_vec(&wan_input).unwrap(), true).unwrap();
            let seat = seat_host(address);
            let req = unsafe { fl_client_begin(seat.as_ptr(), seat.len()) };
            let attempt = fl_client_session_prepare(req, 0, 1, 0);
            let pending = reserve(req, attempt, seat).unwrap();
            let run = || {
                super::launch(
                    &pending,
                    &target,
                    &client,
                    serde_json::from_value(record.clone()).unwrap(),
                    None,
                )
            };
            assert!(matches!(
                run(),
                Err(LaunchError::Session(Failure::Cancelled))
            ));
            assert!(pending
                .bridge
                .set(wan::Open {
                    fixed: false,
                    relay: remote == 1032,
                    backup: remote == 65514,
                    tunnel: Arc::new(crate::quic_tunnel::QuicTunnel::new().unwrap()),
                    local_base: base,
                    remote_base: remote,
                })
                .is_ok());
            let result = thread::scope(|scope| {
                scope.spawn(|| {
                    desktop(42);
                    reply(
                        "/resume",
                        &format!("<resume>1</resume><sessionUrl0>{url}</sessionUrl0>"),
                    );
                });
                run()
            });
            if remote == 47989 {
                assert!(matches!(
                    result,
                    Err(LaunchError::Session(Failure::Protocol(_)))
                ));
                assert!(pending.peer.get().is_none());
                assert_eq!(
                    c_api::session_preparation_failed(req, attempt, 90, 1, 0, false),
                    STOP
                );
                assert_eq!(Arc::strong_count(&pending), 1);
            } else {
                let payload: Value = serde_json::from_slice(&result.unwrap()).unwrap();
                assert_eq!(payload["wan"], true);
                assert_eq!(payload["relay"], remote == 1032);
                assert_eq!(payload["relay_available"], remote == 65514);
                assert_eq!(payload["address"], ADDRESS);
                assert_eq!(payload["local_base"], base);
                assert_eq!(payload["remote_base"], remote);
                assert_eq!(payload["port_offset"], i32::from(base) - i32::from(remote));
                assert_eq!(
                    payload["rtsp_url"],
                    if url.is_empty() {
                        "rtsp://127.0.0.1:65535"
                    } else {
                        url
                    }
                );
                let (path, wrong) = if remote == 1032 {
                    ("personal_turn", "ice_direct")
                } else {
                    ("ice_direct", "personal_turn")
                };
                assert_eq!(
                    c_api::session_open_link(req, attempt, 3, 100, wrong),
                    IGNORED
                );
                assert_eq!(
                    unsafe {
                        fl_client_session_open_link(req, attempt, 3, 100, path.as_ptr(), path.len())
                    },
                    ACCEPTED
                );
                assert_eq!(fl_client_event(req, 1), 1);
                assert_eq!(fl_client_session_event(req, attempt, 1, 150, 0), ACCEPTED);
                exercise_controls(
                    (req, attempt),
                    &identity,
                    &record,
                    (address, saved_port),
                    &tls,
                    &consent,
                );
                assert_eq!(fl_client_session_finished(req, attempt, 2_010, 0, 0), STOP);
                assert_eq!(Arc::strong_count(&pending), 1);
            }
            assert_eq!(fl_client_event(req, 2), 1);
            assert_idle();
        }
    }

    // A stale response must not give Swift usable launch material after the
    // lifecycle has already replaced its generation during a blocking read.
    let req = unsafe { fl_client_begin(ADDRESS.as_ptr(), ADDRESS.len()) };
    let first = fl_client_session_prepare(req, 0, 1, 0);
    let mut events = Notifications::new();
    let next = thread::scope(|scope| {
        let server = scope.spawn(|| {
            desktop(42);
            let mut conn = StreamOwned::new(
                ServerConnection::new(tls.clone()).unwrap(),
                accept(&listener, "/resume"),
            );
            let next = fl_client_session_prepare(req, first, 4, 100);
            assert!(next > first);
            respond(
                &mut conn,
                &client,
                "/resume",
                &format!("<resume>1</resume><sessionUrl0>{url}</sessionUrl0>"),
            );
            next
        });
        let result = invoke_attempt(req, first, &identity, &input, Some(&record), &mut events);
        assert_eq!(result.err(), Some(CANCELLED));
        server.join().unwrap()
    });
    fl_client_lan_cancel(req, next);
    assert_eq!(
        invoke_attempt(req, next, &identity, &input, Some(&record), &mut events).err(),
        Some(CANCELLED)
    );
    assert!(events.is_empty());
    assert_idle();
    assert_eq!(fl_client_session_cancel(req, next, 110), STOP);
    assert_eq!(fl_client_event(req, 2), 1);
}
