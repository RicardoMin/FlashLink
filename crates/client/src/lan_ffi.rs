//! Blocking, single-use GameStream preparation for native clients. The platform owns
//! protected storage, UI, and the player. Never return raw protocol errors to it.
use crate::gamestream::{self, GameStreamClient, GameStreamError};
use crate::identity::ClientIdentity;
use crate::lifecycle::SessionPhase;
use crate::pairing::{self, Consent};
use crate::session::{self, Desktop, Failure, Request, Status};
use crate::{c_api, CLIENT};
use serde::{Deserialize, Serialize};
use std::{
    ffi::c_void,
    net::Ipv4Addr,
    sync::{Arc, OnceLock},
    time::Duration,
};

mod control;
#[cfg(feature = "apple-wan")]
mod wan;

const INVALID: i32 = -1;
const IDENTITY: i32 = -2;
const REVOKED: i32 = -3;
const NETWORK: i32 = -4;
const AUTHORIZATION: i32 = -5;
const STORAGE: i32 = -6;
const NO_DESKTOP: i32 = -7;
const BUSY: i32 = -8;
const CANCELLED: i32 = -9;
const PROTOCOL: i32 = -10;
const WAN_SETUP: i32 = -11;
const WAN_DIRECT: i32 = -12;
const WAN_OFFLINE: i32 = -13;
const TIMEOUT: Duration = Duration::from_secs(6);

fn status(err: Failure) -> i32 {
    use crate::transport::ChannelErrorKind as Channel;
    match err {
        Failure::Channel(error) => match error.kind {
            Channel::HostOffline => WAN_OFFLINE,
            Channel::AuthRevoked => REVOKED,
            Channel::Network | Channel::DirectConnectFailed => WAN_DIRECT,
            Channel::ConnectionSetupFailed if error.transient() => WAN_DIRECT,
            Channel::ConnectionSetupFailed | Channel::SignalingUnavailable => WAN_SETUP,
            Channel::RelayFailed | Channel::PairCodeInvalid => PROTOCOL,
        },
        Failure::RecoveryExpired => WAN_DIRECT,
        Failure::Identity | Failure::MissingPairing => IDENTITY,
        Failure::Revoked => REVOKED,
        Failure::Transport(_) => NETWORK,
        Failure::PairingTimeout => AUTHORIZATION,
        Failure::Setup(_) => STORAGE,
        Failure::DesktopMissing => NO_DESKTOP,
        Failure::Busy => BUSY,
        Failure::Cancelled => CANCELLED,
        _ => PROTOCOL,
    }
}

// Settings are selected by the native client. Neither a discovery packet nor
// arbitrary resolution/bitrate values can override these LAN profiles.
struct StreamSettings {
    video: (u32, u32, u32, u32),
    play_local_audio: bool,
}

impl StreamSettings {
    const BALANCED: (u32, u32, u32, u32) = (1920, 1080, 60, 15_000);
}

impl Default for StreamSettings {
    fn default() -> Self {
        Self {
            video: Self::BALANCED,
            play_local_audio: true,
        }
    }
}

impl<'de> Deserialize<'de> for StreamSettings {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        // deserialize_map rejects positional arrays. Require both fields when
        // settings are supplied; only an omitted object uses legacy defaults.
        struct SettingsVisitor;
        impl<'de> serde::de::Visitor<'de> for SettingsVisitor {
            type Value = StreamSettings;

            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("a LAN stream settings object")
            }

            fn visit_map<M: serde::de::MapAccess<'de>>(
                self,
                map: M,
            ) -> Result<Self::Value, M::Error> {
                #[derive(Deserialize)]
                #[serde(deny_unknown_fields)]
                struct Fields {
                    quality: String,
                    play_local_audio: bool,
                }

                let fields =
                    Fields::deserialize(serde::de::value::MapAccessDeserializer::new(map))?;
                let video = match fields.quality.as_str() {
                    "economy" => (1280, 720, 30, 5_000),
                    "balanced" => StreamSettings::BALANCED,
                    "clarity" => (1920, 1080, 60, 30_000),
                    _ => return Err(serde::de::Error::custom("invalid LAN quality")),
                };
                Ok(StreamSettings {
                    video,
                    play_local_audio: fields.play_local_audio,
                })
            }
        }
        deserializer.deserialize_map(SettingsVisitor)
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Target {
    id: String,
    address: String,
    port: u16,
    device_name: String,
    pairing: bool,
    #[serde(default)]
    wan: bool,
    #[serde(default)]
    settings: StreamSettings,
}

