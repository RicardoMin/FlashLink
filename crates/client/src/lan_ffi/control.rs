// SPDX-License-Identifier: GPL-3.0-only
//! Single-request, paired LAN control. The persistent live ALPN belongs to WAN.
use super::*;
use rustls::{pki_types::ServerName, ClientConnection, StreamOwned};
use serde_json::{json, Value};
use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::time::Instant;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Input {
    id: String,
    address: String,
    port: u16,
    action: String,
    #[serde(default, deserialize_with = "display_id")]
    display_id: Option<String>,
}

// Only an omitted field may be None. Reject explicit null and invalid tokens.
fn display_id<'de, D: serde::Deserializer<'de>>(d: D) -> Result<Option<String>, D::Error> {
    let id = String::deserialize(d)?;
    if !valid_id(&id) {
        return Err(serde::de::Error::custom("invalid display ID"));
    }
    Ok(Some(id))
}

fn valid_id(id: &str) -> bool {
    (1..=128).contains(&id.len())
        && id != "-"
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'))
}

#[derive(Clone, Copy)]
enum Reply {
    Heartbeat,
    Privacy,
    Leave,
    Displays,
}

impl Input {
    fn command(&self) -> Result<(Reply, String), i32> {
        let action = self.action.as_str();
        Ok(match (action, self.display_id.as_deref()) {
            ("heartbeat", None) => (Reply::Heartbeat, "FLASHLINK_STREAM/1\n".into()),
            ("query" | "on" | "off", None) => {
                (Reply::Privacy, format!("FLASHLINK_PRIVACY/1 {action}\n"))
            }
            ("leave_restore" | "leave_lock", None) => {
                (Reply::Leave, format!("FLASHLINK_PRIVACY/1 {action}\n"))
            }
            ("list", None) => (Reply::Displays, "FLASHLINK_DISPLAYS/1 list\n".into()),
            ("select", Some(id)) => (
                Reply::Displays,
                format!("FLASHLINK_DISPLAYS/1 select {id}\n"),
            ),
            _ => return Err(INVALID),
        })
    }
}

fn io_error(e: io::Error) -> i32 {
    status(gamestream::http_io_error(e).into())
}

fn line(reader: &mut impl BufRead) -> Result<String, i32> {
    let mut bytes = Vec::new();
    reader
        .take(512)
        .read_until(b'\n', &mut bytes)
        .map_err(io_error)?;
    if bytes.pop() != Some(b'\n') {
        return Err(PROTOCOL);
    }
    String::from_utf8(bytes).map_err(|_| PROTOCOL)
}

fn valid_text(text: &str) -> bool {
    !text.is_empty()
        && text.trim() == text
        && !text.chars().any(|c| {
            c.is_control()
                || crate::discovery::is_format_char(c)
                || matches!(c, '\u{2028}' | '\u{2029}' | '\u{fffd}')
        })
}

fn displays(header: &str, reader: &mut impl BufRead) -> Result<Value, i32> {
    let (current, count) = header
        .strip_prefix("DISPLAYS/1 OK ")
        .and_then(|fields| fields.split_once(' '))
        .ok_or(PROTOCOL)?;
    if count.len() > 2 || !count.bytes().all(|b| b.is_ascii_digit()) || count.starts_with('0') {
        return Err(PROTOCOL);
    }
    let count = count.parse::<usize>().map_err(|_| PROTOCOL)?;
    if !(1..=32).contains(&count) || (current != "-" && !valid_id(current)) {
        return Err(PROTOCOL);
    }
    let mut ids = std::collections::HashSet::new();
    let mut items = Vec::with_capacity(count);
    for _ in 0..count {
        let entry = line(reader)?;
        let (id, name) = entry.split_once(' ').ok_or(PROTOCOL)?;
        if !valid_id(id)
            || !ids.insert(id.to_owned())
            || !valid_text(name)
            || name.chars().count() > 64
        {
            return Err(PROTOCOL);
        }
        items.push(json!({"id":id, "name":name}));
    }
    let mut reply = json!({"status":"ok", "displays":items});
    if current != "-" {
        if !ids.contains(current) {
            return Err(PROTOCOL);
        }
        reply["current"] = json!(current);
    }
    Ok(reply)
}

fn read_reply(kind: Reply, stream: impl Read) -> Result<Value, i32> {
    let mut reader = BufReader::new(stream);
    let header = line(&mut reader)?;
    let response = match (kind, header.as_str()) {
        (_, "NO") => json!({"status":"legacy"}),
        (Reply::Heartbeat, "OK") => json!({"status":"ok"}),
        (Reply::Privacy, "PRIVACY/1 ON") => json!({"status":"on"}),
        (Reply::Privacy, "PRIVACY/1 OFF") => json!({"status":"off"}),
        (Reply::Privacy, "PRIVACY/1 PREPARING") => json!({"status":"preparing"}),
        (Reply::Leave, "PRIVACY/1 LEAVING") => json!({"status":"leaving"}),
        (Reply::Privacy | Reply::Leave, line) => {
            let reason = line
                .strip_prefix("PRIVACY/1 UNAVAILABLE ")
                .filter(|s| valid_text(s))
                .ok_or(PROTOCOL)?;
            json!({"status":"unavailable","reason":reason})
        }
        (Reply::Displays, "DISPLAYS/1 PRIVATE") => json!({"status":"private"}),
        (Reply::Displays, "DISPLAYS/1 UNAVAILABLE") => json!({"status":"unavailable"}),
        (Reply::Displays, line) => displays(line, &mut reader)?,
        _ => return Err(PROTOCOL),
    };
    if !reader.buffer().is_empty() {
        return Err(PROTOCOL);
    }
    Ok(response)
}

