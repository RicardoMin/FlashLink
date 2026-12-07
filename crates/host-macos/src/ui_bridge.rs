//! Loopback NDJSON bridge between `flashlink-host-macos` and the Flutter desktop UI
//! (`apps/flashlink_host`), speaking `flashlink_host_core::ui_protocol` v1.
#[cfg(target_os = "macos")]
use crate::{
    engine::profile_dir,
    native::host_display_name,
    process_guard::ProcessGuard,
    service::{self, Action, DesktopState, Event},
};
#[cfg(target_os = "macos")]
use flashlink_host_core::{
    profile::Options,
    ui_protocol::{
        ClientMsg, ConsentRequest, ControlKind, DeviceInfo, EngineInfo, EngineState, GamepadInfo,
        GamepadKind, PrivacyInfo, ServerMsg, Snapshot, UpdateInfo, UpdateState, ENV_FRONTEND,
        ENV_PORT, ENV_TOKEN, MAX_LINE, PROTOCOL,
    },
    wan, wan_http,
};
#[cfg(target_os = "macos")]
use std::{
    env, fs,
    io::{BufRead, BufReader, Read, Seek, SeekFrom, Write},
    net::{Ipv4Addr, TcpListener, TcpStream},
    path::PathBuf,
    process::{Child, Command, Stdio},
    sync::mpsc,
    thread,
    time::{Duration, Instant},
};

#[cfg(target_os = "macos")]
const LOG_TAIL: u64 = 256 * 1024;
#[cfg(target_os = "macos")]
const HANDSHAKE: Duration = Duration::from_secs(10);

#[cfg(target_os = "macos")]
fn random_token() -> Result<String, String> {
    let mut bytes = [0u8; 24];
    getrandom::fill(&mut bytes).map_err(|e| format!("生成界面鉴权令牌失败：{e}"))?;
    Ok(bytes.iter().map(|b| format!("{b:02x}")).collect())
}

#[cfg(target_os = "macos")]
struct HostState {
    signaling: Option<wan_http::SignalSettings>,
    wan: Option<wan::Status>,
    host_name: String,
    engine: EngineInfo,
    address: Option<String>,
    port: Option<u16>,
    consent: Option<ConsentRequest>,
    devices: Option<Vec<DeviceInfo>>,
    dirty: bool,
}

#[cfg(target_os = "macos")]
impl HostState {
    fn new(signaling: Option<wan_http::SignalSettings>) -> Self {
        let name = host_display_name();
        Self {
            signaling,
            wan: None,
            host_name: if name.is_empty() {
                "Mac 电脑".into()
            } else {
                name
            },
            engine: EngineInfo {
                state: EngineState::Starting,
                title: "正在启动 macOS 串流引擎…".into(),
                details: "支持 macOS 14.2+，插电合盖即可熄屏远程连接。".into(),
            },
            address: None,
            port: None,
            consent: None,
            devices: None,
            dirty: true,
        }
    }

    fn snapshot(&self) -> Snapshot {
        Snapshot {
            signaling: self.signaling.clone(),
            wan: self.wan,
            host_name: self.host_name.clone(),
            host_version: format!("macOS {}", flashlink_update::WINDOWS_VERSION),
            engine: self.engine.clone(),
            address: self.address.clone(),
            port: self.port,
            consent: self.consent.clone(),
            privacy: PrivacyInfo {
                control: ControlKind::Busy,
                active: false,
                message: "macOS 端无需防窥模式；MacBook 插电合盖即可熄屏远程使用。".into(),
            },
            gamepad: GamepadInfo {
                control: GamepadKind::Busy,
                message: "macOS 阶段一暂不支持虚拟手柄转发。".into(),
            },
            devices: self.devices.clone(),
            update: UpdateInfo {
                state: UpdateState::Idle,
                text: "macOS 在线更新将在后续阶段接入。".into(),
                progress: None,
                offer: None,
            },
            firewall_available: false,
            firewall_busy: false,
            report_busy: false,
        }
    }

