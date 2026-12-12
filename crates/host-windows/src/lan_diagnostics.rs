//! Local-only checks shared by the setup completion page and the running host.
//! Only an explicit, validated selection can invoke the separate UAC helper.
mod listeners;

use crate::{bundle, host_update, privacy_driver, stream_runtime};
use flashlink_host_core::ui_protocol::{
    FirewallStatus, LanProfile, LanStatus, NetworkCategory, ServerMsg,
};
use std::{
    env,
    ffi::OsString,
    io::{self, Read},
    path::PathBuf,
    process::{Command, ExitCode, Stdio},
    thread,
    time::{Duration, Instant},
};
use windows_sys::Win32::{Foundation::ERROR_CANCELLED, UI::Shell::FOLDERID_System};

pub const PRIVATE_ARGUMENT: &str = "--lan-make-private";
const STALE: &str = "网络已变化或不再是公用网络，请重新检测并核对。";

pub enum Target {
    Setup(PathBuf),
    Running {
        engine: PathBuf,
        base: u16,
        pid: u32,
        system: bool,
    },
}

fn valid_token(token: &str) -> bool {
    token.len() == 64
        && token
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

// A broken CIM provider should not leave the action disabled indefinitely.
// Drain stdout concurrently so a large list of network profiles cannot block exit.
fn run(cmd: &mut Command) -> io::Result<(u32, Vec<u8>)> {
    let mut child = cmd
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .stdout(Stdio::piped())
        .spawn()?;
    let mut pipe = child.stdout.take().unwrap().take(64 * 1024);
    let output = thread::spawn(move || {
        let mut data = Vec::new();
        pipe.read_to_end(&mut data)?;
        Ok::<_, io::Error>(data)
    });
    let start = Instant::now();
    loop {
        if let Some(status) = child.try_wait()? {
            let data = output
                .join()
                .map_err(|_| io::Error::other("PowerShell output"))??;
            return Ok((status.code().unwrap_or(1) as u32, data));
        }
        if start.elapsed() > Duration::from_secs(25) {
            let _ = child.kill();
            let _ = child.wait();
            return Err(io::ErrorKind::TimedOut.into());
        }
        thread::sleep(Duration::from_millis(80));
    }
}

fn profile_script(token: Option<&str>) -> io::Result<Command> {
    if token.is_some_and(|v| !valid_token(v)) {
        return Err(io::ErrorKind::InvalidInput.into());
    }
    let script = include_str!("../assets/lan-profile.ps1")
        .replace("__TARGET__", &format!("'{}'", token.unwrap_or_default()));
    let mut cmd = host_update::powershell(&script)?;
    cmd.current_dir(privacy_driver::known_folder(&FOLDERID_System)?);
    Ok(cmd)
}

fn profiles() -> Option<Vec<LanProfile>> {
    let (code, json) = run(&mut profile_script(None).ok()?).ok()?;
    if code != 0 {
        return None;
    }
    serde_json::from_slice(&json).ok()
}

pub fn set_private_elevated(mut args: impl Iterator<Item = OsString>) -> ExitCode {
    let pid = args
        .next()
        .and_then(|arg| arg.to_str()?.parse::<u32>().ok());
    let token = args.next().and_then(|arg| arg.into_string().ok());
    let (Some(pid), Some(token), None) = (pid, token, args.next()) else {
        return ExitCode::from(2);
    };
    if !valid_token(&token) {
        return ExitCode::from(2);
    }
    let Ok(_caller) = stream_runtime::caller(pid) else {
        return ExitCode::from(5);
    };
    // The script re-enumerates connections *after* UAC and checks the result.
    match profile_script(Some(&token)).and_then(|mut cmd| run(&mut cmd)) {
        Ok((code @ 0..=4, _)) => ExitCode::from(code as u8),
        _ => ExitCode::from(4),
    }
}

fn make_private(token: &str) -> Result<(), &'static str> {
    let args = format!("{PRIVATE_ARGUMENT} {} {token}", std::process::id());
    match privacy_driver::launch_elevated(std::ptr::null_mut(), &args) {
        Ok(0) => Ok(()),
        Ok(2) => Err(STALE),
        Ok(3) => Err("无法设为专用网络，请检查管理员权限或组织策略。"),
        Ok(4) => Err("未能确认网络更改结果，请重新检测。"),
        Ok(5) => Err("请使用当前 Windows 帐户授权，或在 Windows 网络属性中手动设置。"),
        Err(e) if e.raw_os_error() == Some(ERROR_CANCELLED as i32) => {
            Err("已取消管理员授权，未更改网络类型。")
        }
        _ => Err("无法更改网络类型，请在 Windows 网络属性中检查。"),
    }
}

fn firewall(target: &Target) -> Option<FirewallStatus> {
    let (gui, engine, bases, mode) = match target {
        Target::Setup(root) => (
            root.join("Application/FlashLink.exe"),
            root.join("Engines/Current").join(bundle::ENGINE_MEMBER),
            crate::AUTOMATIC_PORTS,
            "both",
        ),
        Target::Running {
            engine,
            base,
            system,
            ..
        } => (
            env::current_exe().ok()?,
            engine.clone(),
            std::slice::from_ref(base),
            if *system { "1" } else { "0" },
        ),
    };
    let mut cmd = host_update::powershell(include_str!("../assets/check-firewall.ps1")).ok()?;
    cmd.env(
        "FLASHLINK_CHECK_GUI",
        gui.to_string_lossy().replace('/', "\\"),
    )
    .env(
        "FLASHLINK_CHECK_ENGINE",
        engine.to_string_lossy().replace('/', "\\"),
    )
    .env(
        "FLASHLINK_CHECK_BASES",
        bases
            .iter()
            .map(u16::to_string)
            .collect::<Vec<_>>()
            .join(","),
    )
    .env("FLASHLINK_CHECK_SERVICE", mode);
    let (0, output) = run(&mut cmd).ok()? else {
        return None;
    };
    match std::str::from_utf8(&output).ok()?.trim() {
        "ready" => Some(FirewallStatus::Ready),
        "blocked" => Some(FirewallStatus::Blocked),
        "missing" => Some(FirewallStatus::Missing),
        _ => None,
    }
}

