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
mod pair;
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
const PAIR_CODE: i32 = -14;
#[cfg(feature = "apple-wan")]
const ALREADY_PAIRED: i32 = -15;
const WAN_RELAY: i32 = -16;
#[cfg(feature = "apple-wan")]
const WAN_BACKUP: i32 = -19;
const WAN_RELAY_SETUP: i32 = -20;
const WAN_SIGNAL_NETWORK: i32 = -21;
const AUDIO_IN_USE: i32 = -22;
const AUDIO_UNAVAILABLE: i32 = -23;
const MUTE_UNCONFIRMED: i32 = -27;
const WAN_NO_QUIC: i32 = -28;
const WAN_SIGNAL_AUTH: i32 = -29;
const WAN_SIGNAL_CAPABILITIES: i32 = -30;
const WAN_RATE_LIMIT: i32 = -31;
const LAN_UNREACHABLE: i32 = -24;
#[cfg(feature = "apple-wan")]
const BAD_ENDPOINT: i32 = -25;
#[cfg(feature = "apple-wan")]
const BAD_NATIVE: i32 = -26;
const MAX_INPUT: usize = 64 * 1024;
const TIMEOUT: Duration = Duration::from_secs(6);

fn status(err: Failure) -> i32 {
    use crate::transport::ChannelErrorKind as Channel;
    match err {
        Failure::Channel(error) => match error.kind {
            Channel::HostOffline => WAN_OFFLINE,
            Channel::AuthRevoked => REVOKED,
            Channel::Network => WAN_SIGNAL_NETWORK,
            Channel::DirectConnectFailed => WAN_DIRECT,
            Channel::ConnectionSetupFailed if error.transient() => WAN_DIRECT,
            // Only closed categories produced by the local adapter cross the ABI.
            // Old PCs can successfully register a code without offering QUIC.
            Channel::ConnectionSetupFailed => match error.detail.as_str() {
                "unsupported_pair_host" | "unsupported_host" | "unsupported_fixed_quic" => {
                    WAN_NO_QUIC
                }
                _ => WAN_SETUP,
            },
            Channel::SignalingUnavailable => match error.detail.as_str() {
                "http_401" => WAN_SIGNAL_AUTH,
                "http_429" => WAN_RATE_LIMIT,
                "unsupported_coordinator" => WAN_SIGNAL_CAPABILITIES,
                _ => WAN_SETUP,
            },
            Channel::RelayFailed if error.transient() => WAN_RELAY,
            Channel::RelayFailed => WAN_RELAY_SETUP,
            Channel::PairCodeInvalid => PAIR_CODE,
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

// Only the native client selects the profile, never the discovery reply.
// Legacy names keep their original meaning. Custom modes are all-or-nothing.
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
        // deserialize_map rejects positional arrays. Only an omitted object
        // uses legacy defaults.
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
                #[serde(tag = "quality", rename_all = "snake_case", deny_unknown_fields)]
                enum Fields {
                    Economy {
                        play_local_audio: bool,
                    },
                    Balanced {
                        play_local_audio: bool,
                    },
                    Clarity {
                        play_local_audio: bool,
                    },
                    Custom {
                        width: u32,
                        height: u32,
                        fps: u32,
                        bitrate_kbps: u32,
                        play_local_audio: bool,
                    },
                }

                let fields =
                    Fields::deserialize(serde::de::value::MapAccessDeserializer::new(map))?;
                let (video, play_local_audio) = match fields {
                    Fields::Economy { play_local_audio } => {
                        ((1280, 720, 30, 5_000), play_local_audio)
                    }
                    Fields::Balanced { play_local_audio } => {
                        (StreamSettings::BALANCED, play_local_audio)
                    }
                    Fields::Clarity { play_local_audio } => {
                        ((1920, 1080, 60, 30_000), play_local_audio)
                    }
                    Fields::Custom {
                        width,
                        height,
                        fps,
                        bitrate_kbps,
                        play_local_audio,
                    } => {
                        // Match AppleVideoProfile and the host's live mode bounds.
                        if !(360..=4096).contains(&width)
                            || !(360..=4096).contains(&height)
                            || (width | height) & 1 != 0
                            || width * height > 4096 * 2160
                            || !(1..=240).contains(&fps)
                            || !(500..=150_000).contains(&bitrate_kbps)
                        {
                            return Err(serde::de::Error::custom("invalid stream profile"));
                        }
                        ((width, height, fps, bitrate_kbps), play_local_audio)
                    }
                };
                Ok(StreamSettings {
                    video,
                    play_local_audio,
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
    just_paired: bool,
    #[serde(default)]
    smart: bool,
    #[cfg(feature = "apple-wan")]
    #[serde(default, deserialize_with = "network_settings")]
    network: Option<wan::Settings>,
    #[cfg(feature = "apple-wan")]
    #[serde(default)]
    force_relay: bool,
    #[serde(default)]
    settings: StreamSettings,
    #[serde(default, deserialize_with = "control::required")]
    audio: Option<control::audio::Sample>,
}

// Omission supports the original direct-only ABI. An explicit null, malformed
// profile or invalid credentials must never silently select the built-in route.
#[cfg(feature = "apple-wan")]
fn network_settings<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> Result<Option<wan::Settings>, D::Error> {
    wan::Settings::deserialize(deserializer).map(Some)
}

/// Validate the same wire settings used by both pairing and launch, without
/// creating a seat, resolving names or making any network request.
/// # Safety
/// The input must remain readable for input_len bytes throughout the call.
#[no_mangle]
pub unsafe extern "C" fn fl_client_wan_validate(input: *const u8, input_len: usize) -> i32 {
    if input.is_null() || !(1..=MAX_INPUT).contains(&input_len) {
        return INVALID;
    }
    #[cfg(feature = "apple-wan")]
    {
        let bytes = unsafe { std::slice::from_raw_parts(input, input_len) };
        if bytes.iter().find(|b| !b.is_ascii_whitespace()) != Some(&b'{') {
            return INVALID;
        }
        let Ok(settings) = serde_json::from_slice::<wan::Settings>(bytes) else {
            return INVALID;
        };
        settings.validate().err().unwrap_or(1)
    }
    #[cfg(not(feature = "apple-wan"))]
    WAN_SETUP
}

// The seat needs a nonempty logical key. No placeholder is ever used for DNS,
// packet delivery or persistence when there is no verified LAN address.
fn seat_host(address: &str) -> &str {
    if address.is_empty() {
        "wan.invalid"
    } else {
        address
    }
}

fn endpoint(id: &str, address: &str, port: u16) -> Result<Option<Ipv4Addr>, i32> {
    if !(1032..=65514).contains(&port) || pairing::confirmation_code(id, "0000").is_none() {
        return Err(INVALID);
    }
    if address.is_empty() && cfg!(feature = "apple-wan") {
        return Ok(None);
    }
    let ip: Ipv4Addr = address.parse().map_err(|_| INVALID)?;
    if !(ip.is_private() || cfg!(test) && ip == Ipv4Addr::LOCALHOST) {
        return Err(INVALID);
    }
    Ok(Some(ip))
}

impl Target {
    fn parse(bytes: &[u8], has_record: bool) -> Result<Self, i32> {
        if bytes.iter().find(|b| !b.is_ascii_whitespace()) != Some(&b'{') {
            return Err(INVALID);
        }
        let t: Target = serde_json::from_slice(bytes).map_err(|_| INVALID)?;
        let ip = endpoint(&t.id, &t.address, t.port)?;
        if t.audio.is_some_and(|a| !a.valid())
            || t.device_name.trim().is_empty()
            || t.device_name.len() > 128
            || t.pairing == has_record
            || (t.smart && (t.wan || !has_record))
            || (t.wan && !has_record)
            || (!t.wan && (ip.is_none() || t.just_paired))
        {
            return Err(INVALID);
        }
        if t.wan && !cfg!(feature = "apple-wan") {
            return Err(WAN_SETUP);
        }
        #[cfg(feature = "apple-wan")]
        {
            if !t.wan && t.network.is_some()
                || t.force_relay
                    && (t.just_paired || t.network.as_ref().is_none_or(wan::Settings::is_direct))
            {
                return Err(INVALID);
            }
            if let Some(network) = &t.network {
                network.validate()?;
                if t.force_relay && network.fixed()?.is_some() {
                    return Err(INVALID);
                }
            }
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
    audio: OnceLock<control::audio::Lease>,
    heartbeat: OnceLock<control::HeartbeatVersion>,
    native: OnceLock<std::net::SocketAddr>,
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
            audio: OnceLock::new(),
            heartbeat: OnceLock::new(),
            native: OnceLock::new(),
            #[cfg(feature = "apple-wan")]
            bridge: OnceLock::new(),
        })
    }

    #[cfg(feature = "apple-wan")]
    pub(super) fn channel_result(&self) -> Result<(), Failure> {
        if let Some(bridge) = self.bridge.get() {
            if let Some(error) = bridge.tunnel.close_reason() {
                let cause = crate::quic_tunnel::failure_from_tunnel(error, bridge.relay);
                // A localhost reset can beat the WAN watcher. After a verified
                // launch only an actual transport loss may authorize recovery.
                // Preserve the more precise identity and revocation failures.
                if self.peer.get().is_some()
                    && !wan::transport_lost(error)
                    && !matches!(
                        cause,
                        Failure::Identity | Failure::Revoked | Failure::Protocol(_)
                    )
                {
                    return Err(Failure::Protocol("tunnel ended".into()));
                }
                return Err(cause);
            }
        }
        Ok(())
    }

    #[cfg(feature = "apple-wan")]
    pub(super) fn matches_path(&self, selected: &str) -> bool {
        // A prepared LAN address must never be promoted to a public
        // route by changing the label in the player's open call.
        if self.native.get().is_some() {
            return selected == "ip";
        }
        match self.bridge.get() {
            Some(bridge) if bridge.relay => selected == "personal_turn",
            Some(bridge) if bridge.fixed => selected == "direct_udp",
            Some(_) => selected == "ice_direct",
            None => selected == "lan",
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

impl Drop for PendingLaunch {
    fn drop(&mut self) {
        // A preflight can outlive a cancelled GameStream request. Do not
        // block the UI or the seat lock while undoing a temporary mute.
        if let Some(cancel) = self
            .audio
            .take()
            .and_then(control::audio::Lease::take_cancel)
        {
            #[cfg(feature = "apple-wan")]
            let bridge = self.bridge.take();
            let _ = std::thread::Builder::new()
                .name("flashlink-unmute".into())
                .spawn(move || {
                    cancel.send();
                    #[cfg(feature = "apple-wan")]
                    drop(bridge);
                });
        }
        #[cfg(feature = "apple-wan")]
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

/// Read only the already admitted, paired transport. Do not retain the
/// launch across callbacks or contend with a retiring seat on the UI thread.
#[no_mangle]
pub extern "C" fn fl_client_wan_playback_state(request: i64, attempt: i64) -> i32 {
    #[cfg(feature = "apple-wan")]
    {
        use session::Phase::{Playing, Starting, WaitingForFrame};
        let Ok(client) = CLIENT.try_lock() else {
            return 0;
        };
        let Some(seat) = client.active.as_ref().filter(|s| s.id == request) else {
            return 0;
        };
        if u64::try_from(attempt) != Ok(seat.session.id().generation())
            || !matches!(
                seat.session.phase(),
                SessionPhase::Player(Starting | WaitingForFrame | Playing)
            )
        {
            return 0;
        }
        seat.lan
            .as_ref()
            .filter(|p| p.attempt == attempt && p.peer.get().is_some())
            .and_then(|p| p.bridge.get())
            .map_or(0, wan::Open::playback_state)
    }
    #[cfg(not(feature = "apple-wan"))]
    {
        let _ = (request, attempt);
        0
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
    if !pending
        .audio
        .get()
        .is_some_and(control::audio::Lease::needs_cancel)
    {
        if let Some(bridge) = pending.bridge.get() {
            bridge.tunnel.cancel();
        }
    }
}

type Notify = unsafe extern "C" fn(*mut c_void, i32, *const u8, usize) -> i32;

struct Authorization<'a> {
    id: &'a str,
    device: &'a str,
    #[cfg(feature = "apple-wan")]
    temporary: Option<&'a wan::PairOpen>,
    client: &'a ClientIdentity,
    pending: &'a PendingLaunch,
    gs: GameStreamClient<'a>,
    notify: &'a dyn Fn(i32, &[u8]) -> bool,
    token: String,
    pin: String,
    saved: Option<Record>,
}

impl Authorization<'_> {
    fn check_grant(&self) -> Result<(), Failure> {
        self.pending.check()?;
        #[cfg(feature = "apple-wan")]
        if let Some(reason) = self.temporary.and_then(|t| t.bridge.tunnel.close_reason()) {
            return Err(crate::quic_tunnel::failure_from_tunnel(reason, false));
        }
        Ok(())
    }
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

    fn probe(&mut self, certificate: &[u8], timeout: Duration) -> Result<Status<Record>, Failure> {
        self.check_grant()?;
        let info = self.gs.server_info_https(timeout)?;
        self.check_grant()?;
        let handle = Record {
            uuid: info.unique_id.clone(),
            certificate: certificate.to_vec(),
            client_id: self.client.fingerprint().into(),
        };
        handle.validate(self.id, self.client)?;
        Ok(Status {
            handle,
            uuid: info.unique_id,
            paired: info.paired,
        })
    }

    fn consent(&mut self) -> Result<Consent, Failure> {
        self.check_grant()?;
        let mut bytes = [0; 2];
        getrandom::fill(&mut bytes).map_err(|_| Failure::Identity)?;
        self.pin = format!("{:04}", u16::from_le_bytes(bytes) % 10000);
        self.token = gamestream::random_hex(16).map_err(|_| Failure::Identity)?;
        let certificate = self
            .gs
            .send_consent_request(self.id, &self.token, &self.pin, self.device)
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
        self.check_grant()?;
        let record = Record {
            uuid: self.gs.server_info_http(TIMEOUT)?.unique_id,
            certificate: certificate.to_vec(),
            client_id: self.client.fingerprint().into(),
        };
        record.validate(self.id, self.client)?;
        self.check_grant()?;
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
        #[cfg(feature = "apple-wan")]
        if let Some(pair) = self.temporary {
            return pair::save(pair, self.pending, &record, self.notify);
        }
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

#[derive(Debug)]
enum LaunchError {
    Session(Failure),
    Audio(i32),
    Unreachable,
}

impl From<Failure> for LaunchError {
    fn from(error: Failure) -> Self {
        Self::Session(error)
    }
}

impl From<GameStreamError> for LaunchError {
    fn from(error: GameStreamError) -> Self {
        Self::Session(error.into())
    }
}

fn prepare(
    pending: &PendingLaunch,
    target: &Target,
    client: &ClientIdentity,
    record: &[u8],
    notify: &dyn Fn(i32, &[u8]) -> bool,
) -> Result<Vec<u8>, LaunchError> {
    pending.check()?;
    let saved: Record = if target.pairing {
        let mut auth = Authorization {
            id: &target.id,
            device: &target.device_name,
            #[cfg(feature = "apple-wan")]
            temporary: None,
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
        if let Some(verified) = wan::native::probe(pending, target, client, &saved)? {
            pending
                .native
                .set(verified.endpoint)
                .map_err(|_| Failure::Busy)?;
            return launch(
                pending,
                target,
                client,
                saved,
                Some((verified.info, verified.capability)),
            );
        }
        let bridge = wan::open(
            client,
            &target.id,
            &saved.certificate,
            &pending.worker,
            target.just_paired,
            target.network.as_ref().unwrap_or(&wan::Settings::default()),
            target.force_relay,
        )?;
        pending.check()?;
        pending.bridge.set(bridge).map_err(|_| Failure::Busy)?;
    }
    let result = launch(pending, target, client, saved, None);
    #[cfg(feature = "apple-wan")]
    if matches!(
        result,
        Ok(_)
            | Err(LaunchError::Session(Failure::Transport(_)))
            | Err(LaunchError::Audio(AUDIO_UNAVAILABLE))
    ) {
        pending.channel_result()?;
    }
    result
}

fn launch(
    pending: &PendingLaunch,
    target: &Target,
    client: &ClientIdentity,
    saved: Record,
    verified: Option<(gamestream::ServerInfo, u8)>,
) -> Result<Vec<u8>, LaunchError> {
    // The stored address binds the session and control ABI, but must never
    // become a destination (including fallback) for a cross-network attempt.
    let native;
    let (address, local, remote) = if let Some(peer) = pending.native.get() {
        native = peer.ip().to_string();
        (native.as_str(), peer.port(), peer.port())
    } else if target.wan {
        #[cfg(feature = "apple-wan")]
        {
            let bridge = pending.bridge.get().ok_or(Failure::Cancelled)?;
            ("127.0.0.1", bridge.local_base, bridge.remote_base)
        }
        #[cfg(not(feature = "apple-wan"))]
        return Err(Failure::Cancelled.into());
    } else {
        (target.address.as_str(), target.port, target.port)
    };
    let offset = i32::from(local) - i32::from(remote);
    let gs = GameStreamClient::new(client, address, local, Some(saved.certificate.clone()))
        .with_request(&pending.worker);
    pending.check()?;
    // A smart tap may fall back only before a verified LAN response.
    // Never replay a possibly applied launch, an authentication failure or
    // a request with an operator-selected local route.
    let timeout = if target.smart {
        Duration::from_millis(1600)
    } else {
        TIMEOUT
    };
    let (info, capability) = if let Some((info, caps)) = verified {
        (info, Some(caps))
    } else {
        let info = match gs.server_info_https(timeout) {
            Err(GameStreamError::Unreachable(_)) if target.smart => {
                return Err(LaunchError::Unreachable)
            }
            result => result?,
        };
        (info, None)
    };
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
    let capability = if let Some(sample) = target.audio {
        let ip = address
            .parse::<std::net::IpAddr>()
            .map_err(|_| Failure::Identity)?;
        control::audio::negotiate(
            pending,
            client,
            &saved.certificate,
            (ip, local - 8).into(),
            sample,
            capability,
        )
        .map_err(LaunchError::Audio)?
    } else {
        0
    };
    pending.check()?;
    let launch = gs.launch_or_resume(
        resume,
        id,
        width,
        height,
        fps,
        &key,
        iv,
        capability > 0 || target.settings.play_local_audio,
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
    if target.audio.is_some() {
        metadata["audio_capability"] = capability.into();
    }
    if let Some(_peer) = pending.native.get() {
        #[cfg(feature = "apple-wan")]
        {
            metadata["wan"] = true.into();
            metadata["native"] = true.into();
            metadata["native_base"] = local.into();
            metadata["rtsp_url"] = wan::native::rtsp(&launch.rtsp_session_url, *_peer)?.into();
        }
    } else if target.wan {
        let port = u32::from(remote) + 21;
        if !["rtsp", "rtspenc"]
            .iter()
            .any(|scheme| launch.rtsp_session_url == format!("{scheme}://{address}:{port}"))
        {
            return Err(Failure::Protocol("bridge RTSP endpoint".into()).into());
        }
        metadata["wan"] = true.into();
        #[cfg(feature = "apple-wan")]
        {
            let bridge = pending.bridge.get().ok_or(Failure::Cancelled)?;
            metadata["relay"] = bridge.relay.into();
            if bridge.fixed {
                metadata["fixed"] = true.into();
            }
            for (key, ms) in [
                ("ice_ms", bridge.tunnel.ice_nomination_ms()),
                ("quic_ms", bridge.tunnel.quic_handshake_ms()),
            ] {
                if ms >= 0 {
                    metadata[key] = ms.into();
                }
            }
            metadata["relay_available"] = bridge.backup.into();
        }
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
        || !(1..=MAX_INPUT).contains(&input_len)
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
    let pending = match reserve(request, attempt, seat_host(&target.address)) {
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
        Err(error) => {
            let code = match error {
                LaunchError::Audio(code) => code,
                LaunchError::Unreachable => LAN_UNREACHABLE,
                LaunchError::Session(error) => status(error),
            };
            #[cfg(feature = "apple-wan")]
            if let Some(bridge) = pending.bridge.get() {
                return match code {
                    NETWORK | WAN_DIRECT if bridge.backup => WAN_BACKUP,
                    NETWORK if bridge.relay => WAN_RELAY,
                    _ => code,
                };
            }
            code
        }
    }
}

#[cfg(test)]
mod tests;
