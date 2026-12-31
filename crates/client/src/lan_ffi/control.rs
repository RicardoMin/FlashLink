// SPDX-License-Identifier: GPL-3.0-only
//! Paired, single-request control over the active LAN endpoint or QUIC bridge.
pub(super) mod audio;
mod cover;
mod shortcut;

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
    #[serde(default, deserialize_with = "required")]
    capture: Option<shortcut::Capture>,
    #[serde(default, deserialize_with = "required")]
    sample: Option<audio::Sample>,
    #[serde(default, deserialize_with = "required")]
    known: Option<cover::Known>,
    #[serde(default, deserialize_with = "display_id")]
    display_id: Option<String>,
    #[serde(default, deserialize_with = "dimension")]
    width: Option<u16>,
    #[serde(default, deserialize_with = "dimension")]
    height: Option<u16>,
}

pub(super) fn required<'de, D: serde::Deserializer<'de>, T: Deserialize<'de>>(
    d: D,
) -> Result<Option<T>, D::Error> {
    T::deserialize(d).map(Some)
}

// Only an omitted field may be None. Reject explicit null and invalid tokens.
fn display_id<'de, D: serde::Deserializer<'de>>(d: D) -> Result<Option<String>, D::Error> {
    let id = String::deserialize(d)?;
    if !valid_id(&id) {
        return Err(serde::de::Error::custom("invalid display ID"));
    }
    Ok(Some(id))
}

fn dimension<'de, D: serde::Deserializer<'de>>(d: D) -> Result<Option<u16>, D::Error> {
    u16::deserialize(d).map(Some)
}

// Same bounds as the Windows guard's VirtualSize and the live video channel.
// They apply to mode changes and driver hints, not the primary desktop.
fn valid_mode(width: u16, height: u16) -> bool {
    let valid = |n: u16| (64..=4096).contains(&n) && n.is_multiple_of(2);
    valid(width) && valid(height) && u32::from(width) * u32::from(height) <= 4096 * 2160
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
    Audio,
    Shortcut,
    Cover,
    Privacy,
    Leave,
    Displays,
    Desktop,
    Virtual(u16, u16),
}

// A peer may be replaced on reconnect. Negotiate once per playing attempt,
// sharing the result between the plain heartbeat and live audio reports.
#[derive(Clone, Copy, PartialEq)]
pub(super) enum HeartbeatVersion {
    Desktop,
    Legacy,
}

