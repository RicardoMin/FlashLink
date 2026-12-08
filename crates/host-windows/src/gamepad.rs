//! Detects the ViGEmBus virtual gamepad driver and installs the pinned official release on request.
//!
//! Sunshine can only present a client gamepad to Windows through a virtual gamepad driver. ViGEmBus is
//! the only driver that needs no license, so the host keeps `controller` enabled exactly while that
//! driver is running. Everything here is opt-in: detection is read-only, and installation runs the
//! official signed installer elevated, only after its pinned SHA-256 matches. The elevated step
//! verifies the installer again inside an administrator-only directory and starts it from there,
//! so nothing can swap the file between the check and the run.
use base64::{engine::general_purpose::STANDARD, Engine};
use sha2::{Digest, Sha256};
use std::{
    env, fs, io,
    mem::{size_of, size_of_val},
    os::windows::{
        ffi::OsStrExt,
        io::{AsRawHandle, FromRawHandle, OwnedHandle},
    },
    path::{Path, PathBuf},
    ptr,
    thread,
    time::{Duration, Instant},
};
use windows_sys::Win32::{
    Devices::DeviceAndDriverInstallation::*,
    Foundation::{
        ERROR_CANCELLED, ERROR_NO_MORE_ITEMS, ERROR_SUCCESS_REBOOT_REQUIRED, HWND, WAIT_OBJECT_0,
    },
    System::{
        Com::{
            CoInitializeEx, CoUninitialize, COINIT_APARTMENTTHREADED, COINIT_DISABLE_OLE1DDE,
        },
        Registry::*,
        Threading::{GetExitCodeProcess, WaitForSingleObject, INFINITE},
    },
    UI::{Shell::*, WindowsAndMessaging::SW_SHOWNORMAL},
};

/// Official ViGEmBus release. The project is archived, so this URL and digest are pinned together:
/// a download that no longer matches is never executed.
pub const INSTALLER_URL: &str =
    "https://github.com/nefarius/ViGEmBus/releases/download/v1.22.0/ViGEmBus_1.22.0_x64_x86_arm64.exe";
pub const INSTALLER_SHA256: &str =
    "89220a7865076b342892f98865f3499fb7c4cfd673159e89d352c360fd014c6a";
pub const INSTALLER_SIZE: u64 = 6_278_576;
const INSTALLER_NAME: &str = "ViGEmBus_1.22.0_x64_x86_arm64.exe";
/// Advanced Installer bootstrapper: no UI, never restart, and keep a log for diagnosis.
const INSTALLER_ARGUMENTS: &str = "/quiet /norestart /log";
const STARTUP_GRACE: Duration = Duration::from_secs(10);

/// Whether Windows can currently attach a virtual gamepad for a streamed client.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum State {
    /// The bus device is running: Sunshine may forward client gamepads.
    Ready,
    /// No ViGEmBus device node exists on this machine.
    Missing,
    /// The device node exists and Windows is still starting it.
    Starting,
    /// The device node exists and Windows asks for a restart first.
    RestartRequired,
    /// The device node exists but Windows reports a problem code.
    Problem(u32),
}

fn wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain([0]).collect()
}

fn device_status(flags: u32, problem: u32) -> State {
    if flags & DN_HAS_PROBLEM != 0 {
        return match problem {
            CM_PROB_NEED_RESTART => State::RestartRequired,
            code => State::Problem(code),
        };
    }
    if flags & DN_STARTED != 0 {
        State::Ready
    } else {
        State::Starting
    }
}

/// The bus is a root-enumerated device whose hardware ID names ViGEmBus. The prefix differs between
/// releases, so match the driver name only.
fn is_vigem_id(id: &str) -> bool {
    id.to_ascii_lowercase().contains("vigembus")
}

struct DeviceSet(HDEVINFO);
impl Drop for DeviceSet {
    fn drop(&mut self) {
        unsafe {
            SetupDiDestroyDeviceInfoList(self.0);
        }
    }
}

fn node() -> SP_DEVINFO_DATA {
    SP_DEVINFO_DATA {
        cbSize: size_of::<SP_DEVINFO_DATA>() as _,
        ..Default::default()
    }
}

/// Rank the states of several matching device nodes; a running node always wins.
fn combine(states: impl IntoIterator<Item = State>) -> State {
    let mut best = State::Missing;
    let rank = |state: State| match state {
        State::Ready => 4,
        State::RestartRequired => 3,
        State::Problem(_) => 2,
        State::Starting => 1,
        State::Missing => 0,
    };
    for state in states {
        if rank(state) > rank(best) {
            best = state;
        }
    }
    best
}