fn playing(request: i64, attempt: i64, address: &str, peer: &Peer) -> Result<(), i32> {
    let client = CLIENT.lock().map_err(|_| BUSY)?;
    let seat = client
        .active
        .as_ref()
        .filter(|s| s.id == request)
        .ok_or(CANCELLED)?;
    if u64::try_from(attempt) != Ok(seat.session.id().generation())
        || seat.session.phase() != SessionPhase::Player(session::Phase::Playing)
    {
        return Err(CANCELLED);
    }
    let pending = seat
        .lan
        .as_ref()
        .filter(|p| p.attempt == attempt)
        .ok_or(CANCELLED)?;
    pending.worker.check().map_err(status)?;
    if seat.host != address || pending.peer.get() != Some(peer) {
        return Err(IDENTITY);
    }
    Ok(())
}

fn exchange(
    address: SocketAddr,
    tls: ClientConnection,
    kind: Reply,
    command: &str,
    cancelled: &dyn Fn() -> bool,
) -> Result<Value, i32> {
    // Windows may spend 4.5 s switching displays or 1.5 s changing privacy.
    let budget = match kind {
        Reply::Heartbeat => Duration::from_secs(2),
        Reply::Privacy | Reply::Leave => Duration::from_secs(3),
        Reply::Displays => Duration::from_secs(6),
    };
    let deadline = Instant::now() + budget;
    let stream = TcpStream::connect_timeout(&address, Duration::from_secs(1)).map_err(io_error)?;
    stream
        .set_read_timeout(Some(Duration::from_millis(200)))
        .map_err(io_error)?;
    stream
        .set_write_timeout(Some(Duration::from_millis(500)))
        .map_err(io_error)?;
    let mut conn = StreamOwned::new(
        tls,
        gamestream::TimedSocket {
            stream,
            cancel: cancelled,
            deadline,
        },
    );
    // Check ownership again after the pinned handshake, before queuing the
    // first application bytes. TimedSocket checks again on each actual write.
    conn.conn.complete_io(&mut conn.sock).map_err(io_error)?;
    if cancelled() {
        return Err(CANCELLED);
    }
    conn.write_all(command.as_bytes())
        .and_then(|_| conn.flush())
        .map_err(io_error)?;
    read_reply(kind, conn)
}

fn control(
    request: i64,
    attempt: i64,
    input: &[u8],
    identity: &[u8],
    record: &[u8],
    cancelled: &dyn Fn() -> bool,
) -> Result<Vec<u8>, i32> {
    if input.iter().find(|b| !b.is_ascii_whitespace()) != Some(&b'{') {
        return Err(INVALID);
    }
    let input: Input = serde_json::from_slice(input).map_err(|_| INVALID)?;
    let ip = endpoint(&input.id, &input.address, input.port)?;
    let (kind, command) = input.command()?;
    if cancelled() {
        return Err(CANCELLED);
    }
    let saved: Record = serde_json::from_slice(record).map_err(|_| IDENTITY)?;
    let client = ClientIdentity::from_saved(identity).map_err(|_| IDENTITY)?;
    saved.validate(&input.id, &client).map_err(status)?;
    let peer = Peer {
        id: input.id,
        port: input.port,
        uuid: saved.uuid,
        client_id: saved.client_id,
    };
    let check = || playing(request, attempt, &input.address, &peer);
    check()?;
    let config = client
        .tls_config_pinned(saved.certificate, true)
        .map_err(|_| IDENTITY)?;
    let name = ServerName::try_from("localhost").map_err(|_| PROTOCOL)?;
    let tls = ClientConnection::new(config, name).map_err(|_| PROTOCOL)?;
    let retired = || cancelled() || check().is_err();
    if retired() {
        return Err(CANCELLED);
    }
    let response = exchange((ip, input.port - 8).into(), tls, kind, &command, &retired)
        .and_then(|value| serde_json::to_vec(&value).map_err(|_| PROTOCOL));
    if retired() {
        return Err(CANCELLED);
    }
    response
}

type Cancelled = unsafe extern "C" fn(*mut c_void) -> i32;