    fn apply(&mut self, event: Event) -> Option<ServerMsg> {
        match event {
            Event::Wan(status) => {
                self.wan = Some(status);
                self.dirty = true;
                None
            }
            Event::Paused(DesktopState::Locked) => {
                self.engine = EngineInfo {
                    state: EngineState::Paused,
                    title: "屏幕已锁定".into(),
                    details: "解锁 Mac 后会自动恢复局域网发现与串流。".into(),
                };
                self.consent = None;
                self.dirty = true;
                None
            }
            Event::Status(text) => {
                self.engine.details = text;
                self.dirty = true;
                None
            }
            Event::Online { base, address, .. } => {
                self.address = Some(address.clone());
                self.port = Some(base);
                self.engine = EngineInfo {
                    state: EngineState::Online,
                    title: "已就绪，等待手机或平板连接".into(),
                    details: format!("局域网地址：{address} · 基准端口：{base}"),
                };
                self.dirty = true;
                None
            }
            Event::Ask {
                id,
                name,
                address,
                code,
            } => {
                self.consent = Some(ConsentRequest {
                    id,
                    name,
                    address,
                    code,
                });
                self.dirty = true;
                None
            }
            Event::Dismiss => {
                self.consent = None;
                self.dirty = true;
                None
            }
            Event::Failed(message) => {
                self.engine = EngineInfo {
                    state: EngineState::Failed,
                    title: "主机未就绪".into(),
                    details: message,
                };
                self.consent = None;
                self.dirty = true;
                None
            }
            Event::Devices(Ok(list)) => {
                let devices: Vec<_> = list
                    .into_iter()
                    .map(|d| DeviceInfo {
                        id: d.uuid,
                        name: d.name,
                        enabled: d.enabled,
                    })
                    .collect();
                self.devices = Some(devices.clone());
                self.dirty = true;
                Some(ServerMsg::Devices { devices })
            }
            Event::Devices(Err(message)) => Some(ServerMsg::Error {
                code: "devices_failed".into(),
                message,
            }),
        }
    }
}

#[cfg(target_os = "macos")]
fn send_frame(stream: &mut TcpStream, msg: &ServerMsg) -> Result<(), String> {
    let mut line = serde_json::to_string(msg).map_err(|e| e.to_string())?;
    line.push('\n');
    stream.write_all(line.as_bytes()).map_err(|e| e.to_string())?;
    stream.flush().map_err(|e| e.to_string())
}

#[cfg(target_os = "macos")]
fn spawn_service(
    options: Options,
    events: mpsc::Sender<Event>,
) -> (mpsc::Sender<Action>, thread::JoinHandle<()>) {
    let (actions_tx, actions_rx) = mpsc::channel();
    let worker = thread::Builder::new()
        .name("FlashLink macOS service".into())
        .spawn(move || {
            if let Err(err) = service::serve(&options, &events, &actions_rx) {
                let _ = events.send(Event::Failed(err));
            }
        })
        .expect("spawn macOS host service thread");
    (actions_tx, worker)
}

#[cfg(target_os = "macos")]
fn read_logs(dir: &std::path::Path) -> (String, bool) {
    let path = dir.join("flashlink-sunshine.log");
    let Ok(mut file) = fs::File::open(&path) else {
        return ("暂无日志。".into(), false);
    };
    let len = file.metadata().map(|m| m.len()).unwrap_or(0);
    let truncated = len > LOG_TAIL;
    if truncated {
        let _ = file.seek(SeekFrom::Start(len - LOG_TAIL));
    }
    let mut buf = Vec::new();
    let _ = file.take(LOG_TAIL).read_to_end(&mut buf);
    (String::from_utf8_lossy(&buf).into_owned(), truncated)
}