fn device() -> io::Result<State> {
    unsafe {
        let set = DeviceSet(SetupDiGetClassDevsW(
            ptr::null(),
            ptr::null(),
            ptr::null_mut(),
            DIGCF_PRESENT | DIGCF_ALLCLASSES,
        ));
        if set.0 == -1 {
            return Err(io::Error::last_os_error());
        }
        let mut found = Vec::new();
        for i in 0.. {
            let mut dev = node();
            if SetupDiEnumDeviceInfo(set.0, i, &mut dev) == 0 {
                let e = io::Error::last_os_error();
                return if e.raw_os_error() == Some(ERROR_NO_MORE_ITEMS as i32) {
                    Ok(combine(found))
                } else {
                    Err(e)
                };
            }
            let mut ids = [0u16; 2048];
            let mut size = 0;
            if SetupDiGetDeviceRegistryPropertyW(
                set.0,
                &dev,
                SPDRP_HARDWAREID,
                ptr::null_mut(),
                ids.as_mut_ptr().cast(),
                size_of_val(&ids) as _,
                &mut size,
            ) == 0
            {
                continue;
            }
            let matches = ids[..size as usize / 2]
                .split(|v| *v == 0)
                .any(|s| is_vigem_id(&String::from_utf16_lossy(s)));
            if !matches {
                continue;
            }
            let (mut flags, mut problem) = (0, 0);
            let result = CM_Get_DevNode_Status(&mut flags, &mut problem, dev.DevInst, 0);
            if result == CR_NO_SUCH_DEVNODE {
                continue;
            }
            if result != CR_SUCCESS {
                return Err(io::Error::other(format!("读取手柄驱动状态失败 ({result})")));
            }
            found.push(device_status(flags, problem));
        }
        unreachable!()
    }
}

/// Current driver state. Reading it never changes the machine.
pub fn detect() -> io::Result<State> {
    device()
}

/// Windows memory integrity (HVCI) blocks some kernel drivers. ViGEmBus is a known offender, so the
/// host warns instead of pretending the driver is risk free.
pub fn memory_integrity() -> bool {
    let key = wide(
        r"SYSTEM\CurrentControlSet\Control\DeviceGuard\Scenarios\HypervisorEnforcedCodeIntegrity",
    );
    let value = wide("Enabled");
    unsafe {
        let mut data = 0u32;
        let mut size = size_of::<u32>() as u32;
        RegGetValueW(
            HKEY_LOCAL_MACHINE,
            key.as_ptr(),
            value.as_ptr(),
            RRF_RT_REG_DWORD,
            ptr::null_mut(),
            (&mut data as *mut u32).cast(),
            &mut size,
        ) == 0
            && data == 1
    }
}

fn verified(path: &Path) -> bool {
    let Ok(mut file) = fs::File::open(path) else {
        return false;
    };
    if !matches!(file.metadata().map(|m| m.len()), Ok(len) if len == INSTALLER_SIZE) {
        return false;
    }
    let mut hasher = Sha256::new();
    io::copy(&mut file, &mut hasher).is_ok()
        && format!("{:x}", hasher.finalize()) == INSTALLER_SHA256
}

/// Download the pinned installer into the host state directory, reusing an already verified copy.
fn download(directory: &Path) -> Result<PathBuf, String> {
    let dir = directory.join("gamepad");
    fs::create_dir_all(&dir).map_err(|e| format!("无法创建手柄驱动目录：{e}"))?;
    let target = dir.join(INSTALLER_NAME);
    if verified(&target) {
        return Ok(target);
    }
    let mut random = [0u8; 16];
    getrandom::fill(&mut random).map_err(|e| format!("无法准备下载：{e}"))?;
    let temp = dir.join(format!("installer-{:032x}.tmp", u128::from_le_bytes(random)));
    let result = (|| -> io::Result<()> {
        let mut file = fs::File::create_new(&temp)?;
        let count = crate::host_update::fetch(INSTALLER_URL, INSTALLER_SIZE, &mut file)?;
        drop(file);
        if count != INSTALLER_SIZE || !verified(&temp) {
            return Err(io::Error::other("下载不完整或 SHA-256 校验失败"));
        }
        fs::rename(&temp, &target)
    })();
    if result.is_err() {
        let _ = fs::remove_file(&temp);
    }
    result.map_err(|e| format!("{e}。已取消安装，请检查网络或 Windows 代理设置后重试。"))?;
    Ok(target)
}