/// # Safety
/// Input buffers must remain readable throughout this call. The output buffer
/// must be exclusively writable. The synchronous callback and context must
/// remain valid until return, and the callback must never unwind.
#[no_mangle]
pub unsafe extern "C" fn fl_client_lan_control(
    request: i64,
    attempt: i64,
    input: *const u8,
    input_len: usize,
    identity: *const u8,
    identity_len: usize,
    record: *const u8,
    record_len: usize,
    context: *mut c_void,
    cancelled: Option<Cancelled>,
    out: *mut u8,
    capacity: usize,
) -> i32 {
    let Some(cancelled) = cancelled else {
        return INVALID;
    };
    if input.is_null()
        || !(1..=1024).contains(&input_len)
        || identity.is_null()
        || !(1..=16384).contains(&identity_len)
        || record.is_null()
        || !(1..=16384).contains(&record_len)
        || out.is_null()
        || capacity < 32768
    {
        return INVALID;
    }
    let input = unsafe { std::slice::from_raw_parts(input, input_len) };
    let identity = unsafe { std::slice::from_raw_parts(identity, identity_len) };
    let record = unsafe { std::slice::from_raw_parts(record, record_len) };
    match control(request, attempt, input, identity, record, &|| unsafe {
        cancelled(context) != 0
    }) {
        Ok(bytes) => unsafe { write(&bytes, out, capacity) },
        Err(error) => error,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reject_invalid_requests_before_using_credentials() {
        let invoke = |input: &Value| {
            let bytes = serde_json::to_vec(input).unwrap();
            control(1, 1, &bytes, &[], &[], &|| false)
        };
        let target =
            json!({"id":"a".repeat(64), "address":"192.168.1.1", "port":47989, "action":"list"});
        for fields in [
            json!({"action":"List"}),
            json!({"action":{"list":null}}),
            json!({"action":"on\nFLASHLINK_PRIVACY/1 off"}),
            json!({"action":"select"}),
            json!({"action":"select","display_id":"-"}),
            json!({"action":"select","display_id":"a".repeat(129)}),
            json!({"action":"select","display_id":"a\nb"}),
            json!({"action":"select","display_id":"a b"}),
            json!({"display_id":"x"}),
            json!({"display_id":null}),
            json!({"extra":true}),
            json!({"address":"1.1.1.1"}),
            json!({"port":1031}),
            json!({"port":65515}),
            json!({"id":"wrong"}),
        ] {
            let mut bad = target.clone();
            for (key, value) in fields.as_object().unwrap() {
                bad[key] = value.clone();
            }
            assert_eq!(invoke(&bad), Err(INVALID), "{bad}");
        }
        let array = json!(["a".repeat(64), "192.168.1.1", 47989, "list"]);
        assert_eq!(invoke(&array), Err(INVALID));
    }

    #[test]
    fn bounded_utf8_and_action_specific_replies() {
        use Reply::*;
        for kind in [Heartbeat, Privacy, Leave, Displays] {
            assert_eq!(
                read_reply(kind, &b"NO\n"[..]),
                Ok(json!({"status":"legacy"}))
            );
        }
        for (kind, line) in [
            (Heartbeat, "OK"),
            (Heartbeat, "OK\nOK\n"),
            (Heartbeat, "PRIVACY/1 ON\n"),
            (Privacy, "PRIVACY/1 LEAVING\n"),
            (Privacy, "PRIVACY/1 UNAVAILABLE \n"),
            (Privacy, "PRIVACY/1 UNAVAILABLE \u{202e}abc\n"),
            (Privacy, "PRIVACY/1 ON\r\n"),
            (Leave, "PRIVACY/1 OFF\n"),
            (Displays, "OK\n"),
            (Displays, "DISPLAYS/1 OK - 0\n"),
            (Displays, "DISPLAYS/1 OK - 33\n"),
            (Displays, "DISPLAYS/1 OK x 1\ny A\n"),
            (Displays, "DISPLAYS/1 OK - 2\nx A\nx B\n"),
            (Displays, "DISPLAYS/1 OK - 2\nx A\n"),
            (Displays, "DISPLAYS/1 OK - 1\n- A\n"),
            (Displays, "DISPLAYS/1 OK - 1\nx \n"),
            (Displays, "DISPLAYS/1 OK - 1\nx A\u{2028}B\n"),
            (Displays, "DISPLAYS/1 OK - 1\nx A\ty\n"),
            (Displays, "DISPLAYS/1 OK - 1\nx A\nx B\n"),
        ] {
            assert_eq!(read_reply(kind, line.as_bytes()), Err(PROTOCOL), "{line:?}");
        }
        assert_eq!(
            read_reply(Privacy, &b"PRIVACY/1 UNAVAILABLE \xff\n"[..]),
            Err(PROTOCOL)
        );
        let reason = |n| format!("PRIVACY/1 UNAVAILABLE {}\n", "a".repeat(n));
        assert!(read_reply(Privacy, reason(489).as_bytes()).is_ok());
        assert_eq!(read_reply(Privacy, reason(490).as_bytes()), Err(PROTOCOL));
        let list = |n| format!("DISPLAYS/1 OK - 1\nx {}\n", "屏".repeat(n));
        assert!(read_reply(Displays, list(64).as_bytes()).is_ok());
        assert_eq!(read_reply(Displays, list(65).as_bytes()), Err(PROTOCOL));
    }
}