fn endpoint(id: &str, address: &str, port: u16) -> Result<Ipv4Addr, i32> {
    let ip: Ipv4Addr = address.parse().map_err(|_| INVALID)?;
    if !(ip.is_private() || cfg!(test) && ip == Ipv4Addr::LOCALHOST)
        || !(1032..=65514).contains(&port)
        || pairing::confirmation_code(id, "0000").is_none()
    {
        return Err(INVALID);
    }
    Ok(ip)
}

impl Target {
    fn parse(bytes: &[u8], has_record: bool) -> Result<Self, i32> {
        if bytes.iter().find(|b| !b.is_ascii_whitespace()) != Some(&b'{') {
            return Err(INVALID);
        }
        let t: Target = serde_json::from_slice(bytes).map_err(|_| INVALID)?;
        endpoint(&t.id, &t.address, t.port)?;
        if t.device_name.trim().is_empty()
            || t.device_name.len() > 128
            || t.pairing == has_record
            || (t.wan && !has_record)
        {
            return Err(INVALID);
        }
        if t.wan && !cfg!(feature = "apple-wan") {
            return Err(WAN_SETUP);
        }
        Ok(t)
    }
}

#[derive(Deserialize, Serialize)]
struct Record {
    uuid: String,
    certificate: Vec<u8>,
    client_id: String,
}

impl Record {
    fn validate(&self, id: &str, client: &ClientIdentity) -> Result<(), Failure> {
        if self.uuid.trim().is_empty() || self.client_id != client.fingerprint() {
            return Err(Failure::Identity);
        }
        pairing::verify_certificate(id, &self.certificate)
    }
}

// Bind later control calls to the successful launch, retaining no private key.
#[derive(PartialEq)]
struct Peer {
    id: String,
    port: u16,
    uuid: String,
    client_id: String,
}

pub(super) struct PendingLaunch {
    request: i64,
    attempt: i64,
    worker: Request,
    peer: OnceLock<Peer>,
    #[cfg(feature = "apple-wan")]
    bridge: OnceLock<wan::Open>,
}

impl PendingLaunch {
    fn new(request: i64, attempt: i64) -> Arc<Self> {
        Arc::new(Self {
            request,
            attempt,
            worker: Request::default(),
            peer: OnceLock::new(),
            #[cfg(feature = "apple-wan")]
            bridge: OnceLock::new(),
        })
    }

    #[cfg(feature = "apple-wan")]
    pub(super) fn channel_result(&self) -> Result<(), Failure> {
        match self.bridge.get().and_then(|b| b.tunnel.close_reason()) {
            Some(error) => Err(crate::quic_tunnel::failure_from_tunnel(error, false)),
            None => Ok(()),
        }
    }

    // A session may be released or re-prepared during blocking GameStream I/O
    // without cancelling the old worker. Never publish a retired generation.
    fn check(&self) -> Result<(), Failure> {
        self.worker.check()?;
        match c_api::session_snapshot_raw(self.request, self.attempt) {
            Some((s, _))
                if matches!(s.phase, SessionPhase::Preparing | SessionPhase::Authorizing) =>
            {
                Ok(())
            }
            _ => Err(Failure::Cancelled),
        }
    }
}

#[cfg(feature = "apple-wan")]
impl Drop for PendingLaunch {
    fn drop(&mut self) {
        if let Some(bridge) = self.bridge.take() {
            // The seat can be released under CLIENT on the UI thread. Wake the
            // bridge now, but drain its listeners and runtime off that thread.
            bridge.tunnel.cancel();
            let _ = std::thread::Builder::new()
                .name("flashlink-close".into())
                .spawn(move || drop(bridge));
        }
    }
}