/// Exit codes the elevated script uses for its own failures, so they cannot be mistaken for the
/// installer's own exit code.
const PROTECTED_VERIFY_FAILED: u32 = 57005;
const PROTECTED_SCRIPT_FAILED: u32 = 57006;

/// Where the installer is verified and started from. Only SYSTEM and administrators may write
/// here, so nothing can replace the file between the check and the elevated run.
fn protected_dir() -> PathBuf {
    env::var_os("ProgramData")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from(r"C:\ProgramData"))
        .join("FlashLink")
        .join("gamepad")
}

/// A PowerShell single-quoted literal.
fn ps_quote(value: &str) -> String {
    format!("'{}'", value.replace('\'', "''"))
}

/// Copies the downloaded installer into an administrator-only directory, verifies it there and
/// runs it from there. Everything the elevated script needs is baked into the script itself.
const INSTALL_SCRIPT: &str = r#"
$ErrorActionPreference = 'Stop'
try {
    $source = <SOURCE>
    $target = <TARGET>
    $log = <LOG>
    $hash = <HASH>
    $size = <SIZE>
    $arguments = <ARGUMENTS> + ' "' + $log + '"'

    $dir = Split-Path -Parent $target
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    if (((Get-Item -LiteralPath $dir -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        exit <SCRIPT_FAILED>
    }
    & icacls.exe $dir /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-32-545:(OI)(CI)RX' | Out-Null
    if ($LASTEXITCODE -ne 0) { exit <SCRIPT_FAILED> }

    Copy-Item -LiteralPath $source -Destination $target -Force
    $item = Get-Item -LiteralPath $target -Force
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { exit <VERIFY_FAILED> }
    if ($item.Length -ne $size) { exit <VERIFY_FAILED> }
    if ((Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash.ToLowerInvariant() -ne $hash) {
        Remove-Item -LiteralPath $target -Force -ErrorAction SilentlyContinue
        exit <VERIFY_FAILED>
    }

    $process = Start-Process -FilePath $target -ArgumentList $arguments -Wait -PassThru
    Remove-Item -LiteralPath $target -Force -ErrorAction SilentlyContinue
    exit $process.ExitCode
}
catch {
    exit <SCRIPT_FAILED>
}
"#;

fn install_script(installer: &Path, log: &Path) -> String {
    let target = protected_dir().join(INSTALLER_NAME);
    INSTALL_SCRIPT
        .replace("<SOURCE>", &ps_quote(&installer.to_string_lossy()))
        .replace("<TARGET>", &ps_quote(&target.to_string_lossy()))
        .replace("<LOG>", &ps_quote(&log.to_string_lossy()))
        .replace("<HASH>", &ps_quote(INSTALLER_SHA256))
        .replace("<SIZE>", &INSTALLER_SIZE.to_string())
        .replace("<ARGUMENTS>", &ps_quote(INSTALLER_ARGUMENTS))
        .replace("<VERIFY_FAILED>", &PROTECTED_VERIFY_FAILED.to_string())
        .replace("<SCRIPT_FAILED>", &PROTECTED_SCRIPT_FAILED.to_string())
}

/// Verify the installer inside an administrator-only directory and run it elevated from there.
/// Returns the installer's exit code, or one of the script's own failure codes.
fn launch(installer: &Path, log: &Path, window: HWND) -> io::Result<u32> {
    let encoded = STANDARD.encode(
        install_script(installer, log)
            .encode_utf16()
            .flat_map(u16::to_le_bytes)
            .collect::<Vec<_>>(),
    );
    let shell = env::var_os("SystemRoot")
        .map(PathBuf::from)
        .ok_or_else(|| io::Error::other("找不到 Windows 系统目录"))?
        .join("System32")
        .join("WindowsPowerShell/v1.0/powershell.exe");
    let file: Vec<u16> = shell.as_os_str().encode_wide().chain([0]).collect();
    let verb = wide("runas");
    let parameter = wide(&format!(
        "-NoProfile -NonInteractive -WindowStyle Hidden -EncodedCommand {encoded}"
    ));
    let mut info = SHELLEXECUTEINFOW {
        cbSize: size_of::<SHELLEXECUTEINFOW>() as _,
        fMask: SEE_MASK_NOCLOSEPROCESS | SEE_MASK_NOASYNC | SEE_MASK_FLAG_NO_UI,
        hwnd: window,
        lpVerb: verb.as_ptr(),
        lpFile: file.as_ptr(),
        lpParameters: parameter.as_ptr(),
        nShow: SW_SHOWNORMAL,
        ..Default::default()
    };
    unsafe {
        let hr = CoInitializeEx(
            ptr::null(),
            (COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE) as _,
        );
        if hr < 0 {
            return Err(io::Error::other(format!(
                "无法初始化 Windows 授权窗口 (0x{:08X})",
                hr as u32
            )));
        }
        let result = ShellExecuteExW(&mut info);
        let error = io::Error::last_os_error();
        CoUninitialize();
        if result == 0 {
            return Err(error);
        }
        if info.hProcess.is_null() {
            return Err(io::Error::other("无法获取手柄驱动安装进程"));
        }
        let process = OwnedHandle::from_raw_handle(info.hProcess);
        let mut code = 0;
        if WaitForSingleObject(process.as_raw_handle(), INFINITE) != WAIT_OBJECT_0
            || GetExitCodeProcess(process.as_raw_handle(), &mut code) == 0
        {
            return Err(io::Error::last_os_error());
        }
        Ok(code)
    }
}

/// Turn the installer's exit code and the resulting driver state into the host's answer. Only a
/// running device counts as success; a reboot request is reported as such instead of as a failure.
fn outcome(code: u32, state: State) -> Result<State, String> {
    match state {
        State::Ready => Ok(State::Ready),
        State::RestartRequired => Ok(State::RestartRequired),
        _ if code == ERROR_SUCCESS_REBOOT_REQUIRED => Ok(State::RestartRequired),
        State::Missing => Err(format!(
            "安装程序已结束（退出码 {code}），但未检测到虚拟手柄驱动。"
        )),
        State::Starting => Err(format!(
            "安装程序已结束（退出码 {code}），虚拟手柄驱动仍在启动，请稍后重试。"
        )),
        State::Problem(problem) => Err(format!(
            "安装程序已结束（退出码 {code}），虚拟手柄驱动状态异常（问题代码 {problem}）。"
        )),
    }
}

/// Install the pinned driver on explicit user request and report what Windows ended up with.
pub fn install(directory: &Path, window: HWND) -> Result<State, String> {
    if detect().map_err(|e| format!("无法检查虚拟手柄驱动：{e}"))? == State::Ready {
        return Ok(State::Ready);
    }
    let installer = download(directory)?;
    let log = protected_dir().join("install.log");
    let code = launch(&installer, &log, window).map_err(|e| {
        if e.raw_os_error() == Some(ERROR_CANCELLED as i32) {
            "已取消管理员授权，未安装虚拟手柄驱动。".to_owned()
        } else {
            format!("无法启动手柄驱动安装程序：{e}")
        }
    })?;
    if code == PROTECTED_VERIFY_FAILED {
        return Err(format!(
            "安装包在受保护目录中未通过校验，已取消安装。日志：{}",
            log.display()
        ));
    }
    if code == PROTECTED_SCRIPT_FAILED {
        return Err(format!(
            "无法在受保护目录中准备手柄驱动安装程序。日志：{}",
            log.display()
        ));
    }
    // The bus device can take a moment to start after the installer returns.
    let deadline = Instant::now() + STARTUP_GRACE;
    loop {
        let state = detect().unwrap_or(State::Missing);
        if state != State::Starting || Instant::now() >= deadline {
            return outcome(code, state)
                .map_err(|error| format!("{error}日志：{}", log.display()));
        }
        thread::sleep(Duration::from_millis(250));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_running_device_is_the_only_ready_state() {
        assert_eq!(device_status(DN_STARTED, 0), State::Ready);
        assert_eq!(device_status(0, 0), State::Starting);
        assert_eq!(
            device_status(DN_STARTED | DN_HAS_PROBLEM, CM_PROB_NEED_RESTART),
            State::RestartRequired
        );
        assert_eq!(
            device_status(DN_STARTED | DN_HAS_PROBLEM, CM_PROB_DISABLED),
            State::Problem(CM_PROB_DISABLED)
        );
        // A stale problem code must not mask a device that started cleanly.
        assert_eq!(device_status(DN_STARTED, CM_PROB_DISABLED), State::Ready);
    }

    #[test]
    fn hardware_ids_match_every_vigembus_release() {
        assert!(is_vigem_id(r"Nefarius\ViGEmBus\Gen1"));
        assert!(is_vigem_id(r"Root\ViGEmBus"));
        assert!(is_vigem_id("nefarius\\vigembus\\gen1"));
        assert!(!is_vigem_id(r"Root\MttVDD"));
        assert!(!is_vigem_id(r"USB\VID_045E&PID_028E"));
        assert!(!is_vigem_id(""));
    }

    #[test]
    fn a_running_node_wins_over_stale_ones() {
        assert_eq!(combine([State::Problem(43), State::Ready]), State::Ready);
        assert_eq!(
            combine([State::Starting, State::RestartRequired]),
            State::RestartRequired
        );
        assert_eq!(
            combine([State::Missing, State::Problem(22)]),
            State::Problem(22)
        );
        assert_eq!(combine([]), State::Missing);
    }

    #[test]
    fn only_a_running_driver_or_a_reboot_request_counts_as_installed() {
        assert_eq!(outcome(0, State::Ready), Ok(State::Ready));
        assert_eq!(outcome(3010, State::Missing), Ok(State::RestartRequired));
        assert_eq!(
            outcome(3010, State::RestartRequired),
            Ok(State::RestartRequired)
        );
        for state in [State::Missing, State::Starting, State::Problem(43)] {
            let error = outcome(1, state).unwrap_err();
            assert!(error.contains("退出码 1"), "{error}");
        }
    }

    #[test]
    fn the_pinned_installer_is_a_github_release_with_a_full_digest() {
        assert_eq!(INSTALLER_SHA256.len(), 64);
        assert!(INSTALLER_SHA256
            .bytes()
            .all(|c| c.is_ascii_digit() || (b'a'..=b'f').contains(&c)));
        assert!(INSTALLER_URL.starts_with(
            "https://github.com/nefarius/ViGEmBus/releases/download/v1.22.0/ViGEmBus_1.22.0_"
        ));
        assert!(INSTALLER_URL.ends_with(INSTALLER_NAME));
        assert!(INSTALLER_SIZE > 1_000_000);
    }

    /// Read-only smoke test: reports what this machine actually has, without asserting a state.
    #[test]
    fn detection_answers_on_this_machine() {
        let state = detect().expect("enumerate devices");
        println!(
            "ViGEmBus: {state:?}, memory integrity: {}",
            memory_integrity()
        );
    }

    #[test]
    fn the_elevated_script_runs_the_verified_copy_in_an_administrator_only_directory() {
        // The file that gets elevated must be the copy inside the hardened directory, never the
        // user-writable download.
        assert!(INSTALL_SCRIPT.contains("Start-Process -FilePath $target"));
        assert!(!INSTALL_SCRIPT.contains("Start-Process -FilePath $source"));
        assert!(INSTALL_SCRIPT.contains("/inheritance:r"));
        assert!(INSTALL_SCRIPT.contains("*S-1-5-32-544:(OI)(CI)F"));
        assert!(INSTALL_SCRIPT.contains("Get-FileHash"));
        assert!(INSTALL_SCRIPT.contains("ReparsePoint"));
        assert!(INSTALL_SCRIPT.contains("exit <VERIFY_FAILED>"));
    }

    #[test]
    fn every_placeholder_is_substituted_before_the_script_is_elevated() {
        let script = install_script(
            Path::new(r"C:\state\gamepad\ViGEmBus_1.22.0_x64_x86_arm64.exe"),
            Path::new(r"C:\ProgramData\FlashLink\gamepad\install.log"),
        );
        for placeholder in [
            "<SOURCE>",
            "<TARGET>",
            "<LOG>",
            "<HASH>",
            "<SIZE>",
            "<ARGUMENTS>",
            "<VERIFY_FAILED>",
            "<SCRIPT_FAILED>",
        ] {
            assert!(!script.contains(placeholder), "{placeholder}");
        }
        assert!(script.contains(INSTALLER_SHA256));
        assert!(script.contains(&INSTALLER_SIZE.to_string()));
        assert!(script.contains(r"'C:\ProgramData\FlashLink\gamepad\ViGEmBus_1.22.0_x64_x86_arm64.exe'"));
        assert!(script.contains(&PROTECTED_VERIFY_FAILED.to_string()));
        assert_eq!(ps_quote("it's"), "'it''s'");
    }
}