/// Run the loopback NDJSON UI bridge. If `FLASHLINK_HOST_UI_EXE` is set, launches the Flutter UI
/// automatically; otherwise prints `FLASHLINK_UI_PORT` and `FLASHLINK_UI_TOKEN` for a UI client.
#[cfg(target_os = "macos")]
pub fn run(options: Options) -> Result<(), String> {
    let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0))
        .map_err(|e| format!("无法绑定本机界面桥接端口：{e}"))?;
    let port = listener
        .local_addr()
        .map_err(|e| e.to_string())?
        .port();
    let token = random_token()?;

    let mut ui_child: Option<(Child, ProcessGuard)> = None;
    if let Some(frontend) = env::var_os(ENV_FRONTEND) {
        let mut cmd = Command::new(frontend);
        cmd.env(ENV_PORT, port.to_string())
            .env(ENV_TOKEN, &token)
            .stdin(Stdio::null())
            .stdout(Stdio::inherit())
            .stderr(Stdio::inherit());
        let (child, guard) = ProcessGuard::spawn(&mut cmd)
            .map_err(|e| format!("启动 Flutter 主机界面失败：{e}"))?;
        ui_child = Some((child, guard));
    } else {
        println!("{ENV_PORT}={port}");
        println!("{ENV_TOKEN}={token}");
        let _ = std::io::stdout().flush();
    }

    let (event_tx, event_rx) = mpsc::channel();
    let signaling = profile_dir(&options)
        .ok()
        .map(|dir| wan_http::SignalSettings::load(&dir));
    let mut state = HostState::new(signaling);
    let (mut action_tx, mut service_worker) = spawn_service(options.clone(), event_tx.clone());

    listener.set_nonblocking(true).map_err(|e| e.to_string())?;
    let accept_deadline = Instant::now() + HANDSHAKE;
    let mut stream = loop {
        match listener.accept() {
            Ok((stream, _)) => break stream,
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                if ui_child.is_some() && Instant::now() >= accept_deadline {
                    let _ = action_tx.send(Action::Stop);
                    let _ = service_worker.join();
                    return Err("等待 Flutter 控制面板连接超时。".into());
                }
                while let Ok(ev) = event_rx.try_recv() {
                    let _ = state.apply(ev);
                }
                thread::sleep(Duration::from_millis(30));
            }
            Err(e) => return Err(format!("界面桥接监听失败：{e}")),
        }
    };
    stream.set_nonblocking(false).map_err(|e| e.to_string())?;
    stream
        .set_read_timeout(Some(HANDSHAKE))
        .map_err(|e| e.to_string())?;
    let mut reader = BufReader::new(stream.try_clone().map_err(|e| e.to_string())?);
    let mut hello_line = String::new();
    (&mut reader)
        .take(MAX_LINE)
        .read_line(&mut hello_line)
        .map_err(|e| format!("读取界面握手失败：{e}"))?;
    match serde_json::from_str::<ClientMsg>(&hello_line) {
        Ok(ClientMsg::Hello {
            token: peer_token,
            protocol,
        }) if peer_token == token && protocol == PROTOCOL => {}
        _ => return Err("界面桥接鉴权或协议版本校验失败。".into()),
    }
    send_frame(
        &mut stream,
        &ServerMsg::Welcome {
            protocol: PROTOCOL,
            snapshot: Box::new(state.snapshot()),
        },
    )?;
    state.dirty = false;

    let (client_tx, client_rx) = mpsc::channel::<Result<ClientMsg, String>>();
    let _ = reader.get_ref().set_read_timeout(None);
    thread::Builder::new()
        .name("FlashLink UI reader".into())
        .spawn(move || {
            let mut line = String::new();
            loop {
                line.clear();
                match (&mut reader).take(MAX_LINE).read_line(&mut line) {
                    Ok(0) => break,
                    Ok(_) => {
                        if line.trim().is_empty() {
                            continue;
                        }
                        let parsed = serde_json::from_str::<ClientMsg>(&line)
                            .map_err(|e| format!("无效指令：{e}"));
                        if client_tx.send(parsed).is_err() {
                            break;
                        }
                    }
                    Err(e) => {
                        let _ = client_tx.send(Err(e.to_string()));
                        break;
                    }
                }
            }
        })
        .map_err(|e| e.to_string())?;

    let mut running = true;
    while running {
        while let Ok(ev) = event_rx.try_recv() {
            if let Some(msg) = state.apply(ev) {
                let _ = send_frame(&mut stream, &msg);
            }
        }
        if state.dirty {
            let _ = send_frame(
                &mut stream,
                &ServerMsg::Snapshot {
                    snapshot: Box::new(state.snapshot()),
                },
            );
            state.dirty = false;
        }
        match client_rx.recv_timeout(Duration::from_millis(80)) {
            Ok(Ok(msg)) => match msg {
                ClientMsg::RequestSnapshot => state.dirty = true,
                ClientMsg::ListDevices => {
                    let _ = action_tx.send(Action::ListDevices);
                }
                ClientMsg::RevokeDevice { id } => {
                    let _ = action_tx.send(Action::Revoke(id));
                }
                ClientMsg::RespondConsent { id, allow } => {
                    let _ = action_tx.send(Action::Answer(id, allow));
                }
                ClientMsg::ImportSignaling { profile, activate } => {
                    match profile_dir(&options).and_then(|dir| {
                        wan_http::SignalSettings::save(&dir, Some(&profile), activate)
                            .map_err(|e| e.to_string())?;
                        Ok(wan_http::SignalSettings::load(&dir))
                    }) {
                        Ok(settings) => {
                            state.signaling = Some(settings);
                            state.dirty = true;
                            if activate {
                                let _ = action_tx.send(Action::ReloadSignaling);
                            }
                        }
                        Err(message) => {
                            let _ = send_frame(
                                &mut stream,
                                &ServerMsg::Error {
                                    code: "signaling_failed".into(),
                                    message,
                                },
                            );
                        }
                    }
                }
                ClientMsg::RestoreSignaling => {
                    if let Ok(dir) = profile_dir(&options) {
                        if wan_http::SignalSettings::save(&dir, None, false).is_ok() {
                            state.signaling = Some(wan_http::SignalSettings::load(&dir));
                            state.dirty = true;
                            let _ = action_tx.send(Action::ReloadSignaling);
                        }
                    }
                }
                ClientMsg::RequestLogs => {
                    let dir = profile_dir(&options).unwrap_or_else(|_| PathBuf::from("."));
                    let (text, truncated) = read_logs(&dir);
                    let _ = send_frame(&mut stream, &ServerMsg::Logs { text, truncated });
                }
                ClientMsg::RestartEngine => {
                    let _ = action_tx.send(Action::Stop);
                    let _ = service_worker.join();
                    let (tx, worker) = spawn_service(options.clone(), event_tx.clone());
                    action_tx = tx;
                    service_worker = worker;
                    state.engine.state = EngineState::Starting;
                    state.dirty = true;
                }
                ClientMsg::StopEngine => {
                    let _ = action_tx.send(Action::Stop);
                    state.engine.state = EngineState::Stopped;
                    state.engine.title = "串流引擎已停止".into();
                    state.dirty = true;
                }
                ClientMsg::QuitHost => {
                    let _ = send_frame(&mut stream, &ServerMsg::Quit);
                    running = false;
                }
                ClientMsg::TogglePrivacy
                | ClientMsg::InstallGamepadDriver
                | ClientMsg::RestoreDisplay
                | ClientMsg::ConfigureFirewall
                | ClientMsg::ExportReport
                | ClientMsg::RequestLicenses
                | ClientMsg::CheckUpdate
                | ClientMsg::RespondUpdate { .. }
                | ClientMsg::WindowVisibility { .. }
                | ClientMsg::Hello { .. } => {}
            },
            Ok(Err(_)) | Err(mpsc::RecvTimeoutError::Disconnected) => running = false,
            Err(mpsc::RecvTimeoutError::Timeout) => {}
        }
    }

    let _ = action_tx.send(Action::Stop);
    let _ = service_worker.join();
    if let Some((mut child, guard)) = ui_child {
        let pgid = guard.pgid();
        ProcessGuard::terminate_child(&mut child, pgid, Duration::from_secs(1));
    }
    Ok(())
}