// Keep the cancellation flag in the same seat as the session. A cancellation
// arriving before the worker registers must prevent even the first packet.
fn reserve(request: i64, attempt: i64, address: &str) -> Result<Arc<PendingLaunch>, i32> {
    let mut client = CLIENT.lock().map_err(|_| BUSY)?;
    let seat = client
        .active
        .as_mut()
        .filter(|s| s.id == request)
        .ok_or(CANCELLED)?;
    if seat.host != address || u64::try_from(attempt) != Ok(seat.session.id().generation()) {
        return Err(INVALID);
    }
    if let Some(pending) = &seat.lan {
        if pending.attempt == attempt {
            pending.worker.check().map_err(status)?;
            return Err(BUSY);
        }
    }
    if seat.session.snapshot().phase != SessionPhase::Preparing {
        return Err(BUSY);
    }
    let pending = PendingLaunch::new(request, attempt);
    seat.lan = Some(pending.clone());
    Ok(pending)
}

#[no_mangle]
pub extern "C" fn fl_client_lan_cancel(request: i64, attempt: i64) {
    let pending = {
        let Ok(mut client) = CLIENT.lock() else {
            return;
        };
        let Some(seat) = client.active.as_mut().filter(|s| s.id == request) else {
            return;
        };
        if u64::try_from(attempt) != Ok(seat.session.id().generation())
            || !matches!(
                seat.session.snapshot().phase,
                SessionPhase::Preparing | SessionPhase::Authorizing
            )
        {
            return;
        }
        if let Some(pending) = seat.lan.as_ref().filter(|p| p.attempt == attempt) {
            pending.clone()
        } else {
            let pending = PendingLaunch::new(request, attempt);
            pending.worker.cancel();
            seat.lan = Some(pending);
            return;
        }
    };
    pending.worker.cancel();
    #[cfg(feature = "apple-wan")]
    if let Some(bridge) = pending.bridge.get() {
        bridge.tunnel.cancel();
    }
}

type Notify = unsafe extern "C" fn(*mut c_void, i32, *const u8, usize) -> i32;

struct Authorization<'a> {
    target: &'a Target,
    client: &'a ClientIdentity,
    pending: &'a PendingLaunch,
    gs: GameStreamClient<'a>,
    notify: &'a dyn Fn(i32, &[u8]) -> bool,
    token: String,
    pin: String,
    saved: Option<Record>,
}

fn auth_error(err: GameStreamError) -> Failure {
    match err {
        GameStreamError::PairingFailed(_) | GameStreamError::AuthRejected(..) => {
            Failure::PairingTimeout
        }
        other => other.into(),
    }
}

impl pairing::Platform for Authorization<'_> {
    type Record = Record;

    fn probe(&mut self, _: &[u8], _: Duration) -> Result<Status<Record>, Failure> {
        // A restore probe belongs to a temporary WAN bridge only.
        Err(Failure::MissingPairing)
    }

    fn consent(&mut self) -> Result<Consent, Failure> {
        let mut bytes = [0; 2];
        getrandom::fill(&mut bytes).map_err(|_| Failure::Identity)?;
        self.pin = format!("{:04}", u16::from_le_bytes(bytes) % 10000);
        self.token = gamestream::random_hex(16).map_err(|_| Failure::Identity)?;
        let certificate = self
            .gs
            .send_consent_request(
                &self.target.id,
                &self.token,
                &self.pin,
                &self.target.device_name,
            )
            .map_err(auth_error)?;
        Ok(Consent {
            certificate,
            pin: self.pin.clone(),
        })
    }

    fn waiting(&mut self, confirmation: String) {
        if self.pending.check().is_err() || !(self.notify)(1, confirmation.as_bytes()) {
            self.pending.worker.cancel();
        }
    }

    fn authorize(&mut self, certificate: &[u8]) -> Result<Record, Failure> {
        self.pending.check()?;
        let record = Record {
            uuid: self.gs.server_info_http(TIMEOUT)?.unique_id,
            certificate: certificate.to_vec(),
            client_id: self.client.fingerprint().into(),
        };
        record.validate(&self.target.id, self.client)?;
        self.pending.check()?;
        self.gs
            .authorize(
                &self.pin,
                &self.token,
                certificate,
                self.pending.worker.cancel_flag(),
            )
            .map_err(auth_error)?;
        Ok(record)
    }

    fn save(&mut self, record: Record) -> Result<(), Failure> {
        let bytes = serde_json::to_vec(&record).map_err(|_| Failure::Identity)?;
        if !(self.notify)(2, &bytes) {
            return Err(Failure::Setup("pairing storage".into()));
        }
        self.saved = Some(record);
        Ok(())
    }

    fn confirm_lan(&mut self) -> Result<(), Failure> {
        self.pending.check()?;
        self.gs.confirm_pairing(&self.token).map_err(auth_error)
    }
}