impl Input {
    fn command(&self) -> Result<(Reply, String), i32> {
        let action = self.action.as_str();
        if self.known.is_some() || self.capture.is_some() || self.sample.is_some() {
            if self.display_id.is_some() || self.width.is_some() || self.height.is_some() {
                return Err(INVALID);
            }
            return match (action, &self.known, &self.capture, self.sample) {
                ("cover", Some(known), None, None) => Ok((Reply::Cover, known.command()?)),
                ("shortcut", None, Some(capture), None) => {
                    Ok((Reply::Shortcut, capture.command()?))
                }
                ("live" | "end" | "handoff", None, None, Some(sample)) if sample.valid() => {
                    Ok((Reply::Audio, String::new()))
                } // sequenced under the playing seat below
                _ => Err(INVALID),
            };
        }
        if self.width.is_some() || self.height.is_some() {
            let (width, height) = self.width.zip(self.height).ok_or(INVALID)?;
            if action != "virtual" || self.display_id.is_some() || !valid_mode(width, height) {
                return Err(INVALID);
            }
            return Ok((
                Reply::Virtual(width, height),
                format!("FLASHLINK_DESKTOP/1 virtual {width} {height}\n"),
            ));
        }
        Ok(match (action, self.display_id.as_deref()) {
            ("heartbeat", None) => (Reply::Heartbeat, "FLASHLINK_STREAM/1\n".into()),
            ("query" | "on" | "off", None) => {
                (Reply::Privacy, format!("FLASHLINK_PRIVACY/1 {action}\n"))
            }
            ("leave_restore" | "leave_lock", None) => {
                (Reply::Leave, format!("FLASHLINK_PRIVACY/1 {action}\n"))
            }
            ("list", None) => (Reply::Displays, "FLASHLINK_DISPLAYS/1 list\n".into()),
            ("desktop", None) => (Reply::Desktop, "FLASHLINK_DESKTOP/1 query\n".into()),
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

fn desktop(line: &str, expected: Option<(u16, u16)>) -> Result<Value, i32> {
    fn pixels(text: &str) -> Result<u16, i32> {
        if text.starts_with('0') || !text.bytes().all(|c| c.is_ascii_digit()) {
            return Err(PROTOCOL);
        }
        text.parse().map_err(|_| PROTOCOL)
    }

    let mut fields = line
        .strip_prefix("DESKTOP/1 OK ")
        .ok_or(PROTOCOL)?
        .split(' ');
    let width = pixels(fields.next().ok_or(PROTOCOL)?)?;
    let height = pixels(fields.next().ok_or(PROTOCOL)?)?;
    let is_virtual = match fields.next() {
        Some("PRIMARY") => false,
        Some("VIRTUAL") => true,
        _ => return Err(PROTOCOL),
    };
    if let Some(size) = expected {
        if !is_virtual || size != (width, height) {
            return Err(PROTOCOL);
        }
    }

    // The optional, unique mode hints fit in the same 512-byte reply.
    // Older hosts and successful resize replies can omit them entirely.
    let mut modes = Vec::new();
    let mut seen = std::collections::HashSet::new();
    for field in fields {
        let (w, h) = field.split_once('x').ok_or(PROTOCOL)?;
        let (w, h) = (pixels(w)?, pixels(h)?);
        if !is_virtual || !valid_mode(w, h) || !seen.insert((w, h)) {
            return Err(PROTOCOL);
        }
        modes.push(json!({"width":w, "height":h}));
    }
    Ok(json!({"status":"ok", "desktop":{
        "size":{"width":width, "height":height}, "isVirtual":is_virtual, "modes":modes
    }}))
}

// Only a bare NO means an old host declined v3 before applying the report.
// A prefixed NO still reports the desktop and must never replay the command.
fn read_heartbeat(kind: Reply, stream: impl Read) -> Result<Option<Value>, i32> {
    let mut reader = BufReader::new(stream);
    let header = line(&mut reader)?;
    if !reader.buffer().is_empty() {
        return Err(PROTOCOL);
    }
    if header == "NO" {
        return Ok(None);
    }
    let (desktop, reply) = header.split_once(' ').ok_or(PROTOCOL)?;
    let restricted = match desktop {
        "READY" => false,
        "RESTRICTED" => true,
        _ => return Err(PROTOCOL),
    };
    let status = match reply {
        "OK" => "ok",
        "NO" => "denied",
        "AUDIO_ROUTE_IN_USE" if matches!(kind, Reply::Audio) => "in_use",
        _ => return Err(PROTOCOL),
    };
    Ok(Some(
        json!({"status":status, "desktop_restricted":restricted}),
    ))
}

fn read_reply(kind: Reply, stream: impl Read) -> Result<Value, i32> {
    let mut reader = BufReader::new(stream);
    let header = line(&mut reader)?;
    let response = match (kind, header.as_str()) {
        (_, "NO") => json!({"status":"legacy"}),
        (Reply::Heartbeat | Reply::Audio, "OK") => json!({"status":"ok"}),
        (Reply::Audio, "AUDIO_ROUTE_IN_USE") => json!({"status":"in_use"}),
        (Reply::Shortcut, line) => shortcut::reply(line)?,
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
        (Reply::Desktop | Reply::Virtual(..), "DESKTOP/1 UNAVAILABLE") => {
            json!({"status":"unavailable"})
        }
        (Reply::Desktop, line) => desktop(line, None)?,
        (Reply::Virtual(w, h), line) => desktop(line, Some((w, h)))?,
        _ => return Err(PROTOCOL),
    };
    if !reader.buffer().is_empty() {
        return Err(PROTOCOL);
    }
    Ok(response)
}

fn playing(
    request: i64,
    attempt: i64,
    address: &str,
    peer: &Peer,
    ip: Option<Ipv4Addr>,
) -> Result<(SocketAddr, Arc<PendingLaunch>), i32> {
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
    if seat.host != seat_host(address) || pending.peer.get() != Some(peer) {
        return Err(IDENTITY);
    }
    if let Some(native) = pending.native.get() {
        return Ok((
            SocketAddr::new(native.ip(), native.port() - 8),
            pending.clone(),
        ));
    }
    #[cfg(feature = "apple-wan")]
    if let Some(bridge) = pending.bridge.get() {
        pending.channel_result().map_err(status)?;
        return Ok((
            (Ipv4Addr::LOCALHOST, bridge.local_base - 8).into(),
            pending.clone(),
        ));
    }
    Ok(((ip.ok_or(INVALID)?, peer.port - 8).into(), pending.clone()))
}

fn pinned(config: Arc<rustls::ClientConfig>) -> Result<ClientConnection, i32> {
    let name = ServerName::try_from("localhost").map_err(|_| PROTOCOL)?;
    ClientConnection::new(config, name).map_err(|_| PROTOCOL)
}

fn exchange<'a>(
    address: SocketAddr,
    tls: ClientConnection,
    kind: Reply,
    command: &str,
    cancelled: &'a dyn Fn() -> bool,
) -> Result<StreamOwned<ClientConnection, gamestream::TimedSocket<'a>>, i32> {
    // Allow for the Windows operation plus the pinned handshake.
    let budget = match kind {
        Reply::Heartbeat | Reply::Shortcut => Duration::from_secs(2),
        Reply::Audio => Duration::from_secs(3),
        Reply::Cover => Duration::from_secs(8),
        Reply::Privacy | Reply::Leave | Reply::Desktop => Duration::from_secs(3),
        Reply::Displays | Reply::Virtual(..) => Duration::from_secs(6),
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
    Ok(conn)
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
    let (kind, mut command) = input.command()?;
    let home = matches!(kind, Reply::Cover) && request == 0 && attempt == 0;
    if home && ip.is_none() {
        return Err(INVALID);
    }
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
    let check = || playing(request, attempt, &input.address, &peer, ip);
    let mut report_desktop = false;
    let destination = if home {
        (ip.ok_or(INVALID)?, peer.port - 8).into()
    } else {
        let (address, pending) = check()?;
        report_desktop = matches!(input.action.as_str(), "heartbeat" | "live")
            && pending.heartbeat.get() != Some(&HeartbeatVersion::Legacy);
        if let Some(sample) = input.sample {
            command = pending
                .audio
                .get()
                .ok_or(INVALID)?
                .report(&input.action, sample)?;
        }
        address
    };
    let tls = client
        .tls_config_pinned(saved.certificate, true)
        .map_err(|_| IDENTITY)?;
    let retired = || cancelled() || (!home && check().is_err());
    let send = |wire: &str| {
        if retired() {
            return Err(CANCELLED);
        }
        exchange(destination, pinned(tls.clone())?, kind, wire, &retired)
    };
    let response = (|| {
        if let Some(known) = input.known {
            return known.read(send(&command)?);
        }
        let value = if report_desktop {
            // Preserve the audio lease ID, sequence and payload on fallback.
            // Prepare, renewal, cancel, handoff and end always use v2.
            let suffix = command
                .strip_prefix("FLASHLINK_STREAM/1")
                .or_else(|| command.strip_prefix("FLASHLINK_STREAM/2"))
                .ok_or(INVALID)?;
            let answer = read_heartbeat(kind, send(&format!("FLASHLINK_STREAM/3{suffix}"))?)?;
            if retired() {
                return Err(CANCELLED);
            }
            let version = if answer.is_some() {
                HeartbeatVersion::Desktop
            } else {
                HeartbeatVersion::Legacy
            };
            if *check()?.1.heartbeat.get_or_init(|| version) != version {
                return Err(PROTOCOL);
            }
            match answer {
                Some(value) => value,
                None => read_reply(kind, send(&command)?)?,
            }
        } else {
            read_reply(kind, send(&command)?)?
        };
        if input.sample.is_some() && value["status"] == "ok" {
            check()?.1.audio.get().ok_or(CANCELLED)?.confirmed();
        }
        serde_json::to_vec(&value).map_err(|_| PROTOCOL)
    })();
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
            json!({"action":"virtual"}),
            json!({"action":"virtual","width":1920}),
            json!({"action":"virtual","height":1080}),
            json!({"action":"virtual","width":1920,"height":null}),
            json!({"action":"virtual","width":1920,"height":"1080"}),
            json!({"action":"virtual","width":1920.5,"height":1080}),
            json!({"action":"virtual","width":1920,"height":1079}),
            json!({"action":"virtual","width":4096,"height":2162}),
            json!({"action":"virtual","width":8192,"height":64}),
            json!({"action":"virtual","width":62,"height":64}),
            json!({"action":"virtual","width":1920,"height":1080,"display_id":"A"}),
            json!({"action":"desktop","width":1920,"height":1080}),
            json!({"action":"desktop","display_id":"A"}),
            json!({"action":"desktop","height":null}),
            json!({"action":"on","width":null}),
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
    fn desktop_size_is_independent_of_driver_modes_and_resize_needs_exact_confirmation() {
        let primary = b"DESKTOP/1 OK 65535 1 PRIMARY\n";
        assert_eq!(
            read_reply(Reply::Desktop, &primary[..]),
            Ok(json!({"status":"ok","desktop":{
                "size":{"width":65535,"height":1},"isVirtual":false,"modes":[]
            }}))
        );
        let modes = b"DESKTOP/1 OK 2560 1600 VIRTUAL 64x64 4096x2160 2160x4096\n";
        assert_eq!(
            read_reply(Reply::Desktop, &modes[..]),
            Ok(json!({"status":"ok","desktop":{
                "size":{"width":2560,"height":1600},"isVirtual":true,
                "modes":[{"width":64,"height":64},{"width":4096,"height":2160},{"width":2160,"height":4096}]
            }}))
        );
        for invalid in [
            "65536 1 PRIMARY",
            "1 0 PRIMARY",
            "1 +2 PRIMARY",
            "1 02 PRIMARY",
            "1 2 PRIMARY 64x64",
            "1 2 OTHER",
            "1 2 VIRTUAL ",
            "1  2 VIRTUAL",
            "1 2 VIRTUAL 4096x2162",
            "1 2 VIRTUAL 64x64 64x64",
            "1 2 VIRTUAL 63x64",
            "1 2 VIRTUAL 64x+64",
            "1 2 VIRTUAL 164x064",
            "1 2 VIRTUAL 66x67",
            "1 2 VIRTUAL 66X66",
            "1 2 VIRTUAL 66x66x66",
        ] {
            let line = format!("DESKTOP/1 OK {invalid}\n");
            assert_eq!(
                read_reply(Reply::Desktop, line.as_bytes()),
                Err(PROTOCOL),
                "{invalid}"
            );
        }
        let oversize = format!(
            "DESKTOP/1 OK 1280 720 VIRTUAL{}\n",
            (64..250)
                .step_by(2)
                .map(|n| format!(" 64x{n}"))
                .collect::<String>()
        );
        assert_eq!(
            read_reply(Reply::Desktop, oversize.as_bytes()),
            Err(PROTOCOL)
        );
        for mismatch in [
            "DESKTOP/1 OK 1600 1200 PRIMARY\n",
            "DESKTOP/1 OK 1200 1600 VIRTUAL\n",
            "PRIVACY/1 ON\n",
        ] {
            assert_eq!(
                read_reply(Reply::Virtual(1600, 1200), mismatch.as_bytes()),
                Err(PROTOCOL)
            );
        }
    }

    #[test]
    fn desktop_heartbeat_requires_an_exact_state_and_result() {
        let read = |line: &str| read_heartbeat(Reply::Audio, line.as_bytes());
        assert_eq!(read("NO\n"), Ok(None));
        for (line, status, restricted) in [
            ("RESTRICTED OK\n", "ok", true),
            ("READY OK\n", "ok", false),
            ("RESTRICTED NO\n", "denied", true),
            ("READY AUDIO_ROUTE_IN_USE\n", "in_use", false),
        ] {
            let expected = Ok(Some(
                json!({"status":status,"desktop_restricted":restricted}),
            ));
            assert_eq!(read(line), expected);
            if status != "in_use" {
                assert_eq!(read_heartbeat(Reply::Heartbeat, line.as_bytes()), expected);
            }
            assert_eq!(read_reply(Reply::Audio, line.as_bytes()), Err(PROTOCOL));
        }
        for line in [
            "OK\n",
            "MAYBE OK\n",
            "RESTRICTED\n",
            "READY  OK\n",
            "READY OK\r\n",
            "RESTRICTED INVALID\n",
            "NO\nREADY OK\n",
            "NO",
            "READY OK\nNO\n",
        ] {
            assert_eq!(read(line), Err(PROTOCOL), "{line:?}");
        }
        assert_eq!(
            read_heartbeat(Reply::Heartbeat, &b"READY AUDIO_ROUTE_IN_USE\n"[..]),
            Err(PROTOCOL)
        );
    }

    #[test]
    fn bounded_utf8_and_action_specific_replies() {
        use Reply::*;
        for kind in [
            Heartbeat,
            Privacy,
            Leave,
            Displays,
            Desktop,
            Virtual(640, 360),
        ] {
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