fn check(target: Target, token: Option<String>) -> LanStatus {
    let change = token.as_deref().map(make_private);
    let mut result = LanStatus::default();
    let profiles = thread::scope(|scope| {
        let rules = scope.spawn(|| firewall(&target));
        let profiles = profiles();
        result.firewall = rules.join().unwrap_or_default().unwrap_or_default();
        profiles
    });
    if let Some(profiles) = profiles {
        result.profiles = profiles;
    } else {
        result.error = Some("无法读取 Windows 网络配置，请稍后重新检测。".into());
    }
    match change {
        Some(Ok(())) => result.message = Some("已将所选网络设为专用。".into()),
        Some(Err(error)) => result.error = Some(error.into()),
        None => {}
    }
    if let Target::Running { base, pid, .. } = target {
        listeners::check(&mut result, base, pid);
    }
    result
}

#[derive(Default)]
pub struct Monitor {
    last: LanStatus,
    job: Option<thread::JoinHandle<LanStatus>>,
}

impl Monitor {
    pub fn busy(&self) -> bool {
        self.job.is_some()
    }

    #[cfg(test)]
    pub fn simulated(job: thread::JoinHandle<LanStatus>) -> Self {
        Self {
            job: Some(job),
            ..Self::default()
        }
    }

    pub fn inspect(&mut self, target: Target) -> ServerMsg {
        self.start(target, None)
    }

    pub fn make_setup_network_private(&mut self, root: PathBuf, token: String) -> ServerMsg {
        self.start(Target::Setup(root), Some(token))
    }

    fn start(&mut self, target: Target, token: Option<String>) -> ServerMsg {
        let mut status = self.last.clone();
        status.error = None;
        status.message = None;
        if !self.busy() {
            if let Some(token) = &token {
                let mut matched = status.profiles.iter().filter(|p| p.token == *token);
                if !valid_token(token)
                    || matched.next().map(|p| p.category) != Some(NetworkCategory::Public)
                    || matched.next().is_some()
                {
                    status.error = Some(STALE.into());
                    return ServerMsg::LanStatus { status };
                }
            }
            self.job = Some(thread::spawn(move || check(target, token)));
        }
        status.busy = true;
        ServerMsg::LanStatus { status }
    }

    pub fn poll(&mut self) -> Option<ServerMsg> {
        if !self.job.as_ref()?.is_finished() {
            return None;
        }
        self.last = self.job.take()?.join().unwrap_or_else(|_| LanStatus {
            error: Some("局域网检测失败，请重新检测。".into()),
            ..Default::default()
        });
        Some(ServerMsg::LanStatus {
            status: self.last.clone(),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_an_unambiguous_public_profile_can_reach_elevation() {
        let token = "a".repeat(64);
        assert!(valid_token(&token));
        for bad in ["", "0", &"A".repeat(64), &format!("{}'", "a".repeat(63))] {
            assert!(profile_script(Some(bad)).is_err());
        }
        let mut monitor = Monitor::default();
        let profile = LanProfile {
            token: token.clone(),
            category: NetworkCategory::Private,
            name: "Wi-Fi".into(),
            adapter: "WLAN".into(),
            address: "192.168.1.1".into(),
        };
        let public = LanProfile {
            category: NetworkCategory::Public,
            ..profile.clone()
        };
        for profiles in [vec![], vec![profile], vec![public.clone(), public]] {
            monitor.last.profiles = profiles;
            let ServerMsg::LanStatus { status } =
                monitor.make_setup_network_private(PathBuf::new(), token.clone())
            else {
                panic!()
            };
            assert_eq!(status.error.as_deref(), Some(STALE));
            assert!(!monitor.busy() && !status.busy);
        }
    }

    #[test]
    #[ignore = "read-only check on a Windows host with FlashLink installed"]
    fn installed_network_guidance() {
        let root = PathBuf::from(
            env::var_os("FLASHLINK_TEST_LAN_ROOT")
                .expect("Set FLASHLINK_TEST_LAN_ROOT to your installation directory"),
        );
        let status = check(Target::Setup(root), None);
        assert!(status.error.is_none());
        assert!(status.profiles.iter().all(|p| valid_token(&p.token)));
        assert_eq!(status.firewall, FirewallStatus::Ready);
        eprintln!(
            "Network categories: {:?}",
            status
                .profiles
                .iter()
                .map(|p| p.category)
                .collect::<Vec<_>>()
        );
    }

    #[test]
    fn setup_does_not_report_unstarted_ports() {
        let frame = serde_json::to_value(ServerMsg::LanStatus {
            status: LanStatus::default(),
        })
        .unwrap();
        assert_eq!(frame["type"], "lan_status");
        assert_eq!(frame["status"]["firewall"], "unknown");
        for name in ["discovery", "approval", "stream", "base"] {
            assert!(frame["status"][name].is_null());
        }
    }
}