fn prepare(
    pending: &PendingLaunch,
    target: &Target,
    client: &ClientIdentity,
    record: &[u8],
    notify: &dyn Fn(i32, &[u8]) -> bool,
) -> Result<Vec<u8>, Failure> {
    pending.check()?;
    let saved: Record = if target.pairing {
        let mut auth = Authorization {
            target,
            client,
            pending,
            notify,
            gs: GameStreamClient::new(client, &target.address, target.port, None)
                .with_request(&pending.worker),
            token: String::new(),
            pin: String::new(),
            saved: None,
        };
        pairing::pair(
            &pending.worker,
            &target.id,
            pairing::Channel::Lan,
            &mut auth,
        )?;
        auth.saved.ok_or(Failure::MissingPairing)?
    } else {
        serde_json::from_slice(record).map_err(|_| Failure::Identity)?
    };
    saved.validate(&target.id, client)?;
    #[cfg(feature = "apple-wan")]
    if target.wan {
        pending.check()?;
        let bridge = wan::open(client, &target.id, &saved.certificate, &pending.worker)?;
        pending.check()?;
        pending.bridge.set(bridge).map_err(|_| Failure::Busy)?;
    }
    let result = launch(pending, target, client, saved);
    #[cfg(feature = "apple-wan")]
    if matches!(result, Ok(_) | Err(Failure::Transport(_))) {
        pending.channel_result()?;
    }
    result
}

fn launch(
    pending: &PendingLaunch,
    target: &Target,
    client: &ClientIdentity,
    saved: Record,
) -> Result<Vec<u8>, Failure> {
    // The stored address binds the session and control ABI, but must never
    // become a destination (including fallback) for a cross-network attempt.
    let (address, local, remote) = if target.wan {
        #[cfg(feature = "apple-wan")]
        {
            let bridge = pending.bridge.get().ok_or(Failure::Cancelled)?;
            ("127.0.0.1", bridge.local_base, bridge.remote_base)
        }
        #[cfg(not(feature = "apple-wan"))]
        return Err(Failure::Cancelled);
    } else {
        (target.address.as_str(), target.port, target.port)
    };
    let offset = i32::from(local) - i32::from(remote);
    let gs = GameStreamClient::new(client, address, local, Some(saved.certificate))
        .with_request(&pending.worker);
    pending.check()?;
    let info = gs.server_info_https(TIMEOUT)?;
    pairing::verify_peer(&saved.uuid, &info.unique_id, info.paired)?;
    pending.check()?;
    let apps = gs.app_list()?;
    let (id, resume) = match session::desktop(
        info.running_game_id,
        apps.iter().map(|app| (app.id, app.title.as_str())),
    )? {
        Desktop::Launch(id) => (id, false),
        Desktop::Resume(id) => (id, true),
    };
    let mut key = [0; 16];
    let mut iv = [0; 4];
    getrandom::fill(&mut key).map_err(|_| Failure::Identity)?;
    getrandom::fill(&mut iv).map_err(|_| Failure::Identity)?;
    let iv = u32::from_be_bytes(iv);
    pending.check()?;
    let (width, height, fps, bitrate_kbps) = target.settings.video;
    let launch = gs.launch_or_resume(
        resume,
        id,
        width,
        height,
        fps,
        &key,
        iv,
        target.settings.play_local_audio,
        offset,
    )?;
    pending.check()?;
    let mut metadata = serde_json::json!({
        "address": address, "rtsp_url": launch.rtsp_session_url,
        "app_version": info.app_version, "gfe_version": info.gfe_version,
        "server_codec_mode_support": info.server_codec_mode_support,
        "width": width, "height": height, "fps": fps, "bitrate_kbps": bitrate_kbps,
        "aes_key_hex": gamestream::hex_upper(&key), "aes_iv_u32": iv,
    });
    if target.wan {
        let port = u32::from(remote) + 21;
        if !["rtsp", "rtspenc"]
            .iter()
            .any(|scheme| launch.rtsp_session_url == format!("{scheme}://{address}:{port}"))
        {
            return Err(Failure::Protocol("bridge RTSP endpoint".into()));
        }
        metadata["wan"] = true.into();
        metadata["local_base"] = local.into();
        metadata["remote_base"] = remote.into();
        metadata["port_offset"] = offset.into();
    }
    let bytes =
        serde_json::to_vec(&metadata).map_err(|_| Failure::Protocol("launch metadata".into()))?;
    pending
        .peer
        .set(Peer {
            id: target.id.clone(),
            port: target.port,
            uuid: saved.uuid,
            client_id: saved.client_id,
        })
        .map_err(|_| Failure::Busy)?;
    Ok(bytes)
}

