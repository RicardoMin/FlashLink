//! Keep rendezvous off the engine thread. Only current LAN pairings (or an explicit temporary WAN
//! pairing code) can start a WAN tunnel.
mod diagnostics;
mod direct;
#[cfg(feature = "native-ice")]
mod ice;

use crate::lan::{SessionControls, SessionListener};
use crate::wan_http::{Coordinator, OfferResponse, PairedCapabilities, WaitSocket};
use diagnostics::Trace;
use flashlink_wan_signaling::{
    fingerprint, format_pair_code, unix_time, Envelope, Identity, Operation, CLOCK_SKEW_SECS,
    PAIR_CODE_ALPHABET, PAIR_CODE_LEN,
};
use flashlink_wan_tunnel::PairedSession;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeSet, HashMap};
use std::io::{self, Write};
use std::path::Path;
use std::sync::{mpsc, Arc};
use std::time::{Duration, Instant};
use std::{fs, thread};

const MAX_SESSIONS: usize = 4;
const POLL: Duration = Duration::from_secs(9);
// One extra poll for a still-pending direct answer can catch a fresh
// signed ICE offer if UDP was blackholed. Keep the usual heartbeat.
const DIRECT_RECHECK: Duration = Duration::from_secs(4);
// Matches the coordinator's grace for answering an already delivered offer.
#[cfg(any(test, feature = "native-ice"))]
const PAIR_FINISH_GRACE: Duration = Duration::from_secs(90);

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Registration {
    NeedsPairing,
    Registering,
    Registered,
    CoordinatorUnavailable,
    CoordinatorUnsupported,
    PairingDataUnavailable,
    ComponentUnavailable,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Mapping {
    #[default]
    Idle,
    Unavailable,
    Checking,
    Unneeded,
    Mapped,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Status {
    pub registration: Registration,
    pub connected: usize,
    #[serde(default)]
    pub relayed: usize,
    pub connecting: usize,
    pub mapping: Mapping,
}

impl Status {
    pub fn new(registration: Registration) -> Self {
        Self {
            registration,
            connected: 0,
            relayed: 0,
            connecting: 0,
            mapping: Mapping::Idle,
        }
    }

    fn add_session(&mut self, ready: bool, relayed: bool, mapping: Option<&str>) {
        if ready {
            self.connected += 1;
            self.relayed += usize::from(relayed);
        } else {
            self.connecting += 1;
        }
        self.mapping = self.mapping.max(match mapping.map(str::trim) {
            Some("mapped") => Mapping::Mapped,
            Some("unneeded") => Mapping::Unneeded,
            Some("unavailable") => Mapping::Unavailable,
            _ => Mapping::Checking,
        });
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct WanPairInfo {
    /// Empty while registering, on errors and once claimed. Only a confirmed
    /// unused code may be displayed or copied by the UI.
    pub code: String,
    pub expires_in_secs: u64,
    pub status: String,
}

impl WanPairInfo {
    fn status_only(status: impl Into<String>) -> Self {
        Self {
            code: String::new(),
            expires_in_secs: 0,
            status: status.into(),
        }
    }
}

enum WanCommand {
    OpenPairCode,
    ClosePairCode,
    Wake,
    Stop,
}

pub struct Host {
    commands: mpsc::Sender<WanCommand>,
    worker: Option<thread::JoinHandle<()>>,
}

impl Host {
    pub fn start<F>(dir: &Path, base: u16, controls: SessionControls, on_status: F) -> Option<Self>
    where
        F: Fn(Status) + Send + 'static,
    {
        Self::start_with_pairing(dir, base, String::new(), controls, on_status, |_| {})
    }

    pub fn start_with_pairing<F, P>(
        dir: &Path,
        base: u16,
        host_name: String,
        controls: SessionControls,
        on_status: F,
        on_pair: P,
    ) -> Option<Self>
    where
        F: Fn(Status) + Send + 'static,
        P: Fn(Option<WanPairInfo>) + Send + 'static,
    {
        let dir = dir.to_owned();
        let (commands, recv) = mpsc::channel();
        let wake = commands.clone();
        let worker = thread::Builder::new()
            .name("FlashLink WAN".into())
            .spawn(move || {
                if let Err(e) = supervise(
                    &dir, base, &host_name, controls, recv, wake, &on_status, &on_pair,
                ) {
                    note(
                        &dir,
                        &format!(
                            "无法开始跨网连接 ({})",
                            crate::wan_http::failure_category(&e)
                        ),
                    );
                    on_status(Status::new(Registration::ComponentUnavailable));
                }
            })
            .ok()?;
        Some(Self {
            commands,
            worker: Some(worker),
        })
    }

    pub fn open_pair_code(&self) -> bool {
        self.commands.send(WanCommand::OpenPairCode).is_ok()
    }

    pub fn close_pair_code(&self) {
        let _ = self.commands.send(WanCommand::ClosePairCode);
    }
}

impl Drop for Host {
    fn drop(&mut self) {
        let _ = self.commands.send(WanCommand::Stop);
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
    }
}

fn note(dir: &Path, text: &str) {
    if let Ok(mut file) = fs::OpenOptions::new()
        .append(true)
        .create(true)
        .open(dir.join("flashlink-sunshine.log"))
    {
        let _ = writeln!(file, "[FlashLink WAN] {text}");
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum BridgePurpose {
    Paired,
    Pair(u64),
    Restore(u64),
}

impl BridgePurpose {
    #[cfg(any(test, feature = "native-ice"))]
    fn for_code(seq: u64, already_paired: bool) -> Self {
        if already_paired {
            Self::Restore(seq)
        } else {
            Self::Pair(seq)
        }
    }

    fn completes_code(self, seq: u64, ready: bool) -> bool {
        self == Self::Pair(seq) || (self == Self::Restore(seq) && ready)
    }
}

struct Session {
    trace: Trace,
    client: String,
    purpose: BridgePurpose,
    drain_until: Option<Instant>,
    listener: SessionListener,
    tunnel: direct::Bridge,
    answered: bool,
    posting: bool,
    next_post: Instant,
    answer: Option<String>,
}

fn keep_session(
    purpose: BridgePurpose,
    authorized: bool,
    active_seq: Option<u64>,
    drain_until: Option<Instant>,
    now: Instant,
) -> bool {
    match purpose {
        BridgePurpose::Paired => authorized,
        BridgePurpose::Restore(seq) => authorized && active_seq == Some(seq),
        BridgePurpose::Pair(seq) => match drain_until {
            Some(until) => authorized && now < until,
            None => active_seq == Some(seq),
        },
    }
}

impl Session {
    fn ready(&self) -> bool {
        self.tunnel.ready()
    }
    fn update(&mut self) -> Option<&'static str> {
        self.tunnel.update(&self.trace)
    }
    fn add_status(&self, status: &mut Status) {
        self.tunnel.add_status(status, self.ready())
    }
}

impl Drop for Session {
    fn drop(&mut self) {
        self.tunnel.stop(&self.trace);
        self.trace.record("session_ended");
    }
}

enum Event {
    PairCapabilities(u64, io::Result<PairedCapabilities>),
    Discovered(PairedCapabilities),
    Reply(Reply),
}

// A network completion must wake the same receiver as UI commands. Keep the
// existing reply drain after roster refresh so a wake never grants permission.
#[derive(Clone)]
struct SignalOutput {
    replies: mpsc::Sender<Event>,
    wake: mpsc::Sender<WanCommand>,
}

impl SignalOutput {
    fn send(&self, event: Event) {
        if self.replies.send(event).is_ok() {
            let _ = self.wake.send(WanCommand::Wake);
        }
    }
}

/// None requests one asynchronous capability check before signing anything.
/// Reevaluate readiness after discovery, as the socket or roster can change.
// A signed empty Poll retires a stale registration when the server only
// understands SDP. Never advertise a carrier without a usable local endpoint.
fn presence(
    direct_ready: bool,
    ice: bool,
    discovered: Option<PairedCapabilities>,
) -> Option<Operation> {
    if ice && discovered?.ice {
        let caps = discovered?;
        return Some(if caps.relay && caps.quic_only {
            Operation::PollQuicOnly
        } else if caps.relay {
            Operation::PollTurnQuicRelay
        } else {
            Operation::PollQuicIce
        });
    }
    Some(Operation::presence(
        false,
        direct_ready && discovered?.direct,
    ))
}

// A plain poll withdraws a roster. When a local endpoint was ready, discovery
// succeeded but the selected coordinator offered no matching transport.
fn transport_issue(op: Operation, endpoint_ready: bool) -> Option<Registration> {
    if op.supports_quic_ice() || op.supports_transport_v2() {
        None
    } else if endpoint_ready {
        Some(Registration::CoordinatorUnsupported)
    } else {
        Some(Registration::ComponentUnavailable)
    }
}

// Keep v2 advertised while the first client retrieves its signed answer, but
// don't consume a second direct nonce until its own socket is reserved.
// The coordinator redelivers unanswered offers. Nothing is queued locally:
// every delivery still needs a fresh roster, signature and expiration check.
fn can_take_offer(
    seen: &HashMap<String, Instant>,
    session: &str,
    data: &str,
    reserved: bool,
) -> bool {
    seen.len() < 256 && !seen.contains_key(session) && (data != PairedSession::OFFER || reserved)
}

struct Reply {
    source: Source,
    op: Option<Operation>, // None if capability discovery failed before the POST.
    session: String,       // Empty for presence/pair polls.
    pair_seq: Option<u64>, // Identifies which ActivePair instance a pair-open poll belonged to.
    result: io::Result<Option<Box<OfferResponse>>>,
}

enum Source {
    Exchange,
    /// A successful presence on a server supporting a follow-up wait.
    Registered(u64),
    /// The original registration operation determines which offers may run.
    Waited(Arc<WaitSocket>),
}

/// One optional reader per supervisor. Its lifetime is independent of the
/// registration heartbeat, direct UDP reservation and temporary pairing code.
struct OfferWait(Arc<WaitSocket>);

impl Drop for OfferWait {
    fn drop(&mut self) {
        self.0.cancel();
    }
}

impl OfferWait {
    fn take_current(active: &mut Option<Self>, reader: &Arc<WaitSocket>) -> bool {
        active.take_if(|w| Arc::ptr_eq(&w.0, reader)).is_some()
    }

    fn start(
        server: &Arc<Coordinator>,
        output: &SignalOutput,
        id: &Identity,
        registration: Operation,
        signed_at: u64,
    ) -> io::Result<Self> {
        let request = id
            .sign(
                Operation::WaitOffer.as_str(),
                id.id(),
                "",
                "",
                &signed_at.to_string(),
            )
            .map_err(io::Error::other)?;
        let socket = Arc::new(WaitSocket::default());
        let (server, output, reader) = (server.clone(), output.clone(), socket.clone());
        thread::Builder::new()
            .name("FlashLink offer wait".into())
            .spawn(move || {
                let result = server
                    .host_exchange(&request, Some(&reader))
                    .map(|(response, _)| response.map(Box::new));
                reader.cancel();
                output.send(Event::Reply(Reply {
                    source: Source::Waited(reader),
                    op: Some(registration),
                    session: String::new(),
                    pair_seq: None,
                    result,
                }));
            })?;
        Ok(Self(socket))
    }
}

struct ActivePair {
    quic: bool,
    seq: u64,
    code: String,
    expires: Instant,
    next_poll: Instant,
    polling: bool,
    state: PairState,
    last_reported: Option<WanPairInfo>,
}

enum PairState {
    Registering,
    Available,
    Retry(String),
    #[cfg_attr(not(feature = "native-ice"), allow(dead_code))]
    Claimed {
        client: String,
    },
    Failed(String),
}

impl ActivePair {
    fn new(seq: u64, code: String, now: Instant) -> Self {
        Self {
            seq,
            code,
            quic: false,
            expires: now + Duration::from_secs(120),
            next_poll: now,
            polling: false,
            state: PairState::Registering,
            last_reported: None,
        }
    }

    fn should_poll(&self, now: Instant) -> bool {
        !self.polling
            && now >= self.next_poll
            && now < self.expires
            && !matches!(self.state, PairState::Claimed { .. } | PairState::Failed(_))
    }

    #[cfg(any(test, feature = "native-ice"))]
    fn claim(&mut self, client: String) {
        // The verified offer has consumed this code. Stop polling and hide it,
        // but retain the cancellable slot until the original handshake finishes.
        self.state = PairState::Claimed { client };
        self.expires += PAIR_FINISH_GRACE;
    }

    fn info(&self, now: Instant) -> WanPairInfo {
        match &self.state {
            PairState::Registering => WanPairInfo::status_only("正在生成跨网配对码…"),
            PairState::Available if now < self.expires => WanPairInfo {
                code: format_pair_code(&self.code),
                expires_in_secs: self.expires.duration_since(now).as_secs().max(1),
                status: "等待控制端输入配对码…".into(),
            },
            PairState::Available => WanPairInfo::status_only("配对码已过期。"),
            PairState::Claimed { .. } => {
                WanPairInfo::status_only("正在建立连接，请准备核对两端的确认码…")
            }
            PairState::Retry(message) | PairState::Failed(message) => {
                WanPairInfo::status_only(message)
            }
        }
    }
}

enum PairOpenErrorOutcome {
    Ignored,
    ClearActive,
    RetryWithStatus(String),
}

fn classify_pair_open_error(
    active: Option<&ActivePair>,
    reply_seq: Option<u64>,
    status: Option<u16>,
) -> PairOpenErrorOutcome {
    if active.is_none_or(|pair| Some(pair.seq) != reply_seq) {
        return PairOpenErrorOutcome::Ignored;
    }
    match status {
        Some(400 | 401) => PairOpenErrorOutcome::RetryWithStatus(
            "配对码注册被拒绝，请检查本机时间，并确认信令服务器支持跨网配对码。".into(),
        ),
        Some(429) => PairOpenErrorOutcome::RetryWithStatus("信令请求过于频繁，正在重试…".into()),
        Some(410) => PairOpenErrorOutcome::ClearActive,
        _ => PairOpenErrorOutcome::RetryWithStatus("暂时无法联系信令服务器，正在重试…".into()),
    }
}

fn generate_pair_code() -> io::Result<String> {
    let mut random = [0u8; PAIR_CODE_LEN];
    getrandom::fill(&mut random).map_err(|e| io::Error::other(e.to_string()))?;
    Ok(random
        .iter()
        .map(|b| PAIR_CODE_ALPHABET[(*b as usize) % PAIR_CODE_ALPHABET.len()] as char)
        .collect())
}

fn exchange(
    server: &Arc<Coordinator>,
    output: &SignalOutput,
    request: Envelope,
    pair_seq: Option<u64>,
) -> io::Result<()> {
    let (server, output) = (server.clone(), output.clone());
    thread::Builder::new()
        .name("FlashLink rendezvous".into())
        .spawn(move || {
            let mut source = Source::Exchange;
            let result = server
                .host_exchange(&request, None)
                .map(|(response, can_wait)| {
                    if can_wait {
                        source = Source::Registered(request.time);
                    }
                    response.map(Box::new)
                });
            output.send(Event::Reply(Reply {
                source,
                op: request.operation(),
                session: request.session,
                pair_seq,
                result,
            }));
        })?;
    Ok(())
}

// The GET cannot stall revocation or sign a stale roster after host shutdown.
// Only the supervisor holds the identity and decides which poll to submit.
fn discover(server: &Arc<Coordinator>, output: &SignalOutput) -> io::Result<()> {
    let (server, output) = (server.clone(), output.clone());
    thread::Builder::new()
        .name("FlashLink WAN capabilities".into())
        .spawn(move || {
            let event = match server.paired_capabilities() {
                Ok(supported) => Event::Discovered(supported),
                Err(error) => Event::Reply(Reply {
                    source: Source::Exchange,
                    op: None,
                    session: String::new(),
                    pair_seq: None,
                    result: Err(error),
                }),
            };
            output.send(event);
        })?;
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn supervise<F: Fn(Status), P: Fn(Option<WanPairInfo>)>(
    dir: &Path,
    base: u16,
    host_name: &str,
    controls: SessionControls,
    commands: mpsc::Receiver<WanCommand>,
    wake: mpsc::Sender<WanCommand>,
    on_status: &F,
    on_pair: &P,
) -> io::Result<()> {
    let server = Arc::new(Coordinator::load(dir)?);
    #[cfg(feature = "native-ice")]
    let ice;
    let (id, direct) = {
        let cert = fs::read(dir.join("flashlink-cert.pem"))?;
        let key = fs::read(dir.join("flashlink-key.pem"))?;
        let id = Identity::from_pem(&cert, &key).map_err(io::Error::other)?;
        let direct = direct::Endpoint::configured(dir, base, &cert, &key);
        #[cfg(feature = "native-ice")]
        {
            ice = ice::Endpoint::configured(
                dir,
                base,
                &cert,
                &key,
                &server.stun,
                server.stun_alternate.as_deref(),
            );
        }
        (id, direct)
    };
    let mut reserved = None;
    #[cfg(feature = "native-ice")]
    let ice_enabled = ice.is_some() && direct.is_none();
    #[cfg(not(feature = "native-ice"))]
    let ice_enabled = false;
    if !ice_enabled && direct.is_none() {
        return Err(io::Error::new(
            io::ErrorKind::Unsupported,
            "QUIC endpoint unavailable",
        ));
    }
    let clients = controls.paired_clients();
    let (send, replies) = mpsc::channel::<Event>();
    let send = SignalOutput {
        replies: send,
        wake,
    };
    let mut sessions: HashMap<String, Session> = HashMap::new();
    let mut seen = HashMap::new();
    let mut allowed = BTreeSet::new();
    let mut advertised = false;
    let mut poll_had_clients = false;
    let mut transport_error = None;
    let mut polling = false;
    let mut waiting: Option<OfferWait> = None;
    let mut next_poll = Instant::now();
    let mut direct_recheck = None;
    let mut refresh = next_poll;
    let mut retry_delay = POLL;
    let mut failed = false;
    let mut last_status = None;
    let mut roster_readable = true;
    let mut active_pair: Option<ActivePair> = None;
    let mut next_pair_seq: u64 = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(1, |d| u64::from(d.subsec_nanos()) + 1);
    let clean_host_name = crate::lan::display_name(host_name);
    let clean_host_name = if clean_host_name.is_empty() {
        "FlashLink PC".to_owned()
    } else {
        clean_host_name
    };
    loop {
        let now = Instant::now();
        let refresh_status = now >= refresh;
        if refresh_status {
            let result = clients.enabled();
            roster_readable = result
                .as_ref()
                .err()
                .is_none_or(|e| e.kind() == io::ErrorKind::NotFound);
            // A missing file is normal on first use. A corrupt or inaccessible
            // roster must not turn a restore into a new pairing grant.
            if !roster_readable {
                if let Some(old) = active_pair.take() {
                    if let Ok(close) = id.sign("pair-close", id.id(), "", "", &old.code) {
                        let _ = exchange(&server, &send, close, None);
                    }
                    on_pair(Some(WanPairInfo::status_only(
                        "无法读取配对记录，请检查主机的配对数据后重新生成配对码。",
                    )));
                }
            }
            let current: BTreeSet<_> = result
                .unwrap_or_default()
                .iter()
                .map(|cert| fingerprint(cert.as_ref()))
                .collect();
            if current != allowed {
                waiting = None;
                for session in sessions.values() {
                    if !current.contains(&session.client)
                        && (!matches!(session.purpose, BridgePurpose::Pair(_))
                            || session.drain_until.is_some())
                    {
                        session.tunnel.revoke();
                    }
                }
                next_poll = now;
                retry_delay = POLL;
            }
            allowed = current;
            if allowed.is_empty() {
                reserved = None;
            }
            refresh = now + Duration::from_secs(1);
        }
        // Close active pairing slot once its claimed client becomes formally paired.
        if let Some(pair) = active_pair.as_ref() {
            if matches!(&pair.state, PairState::Claimed { client } if allowed.contains(client))
                && sessions
                    .values()
                    .any(|s| s.purpose.completes_code(pair.seq, s.ready()))
            {
                if let Ok(close) = id.sign("pair-close", id.id(), "", "", &pair.code) {
                    let _ = exchange(&server, &send, close, None);
                }
                // Allow the in-flight Step 4 HTTP response to reach the client before
                // disposing of this bridge. Streaming uses a new authenticated session.
                for session in sessions.values_mut() {
                    match session.purpose {
                        BridgePurpose::Pair(seq) if seq == pair.seq => {
                            session.drain_until = Some(now + Duration::from_secs(3));
                        }
                        BridgePurpose::Restore(seq) if seq == pair.seq => {
                            // Always start a new streaming connection after restoring a grant.
                            session.purpose = BridgePurpose::Pair(seq);
                            session.drain_until = Some(now + Duration::from_secs(3));
                        }
                        _ => {}
                    }
                }
                active_pair = None;
                on_pair(None);
            }
        }
        if let Some(pair) = active_pair.as_ref() {
            if now >= pair.expires {
                if let Ok(close) = id.sign("pair-close", id.id(), "", "", &pair.code) {
                    let _ = exchange(&server, &send, close, None);
                }
                active_pair = None;
                on_pair(None);
            }
        }
        sessions.retain(|_, session| {
            let active_seq = active_pair.as_ref().map(|p| p.seq);
            let authorized = allowed.contains(&session.client);
            let keep = keep_session(
                session.purpose,
                authorized,
                active_seq,
                session.drain_until,
                now,
            );
            let reason = if keep {
                session.update()
            } else {
                Some("pairing_revoked")
            };
            if let Some(reason) = reason {
                if direct.is_some() {
                    // This room occupied the only configured UDP endpoint.
                    // Re-register as soon as its socket has been released.
                    next_poll = now;
                }
                session.trace.record(reason);
                if let Some(pair) = active_pair.as_mut().filter(|pair| {
                    matches!(
                        session.purpose,
                        BridgePurpose::Pair(seq) | BridgePurpose::Restore(seq) if seq == pair.seq
                    )
                }) {
                    if session.ready() {
                        // The client normally closes this bridge after committing
                        // pairing, possibly before the next roster refresh.
                        pair.expires = now;
                    } else {
                        pair.state = PairState::Failed(
                            "本次配对未完成，配对码已使用。请取消后重新生成。".into(),
                        );
                    }
                }
            }
            reason.is_none()
        });
        seen.retain(|_, until| *until > now);
        let mut discovered = None;
        for event in replies.try_iter() {
            let event = match event {
                Event::PairCapabilities(seq, result) => {
                    if let Some(pair) = active_pair.as_mut().filter(|p| p.seq == seq) {
                        pair.polling = false;
                        match result {
                            Ok(caps) if caps.pair => pair.quic = true,
                            Ok(_) => pair.state = PairState::Failed(
                                "当前信令服务器不支持跨网配对。请在两端切换到同一台支持 QUIC 的信令服务器，或在同一局域网配对。"
                                    .into(),
                            ),
                            Err(_) => {
                                pair.state = PairState::Failed(
                                    "无法验证信令服务的配对能力，请检查连接后重试。".into(),
                                )
                            }
                        }
                    }
                    continue;
                }
                Event::Discovered(supported) => {
                    polling = false;
                    discovered = Some(supported);
                    continue;
                }
                Event::Reply(reply) => reply,
            };
            if !event.session.is_empty() {
                if let Some(session) = sessions.get_mut(&event.session) {
                    session.posting = false;
                    match event.result {
                        Ok(None) => {
                            session.answered = true;
                            session.trace.record("answer_post_acked");
                            if !failed && direct.is_some() && !session.ready() {
                                direct_recheck =
                                    Some((now + DIRECT_RECHECK, event.session.clone()));
                            }
                        }
                        Ok(Some(_)) => session
                            .trace
                            .record("answer_post_failed reason=unexpected_body"),
                        Err(e) => {
                            session.trace.record(&format!(
                                "answer_post_failed reason={}",
                                crate::wan_http::failure_category(&e)
                            ));
                            // Never retry a rejected selection, identity or revoked room.
                            if matches!(event.op, Some(Operation::Answer | Operation::PairAnswer))
                                && matches!(
                                    crate::wan_http::http_status(&e),
                                    Some(400 | 401 | 403 | 404 | 409)
                                )
                            {
                                sessions.remove(&event.session);
                                continue;
                            }
                        }
                    }
                    session.next_post = now + Duration::from_secs(2);
                }
                continue;
            }
            if event.op == Some(Operation::PairClose) {
                continue;
            }
            if event.op == Some(Operation::PairOpen) {
                let matches_active = active_pair
                    .as_ref()
                    .is_some_and(|pair| Some(pair.seq) == event.pair_seq);
                if !matches_active {
                    continue;
                }
                if let Some(pair) = active_pair.as_mut() {
                    pair.polling = false;
                    match event.result {
                        Ok(None) => pair.state = PairState::Available,
                        Ok(Some(response)) => {
                            // An offer consumes this one-time code even if the
                            // local bridge cannot start or ICE subsequently fails.
                            pair.state = PairState::Failed(
                                "无法处理跨网配对请求，请取消并重新生成配对码。".into(),
                            );
                            let offer = response.offer();
                            if sessions.len() >= MAX_SESSIONS
                                || seen.len() >= 256
                                || seen.contains_key(&offer.session)
                                || offer.op != "pair-offer"
                                || offer.host != id.id()
                                || offer.verify(unix_time()).is_err()
                                || !roster_readable
                                || now >= pair.expires
                            {
                                continue;
                            }
                            let Ok((raw_code, _, _)) =
                                flashlink_wan_signaling::ice::parse_pair_offer(&offer.data)
                            else {
                                continue;
                            };
                            if raw_code != pair.code {
                                continue;
                            }
                            seen.insert(
                                offer.session.clone(),
                                now + Duration::from_secs(2 * CLOCK_SKEW_SECS + 1),
                            );
                            let Some(trace) = Trace::new(dir, &offer.session) else {
                                continue;
                            };
                            trace.record("pair_offer_verified");
                            #[cfg(feature = "native-ice")]
                            if let Some(endpoint) = &ice {
                                match endpoint.start_pair(
                                    offer,
                                    pair,
                                    allowed.contains(&offer.client),
                                    &controls,
                                    trace.clone(),
                                    send.wake.clone(),
                                ) {
                                    Ok(session) => {
                                        pair.claim(offer.client.clone());
                                        sessions.insert(offer.session.clone(), session);
                                    }
                                    Err(error) => trace.record(&format!(
                                        "pair_quic_start_failed reason={error:?}"
                                    )),
                                }
                            }
                        }
                        Err(e) => match classify_pair_open_error(
                            Some(pair),
                            event.pair_seq,
                            crate::wan_http::http_status(&e),
                        ) {
                            PairOpenErrorOutcome::Ignored => {}
                            PairOpenErrorOutcome::ClearActive => {
                                active_pair = None;
                                on_pair(None);
                                continue;
                            }
                            PairOpenErrorOutcome::RetryWithStatus(msg) => {
                                pair.state = PairState::Retry(msg);
                                pair.next_poll = now + Duration::from_secs(4);
                            }
                        },
                    }
                }
                continue;
            }
            let via_wait = matches!(event.source, Source::Waited(_));
            if let Source::Waited(reader) = &event.source {
                // A late result for a retired registration must not touch
                // polling state, including a new reservation for the same pin.
                if !OfferWait::take_current(&mut waiting, reader) {
                    continue;
                }
            } else {
                polling = false;
                direct_recheck = None;
                if !event.op.is_some_and(Operation::supports_transport_v2) || event.result.is_err()
                {
                    reserved = None;
                }
            }
            let response = match event.result {
                // A missed wakeup is harmless. Never retry it in a loop or
                // infer a different transport from a wait's HTTP status.
                Ok(value) if via_wait => value,
                Err(_) if via_wait => continue,
                Ok(value) => {
                    advertised = poll_had_clients;
                    failed = false;
                    retry_delay = POLL;
                    if let (Source::Registered(stamp), Some(op)) = (event.source, event.op) {
                        if advertised && !allowed.is_empty() && now < next_poll {
                            waiting = OfferWait::start(&server, &send, &id, op, stamp).ok();
                        }
                    }
                    value
                }
                Err(e) => {
                    if crate::wan_http::http_status(&e) == Some(409) {
                        // Roster changed within the same Unix second as our prior poll;
                        // retry right after the second boundary instead of backing off 9s.
                        next_poll = now + Duration::from_millis(1100);
                        continue;
                    }
                    if !failed {
                        note(
                            dir,
                            &format!(
                                "信令服务暂不可用 ({})",
                                crate::wan_http::failure_category(&e)
                            ),
                        );
                    }
                    failed = true;
                    next_poll = now + retry_delay;
                    retry_delay = (retry_delay * 2).min(Duration::from_secs(45));
                    continue;
                }
            };
            let Some(response) = response else { continue };
            let offer = response.offer();
            if sessions.len() == MAX_SESSIONS
                || !can_take_offer(&seen, &offer.session, &offer.data, reserved.is_some())
                || offer.op != "offer"
                || offer.host != id.id()
                || !allowed.contains(&offer.client)
                || offer.verify(unix_time()).is_err()
            {
                continue;
            }
            seen.insert(
                offer.session.clone(),
                now + Duration::from_secs(2 * CLOCK_SKEW_SECS + 1),
            );
            let Some(trace) = Trace::new(dir, &offer.session) else {
                continue;
            };
            trace.record("offer_verified");
            if via_wait {
                trace.record("offer_received_by_wait");
                // A second paired session (e.g. starting playback after the
                // app list) should not have to wait a full idle heartbeat.
                // Leave the single fixed UDP slot on its own recheck timer.
                if direct.is_none() {
                    next_poll = next_poll.min(now + Duration::from_secs(1));
                }
            }
            if offer.data == PairedSession::OFFER {
                // A direct room never enters the SDP path, including on setup failure.
                let (Some(endpoint), Some(socket)) = (&direct, reserved.take()) else {
                    trace.record("direct_unavailable");
                    continue;
                };
                match endpoint.start(socket, &id, offer, &controls, trace.clone()) {
                    Ok((session, answer)) => {
                        trace.record("answer_post_started");
                        exchange(&server, &send, answer, None)?;
                        sessions.insert(offer.session.clone(), session);
                    }
                    Err(error) => trace.record(&format!("direct_start_failed reason={error:?}")),
                }
                continue;
            }
            #[cfg(feature = "native-ice")]
            if let Some(mode) = ice::Mode::parse(&offer.data) {
                if let Some(endpoint) = ice
                    .as_ref()
                    .filter(|_| ice_enabled && event.op.is_some_and(|op| mode.supported_by(op)))
                {
                    match endpoint.start(offer, mode, &controls, trace.clone(), send.wake.clone()) {
                        Ok(session) => {
                            sessions.insert(offer.session.clone(), session);
                        }
                        Err(error) => trace.record(&format!("ice_start_failed reason={error:?}")),
                    }
                }
                continue;
            }
            trace.record("unsupported_transport");
        }
        if let Some(pair) = active_pair.as_mut() {
            if pair.should_poll(now) {
                let data = format!(
                    "{base}\n{}\n{clean_host_name}\nturn\n{}\nquic=only",
                    pair.code, pair.seq
                );
                let sent = id
                    .sign("pair-open", id.id(), "", "", &data)
                    .map_err(io::Error::other)
                    .and_then(|req| exchange(&server, &send, req, Some(pair.seq)));
                if sent.is_ok() {
                    pair.polling = true;
                    pair.next_poll = now + Duration::from_secs(2);
                } else {
                    pair.state = PairState::Retry("暂时无法发送配对码注册请求，正在重试…".into());
                    pair.next_poll = now + Duration::from_secs(4);
                }
            }
            let info = pair.info(now);
            if pair.last_reported.as_ref() != Some(&info) {
                on_pair(Some(info.clone()));
                pair.last_reported = Some(info);
            }
        }
        let recheck = direct_recheck.as_ref().is_some_and(|(at, token)| {
            now >= *at && sessions.get(token).is_some_and(|s| !s.ready())
        });
        if !polling && (now >= next_poll || recheck) && (!allowed.is_empty() || advertised) {
            waiting = None;
            // Withdrawing v2 also retires the room at the coordinator. Let any
            // in-flight answer POST finish first, including a retry that raced
            // READY after a lost HTTP acknowledgement.
            let direct_ready = if direct.is_none() {
                false
            } else if let Some(active) = sessions.values().next() {
                active.posting || !active.ready()
            } else {
                if !allowed.is_empty() && reserved.is_none() {
                    reserved = direct.as_ref().and_then(|endpoint| endpoint.reserve(dir));
                }
                reserved.is_some()
            };
            let use_ice = ice_enabled && !allowed.is_empty();
            let operation = presence(direct_ready, use_ice, discovered);
            if let Some(op) = operation {
                let mut data = base.to_string();
                // A coordinator without a common carrier must not publish a
                // usable host. An empty signed roster also retires stale rooms.
                transport_error = transport_issue(op, direct_ready || use_ice);
                if transport_error.is_none() {
                    for peer in &allowed {
                        data.push('\n');
                        data.push_str(peer);
                    }
                }
                if op.supports_quic_relay() && discovered.is_some_and(|caps| caps.audio) {
                    data.push('\n');
                    data.push_str(flashlink_wan_signaling::ice::AUDIO_CAPABILITY);
                }
                if !op.supports_transport_v2() {
                    reserved = None;
                }
                let poll = id
                    .sign(op.as_str(), id.id(), "", "", &data)
                    .map_err(io::Error::other)?;
                exchange(&server, &send, poll, None)?;
                poll_had_clients = transport_error.is_none() && !allowed.is_empty();
                // A slower ICE gather may miss the early check. Keep the
                // ordinary poll unless that would reuse the same timestamp.
                if now + Duration::from_secs(1) >= next_poll {
                    next_poll = now + POLL;
                }
            } else {
                discover(&server, &send)?;
            }
            polling = true;
        }
        for (token, session) in &mut sessions {
            if session.drain_until.is_none() {
                session.listener.accept();
            }
            if session.answered || session.posting || now < session.next_post {
                continue;
            }
            if session.answer.is_none() {
                let data = session.tunnel.take_answer();
                let Some(sdp) = data else {
                    continue;
                };
                session.answer = Some(sdp);
                session.trace.record("answer_generated");
            } else if session.ready() {
                // The peer can only finish admission after it has applied this answer.
                // Its proof also stops duplicate POSTs when the HTTP acknowledgement was lost.
                session.trace.record("answer_confirmed_by_peer");
                session.answered = true;
                continue;
            }
            if let Some(data) = &session.answer {
                // The room deduplicates by payload. Re-sign retries so a lost response does
                // not make us submit a stale timestamp for the rest of the setup budget.
                let answer_op = if session.purpose != BridgePurpose::Paired {
                    "pair-answer"
                } else {
                    "answer"
                };
                let answer = id
                    .sign(answer_op, id.id(), &session.client, token, data)
                    .map_err(io::Error::other)?;
                session.tunnel.signed(&answer);
                session.trace.record("answer_post_started");
                exchange(&server, &send, answer, None)?;
                session.posting = true;
            }
        }
        if refresh_status {
            let registration = if !roster_readable {
                Registration::PairingDataUnavailable
            } else if allowed.is_empty() {
                Registration::NeedsPairing
            } else if failed {
                Registration::CoordinatorUnavailable
            } else if let Some(issue) = transport_error {
                issue
            } else if advertised {
                Registration::Registered
            } else {
                Registration::Registering
            };
            let mut status = Status::new(registration);
            for session in sessions.values() {
                session.add_status(&mut status);
            }
            if last_status != Some(status) {
                on_status(status);
                last_status = Some(status);
            }
        }
        match commands.recv_timeout(Duration::from_millis(
            if sessions.is_empty() && active_pair.is_none() {
                250
            } else {
                50
            },
        )) {
            Ok(WanCommand::OpenPairCode) => {
                if !ice_enabled {
                    on_pair(Some(WanPairInfo::status_only(
                        "缺少配对所需的跨网组件。请先在局域网配对，或使用完整版本。",
                    )));
                    continue;
                }
                if let Some(old) = active_pair.take() {
                    if let Ok(close) = id.sign("pair-close", id.id(), "", "", &old.code) {
                        let _ = exchange(&server, &send, close, None);
                    }
                }
                if let Ok(code) = generate_pair_code() {
                    let seq = next_pair_seq;
                    next_pair_seq = next_pair_seq.wrapping_add(1).max(1);
                    let mut pair = ActivePair::new(seq, code, Instant::now());
                    // First use has an empty roster. Discover separately from the
                    // paired heartbeat and discard stale completions by generation.
                    pair.polling = true;
                    let (coordinator, output) = (server.clone(), send.clone());
                    thread::Builder::new()
                        .name("FlashLink pairing capabilities".into())
                        .spawn(move || {
                            output.send(Event::PairCapabilities(
                                seq,
                                coordinator.paired_capabilities(),
                            ))
                        })?;
                    active_pair = Some(pair);
                    refresh = Instant::now();
                } else {
                    on_pair(Some(WanPairInfo::status_only(
                        "生成配对码失败，请取消后重试。",
                    )));
                }
            }
            Ok(WanCommand::ClosePairCode) => {
                if let Some(old) = active_pair.take() {
                    if let Ok(close) = id.sign("pair-close", id.id(), "", "", &old.code) {
                        let _ = exchange(&server, &send, close, None);
                    }
                }
                on_pair(None);
            }
            Ok(WanCommand::Stop) | Err(mpsc::RecvTimeoutError::Disconnected) => {
                for session in sessions.values() {
                    session.tunnel.cancel();
                }
                if let Some(old) = active_pair.take() {
                    if let Ok(close) = id.sign("pair-close", id.id(), "", "", &old.code) {
                        let _ = exchange(&server, &send, close, None);
                    }
                }
                on_pair(None);
                return Ok(());
            }
            Ok(WanCommand::Wake) | Err(mpsc::RecvTimeoutError::Timeout) => {}
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn signal_completion_wakes_command_receiver_only_after_publication() {
        let (wake, commands) = mpsc::channel();
        let (replies, incoming) = mpsc::channel();
        let output = SignalOutput { wake, replies };
        output.send(Event::Discovered(PairedCapabilities::default()));
        assert!(matches!(commands.try_recv(), Ok(WanCommand::Wake)));
        assert!(matches!(incoming.try_recv(), Ok(Event::Discovered(_))));
        drop(incoming);
        output.send(Event::Discovered(PairedCapabilities::default()));
        assert!(commands.try_recv().is_err());
    }

    #[test]
    fn late_wait_result_cannot_disarm_a_replacement_or_run_twice() {
        let old = Arc::new(WaitSocket::default());
        let current = Arc::new(WaitSocket::default());
        let mut waiting = Some(OfferWait(old.clone()));
        drop(waiting.take());
        assert!(!OfferWait::take_current(&mut waiting, &old));
        waiting = Some(OfferWait(current.clone()));
        assert!(!OfferWait::take_current(&mut waiting, &old));
        assert!(OfferWait::take_current(&mut waiting, &current));
        assert!(!OfferWait::take_current(&mut waiting, &current));
    }

    #[test]
    fn busy_direct_slot_defers_only_new_direct_offers_without_consuming_their_nonce() {
        let first = "a".repeat(32);
        let next = "b".repeat(32);
        let mut seen = HashMap::from([(first.clone(), Instant::now())]);
        let direct = PairedSession::OFFER;
        let sdp = "signed ICE offer";
        assert!(!can_take_offer(&seen, &next, direct, false));
        assert!(can_take_offer(&seen, &"c".repeat(32), sdp, false));
        assert!(!can_take_offer(&seen, &first, direct, true));
        assert!(can_take_offer(&seen, &next, direct, true));
        seen.insert(next.clone(), Instant::now());
        assert!(!can_take_offer(&seen, &next, direct, true));
        assert!(!can_take_offer(&seen, &next, sdp, false));
    }

    #[test]
    fn a_missing_carrier_is_attributed_to_the_correct_side_and_recovers() {
        use Registration::*;
        let missing = Some(PairedCapabilities::default());
        for (direct, ice) in [(false, true), (true, false)] {
            let op = presence(direct, ice, missing).unwrap();
            assert_eq!(
                transport_issue(op, direct || ice),
                Some(CoordinatorUnsupported)
            );
            let restored = Some(PairedCapabilities {
                direct,
                ice,
                ..Default::default()
            });
            let op = presence(direct, ice, restored).unwrap();
            assert_eq!(transport_issue(op, direct || ice), None);
        }
        assert_eq!(
            transport_issue(Operation::Poll, false),
            Some(ComponentUnavailable)
        );
        assert_eq!(
            serde_json::to_value(Status::new(CoordinatorUnsupported)).unwrap()["registration"],
            "coordinator_unsupported"
        );
    }

    #[test]
    fn discovery_never_invents_an_available_transport() {
        let old = Some(PairedCapabilities::default());
        assert_eq!(presence(false, true, old), Some(Operation::Poll));
        assert_eq!(presence(true, false, old), Some(Operation::Poll));
        assert_eq!(presence(true, false, None), None);
        assert_eq!(
            presence(
                true,
                false,
                Some(PairedCapabilities {
                    direct: true,
                    ..Default::default()
                })
            ),
            Some(Operation::PollTransportV2)
        );
        assert_eq!(presence(false, false, None), Some(Operation::Poll));
    }
    #[test]
    fn quic_only_registration_requires_support_and_a_live_endpoint() {
        let mut caps = PairedCapabilities {
            direct: false,
            ice: true,
            relay: true,
            quic_only: true,
            ..Default::default()
        };
        assert_eq!(
            presence(false, true, Some(caps)),
            Some(Operation::PollQuicOnly)
        );
        assert_eq!(presence(false, true, None), None);
        assert_eq!(presence(false, false, Some(caps)), Some(Operation::Poll));
        caps.quic_only = false;
        assert_eq!(
            presence(false, true, Some(caps)),
            Some(Operation::PollTurnQuicRelay)
        );
        caps.relay = false;
        assert_eq!(
            presence(false, true, Some(caps)),
            Some(Operation::PollQuicIce)
        );
    }

    #[test]
    fn streaming_requires_current_authorization() {
        assert!(!keep_session(
            BridgePurpose::Paired,
            false,
            None,
            None,
            Instant::now()
        ));
    }

    #[test]
    fn pairing_reports_if_the_signaling_worker_has_stopped() {
        let (commands, receiver) = mpsc::channel();
        let host = Host {
            commands,
            worker: None,
        };
        assert!(host.open_pair_code());
        assert!(matches!(receiver.try_recv(), Ok(WanCommand::OpenPairCode)));
        drop(receiver);
        assert!(!host.open_pair_code());
    }

    #[test]
    fn previously_authorized_client_keeps_its_code_until_the_bridge_is_ready() {
        let restore = BridgePurpose::for_code(7, true);
        assert!(!restore.completes_code(7, false));
        assert!(!restore.completes_code(8, true));
        assert!(restore.completes_code(7, true));
        assert!(BridgePurpose::for_code(7, false).completes_code(7, false));
    }

    #[test]
    fn mapping_and_session_readiness_are_independent() {
        let mut status = Status::new(Registration::CoordinatorUnavailable);
        status.add_session(true, true, Some("unavailable\n"));
        assert_eq!(status.connected, 1);
        assert_eq!(status.mapping, Mapping::Unavailable);
        status.add_session(false, false, None);
        assert_eq!(status.mapping, Mapping::Checking);
        status.add_session(false, false, Some("unneeded"));
        assert_eq!(status.mapping, Mapping::Unneeded);
        status.add_session(false, true, Some("mapped"));
        assert_eq!((status.connected, status.connecting), (1, 3));
        assert_eq!(status.relayed, 1);
        assert_eq!(status.mapping, Mapping::Mapped);
        assert_eq!(status.registration, Registration::CoordinatorUnavailable);
    }

    #[test]
    fn only_acknowledged_unused_codes_are_shown() {
        let now = Instant::now();
        let mut pair = ActivePair::new(1, "ABCD2345".into(), now);
        let assert_hidden = |info: WanPairInfo| {
            assert!(info.code.is_empty());
            assert_eq!(info.expires_in_secs, 0);
            assert!(!info.status.is_empty());
        };
        assert_hidden(pair.info(now));
        assert!(pair.should_poll(now));
        pair.state = PairState::Available;
        let later = now + Duration::from_secs(4);
        let info = pair.info(later);
        assert_eq!(info.code, "ABCD-2345");
        assert_eq!(info.expires_in_secs, 116);
        assert_hidden(pair.info(pair.expires));
        assert!(!pair.should_poll(pair.expires));

        let PairOpenErrorOutcome::RetryWithStatus(message) =
            classify_pair_open_error(Some(&pair), Some(1), Some(401))
        else {
            panic!("registration rejection must be visible");
        };
        pair.state = PairState::Retry(message);
        assert_hidden(pair.info(later));
        assert!(pair.should_poll(later));

        pair.claim("c".repeat(64));
        assert_hidden(pair.info(later));
        assert!(!pair.should_poll(later));
        pair.state = PairState::Failed("配对通道已关闭".into());
        assert_hidden(pair.info(later));
        assert!(!pair.should_poll(later));
    }

    #[test]
    fn stale_pair_open_410_does_not_clear_newer_active_pair() {
        let active_b = ActivePair::new(2, "BBBB6789".into(), Instant::now());

        assert!(matches!(
            classify_pair_open_error(Some(&active_b), Some(1), Some(410)),
            PairOpenErrorOutcome::Ignored
        ));
        assert!(matches!(
            classify_pair_open_error(Some(&active_b), Some(2), Some(410)),
            PairOpenErrorOutcome::ClearActive
        ));
    }

    #[test]
    fn claimed_session_gets_bounded_grace_but_cancel_still_closes_it() {
        let now = Instant::now();
        let mut pair = ActivePair::new(3, "ABCD2345".into(), now);
        let code_deadline = now + Duration::from_secs(120);
        assert_eq!(pair.expires, code_deadline);
        pair.claim("b".repeat(64));
        assert_eq!(pair.expires, code_deadline + Duration::from_secs(90));
        for when in [now, code_deadline, pair.expires] {
            assert!(pair.info(when).code.is_empty());
            assert!(!pair.should_poll(when));
        }
        let purpose = BridgePurpose::Pair(pair.seq);
        assert!(keep_session(
            purpose,
            false,
            Some(pair.seq),
            None,
            code_deadline
        ));
        assert!(!keep_session(purpose, false, None, None, code_deadline));
        assert!(!keep_session(purpose, false, Some(4), None, code_deadline));
        let drain = Some(now + Duration::from_secs(3));
        assert!(keep_session(purpose, true, None, drain, now));
        assert!(!keep_session(
            purpose,
            true,
            None,
            drain,
            now + Duration::from_secs(4)
        ));
    }
}