unsafe fn write(bytes: &[u8], out: *mut u8, capacity: usize) -> i32 {
    if out.is_null() || bytes.len() > capacity || bytes.len() > i32::MAX as usize {
        return INVALID;
    }
    unsafe {
        std::ptr::copy_nonoverlapping(bytes.as_ptr(), out, bytes.len());
    }
    bytes.len() as i32
}

/// # Safety
/// The caller supplies an exclusively writable buffer of capacity bytes.
#[no_mangle]
pub unsafe extern "C" fn fl_client_lan_identity(out: *mut u8, capacity: usize) -> i32 {
    if out.is_null() || capacity < 16384 {
        return INVALID;
    }
    match ClientIdentity::generate_saved() {
        Ok(bytes) => unsafe { write(&bytes, out, capacity) },
        Err(_) => IDENTITY,
    }
}

/// # Safety
/// Input buffers must remain readable for their lengths throughout this call.
/// The output buffer is exclusively writable. The callback and its context must
/// be valid synchronously and must not retain borrowed bytes or unwind.
#[no_mangle]
pub unsafe extern "C" fn fl_client_lan_launch(
    request: i64,
    attempt: i64,
    input: *const u8,
    input_len: usize,
    identity: *const u8,
    identity_len: usize,
    record: *const u8,
    record_len: usize,
    context: *mut c_void,
    notify: Option<Notify>,
    out: *mut u8,
    capacity: usize,
) -> i32 {
    let Some(notify) = notify else { return INVALID };
    if input.is_null()
        || !(1..=1024).contains(&input_len)
        || identity.is_null()
        || !(1..=16384).contains(&identity_len)
        || record_len > 16384
        || (record_len > 0 && record.is_null())
        || out.is_null()
        || capacity < 8192
    {
        return INVALID;
    }
    let input = unsafe { std::slice::from_raw_parts(input, input_len) };
    let target = match Target::parse(input, record_len != 0) {
        Ok(target) => target,
        Err(err) => return err,
    };
    let pending = match reserve(request, attempt, &target.address) {
        Ok(pending) => pending,
        Err(err) => return err,
    };
    let identity = unsafe { std::slice::from_raw_parts(identity, identity_len) };
    let record = if record_len == 0 {
        &[]
    } else {
        unsafe { std::slice::from_raw_parts(record, record_len) }
    };
    let Ok(client) = ClientIdentity::from_saved(identity) else {
        return IDENTITY;
    };
    if target.pairing && !c_api::session_authorizing(request, attempt) {
        return CANCELLED;
    }
    let result = prepare(&pending, &target, &client, record, &|kind, bytes| unsafe {
        notify(context, kind, bytes.as_ptr(), bytes.len()) == 1
    });
    if pending.check().is_err() {
        return CANCELLED;
    }
    match result {
        Ok(bytes) => unsafe { write(&bytes, out, capacity) },
        Err(error) => status(error),
    }
}

#[cfg(test)]
mod tests;
