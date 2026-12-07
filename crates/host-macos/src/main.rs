//! FlashLink macOS 14.2+ host executable.
mod audio;
mod engine;
mod native;
mod process_guard;
mod service;
mod ui_bridge;

use flashlink_host_core::profile::{parse_args, Options};
use std::ffi::OsString;
use std::process::ExitCode;

const HELP: &str = "flashlink-host-macos [OPTIONS]

启动 FlashLink macOS 14.2+ 被控端，允许同一局域网或跨网 P2P 的手机/平板连接这台 Mac。

OPTIONS:
  --sunshine PATH        手动指定兼容的串流引擎（FlashLinkStream 或 sunshine）
  --state-dir DIR        指定 FlashLink 配对和日志目录（默认 ~/Library/Application Support/FlashLink/Host）
  --port PORT            首选串流基准端口（默认 47989）
  --check-permissions    仅检查 macOS 系统版本和 TCC 权限状态并退出
  --request-permissions  触发 macOS 屏幕录制与辅助功能权限提示并退出
  --ui-bridge            以本机 NDJSON 桥接模式运行（供 Flutter 控制面板连接）
  -h, --help             显示此帮助信息";

#[derive(Clone, Debug, Default, PartialEq, Eq)]
struct Cli {
    options: Options,
    check_permissions: bool,
    request_permissions: bool,
    ui_bridge: bool,
}

fn parse_cli(args: impl IntoIterator<Item = OsString>) -> Result<Option<Cli>, String> {
    let mut cli = Cli::default();
    let mut core_args = Vec::new();
    for arg in args {
        match arg.to_str() {
            Some("-h" | "--help") => return Ok(None),
            Some("--check-permissions") => cli.check_permissions = true,
            Some("--request-permissions") => cli.request_permissions = true,
            Some("--ui-bridge") => cli.ui_bridge = true,
            _ => core_args.push(arg),
        }
    }
    cli.options = match parse_args(core_args)? {
        Some(opts) => opts,
        None => return Ok(None),
    };
    Ok(Some(cli))
}

#[cfg(target_os = "macos")]
fn run_interactive(options: Options) -> Result<(), String> {
    use service::{Action, DesktopState, Event};
    use std::io::{self, BufRead, Write};
    use std::sync::mpsc;
    use std::thread;
    use std::time::Duration;

    let (event_tx, event_rx) = mpsc::channel();
    let (action_tx, action_rx) = mpsc::channel();
    let worker = thread::Builder::new()
        .name("FlashLink macOS service".into())
        .spawn(move || {
            if let Err(err) = service::serve(&options, &event_tx, &action_rx) {
                let _ = event_tx.send(Event::Failed(err));
            }
        })
        .map_err(|e| e.to_string())?;

    let (stdin_tx, stdin_rx) = mpsc::channel::<String>();
    thread::Builder::new()
        .name("FlashLink CLI input".into())
        .spawn(move || {
            let stdin = io::stdin();
            for line in stdin.lock().lines().map_while(Result::ok) {
                if stdin_tx.send(line).is_err() {
                    break;
                }
            }
        })
        .ok();

    println!("FlashLink macOS Host (Phase 1) 已启动。输入 `d` 查看已配对设备，`q` 退出。");
    let mut pending_id: Option<String> = None;

    loop {
        match event_rx.recv_timeout(Duration::from_millis(100)) {
            Ok(Event::Status(msg)) => println!("[状态] {msg}"),
            Ok(Event::Online { base, address, exe }) => {
                println!("[就绪] 局域网地址: {address} | 基准端口: {base} | 引擎: {}", exe.display());
                println!("       使用 FlashLink Android 端即可自动发现此 Mac 并配对连接。");
            }
            Ok(Event::Wan(status)) => {
                println!(
                    "[跨网] 注册={:?} 已连接={} 连接中={} 中继={} 映射={:?}",
                    status.registration,
                    status.connected,
                    status.connecting,
                    status.relayed,
                    status.mapping
                );
            }
            Ok(Event::Paused(DesktopState::Locked)) => {
                println!("[暂停] Mac 屏幕已锁定，解锁后自动恢复串流与发现。");
            }
            Ok(Event::Ask {
                id,
                name,
                address,
                code,
            }) => {
                pending_id = Some(id);
                println!("\n================ 配对请求 ================");
                println!("设备名称: {name}");
                println!("来源地址: {address}");
                println!("确认码  : {code}");
                print!("核对两端确认码一致后输入 `y` 允许，`n` 拒绝 > ");
                let _ = io::stdout().flush();
            }
            Ok(Event::Dismiss) => {
                pending_id = None;
            }
            Ok(Event::Devices(Ok(devices))) => {
                if devices.is_empty() {
                    println!("[设备] 暂无已配对设备。");
                } else {
                    println!("[设备] 已配对设备列表:");
                    for d in devices {
                        println!(
                            "  - {} [{}] ({})",
                            d.name,
                            d.uuid,
                            if d.enabled { "已启用" } else { "已禁用" }
                        );
                    }
                }
            }
            Ok(Event::Devices(Err(err))) => eprintln!("[设备] 读取失败: {err}"),
            Ok(Event::Failed(err)) => {
                eprintln!("[错误] {err}");
                break;
            }
            Err(mpsc::RecvTimeoutError::Disconnected) => break,
            Err(mpsc::RecvTimeoutError::Timeout) => {}
        }

        while let Ok(line) = stdin_rx.try_recv() {
            let trimmed = line.trim();
            if trimmed.eq_ignore_ascii_case("q") || trimmed.eq_ignore_ascii_case("quit") {
                let _ = action_tx.send(Action::Stop);
                let _ = worker.join();
                return Ok(());
            }
            if trimmed.eq_ignore_ascii_case("d") || trimmed.eq_ignore_ascii_case("devices") {
                let _ = action_tx.send(Action::ListDevices);
                continue;
            }
            if let Some(uuid) = trimmed.strip_prefix("revoke ").or_else(|| trimmed.strip_prefix("r ")) {
                let _ = action_tx.send(Action::Revoke(uuid.trim().to_owned()));
                continue;
            }
            if let Some(id) = pending_id.take() {
                let allow = trimmed.eq_ignore_ascii_case("y") || trimmed.eq_ignore_ascii_case("yes");
                let _ = action_tx.send(Action::Answer(id, allow));
            }
        }
    }

    let _ = action_tx.send(Action::Stop);
    let _ = worker.join();
    Ok(())
}

fn main() -> ExitCode {
    let cli = match parse_cli(std::env::args_os().skip(1)) {
        Ok(Some(cli)) => cli,
        Ok(None) => {
            println!("{HELP}");
            return ExitCode::SUCCESS;
        }
        Err(error) => {
            eprintln!("{error}");
            return ExitCode::FAILURE;
        }
    };

    #[cfg(target_os = "macos")]
    {
        if cli.check_permissions || cli.request_permissions {
            match native::ensure_supported_os() {
                Ok(version) => println!("macOS 版本: {version} (符合 >= 14.2 要求)"),
                Err(err) => {
                    eprintln!("{err}");
                    return ExitCode::FAILURE;
                }
            }
            let perms = if cli.request_permissions {
                native::request_permissions()
            } else {
                native::permissions()
            };
            println!(
                "屏幕录制 (Screen Recording): {}",
                if perms.screen_recording { "已授权" } else { "未授权" }
            );
            println!(
                "辅助功能 (Accessibility)   : {}",
                if perms.accessibility { "已授权" } else { "未授权" }
            );
            return if perms.all_granted() {
                ExitCode::SUCCESS
            } else {
                ExitCode::from(2)
            };
        }
        let use_bridge =
            cli.ui_bridge || std::env::var_os(flashlink_host_core::ui_protocol::ENV_FRONTEND).is_some();
        let result = if use_bridge {
            ui_bridge::run(cli.options)
        } else {
            run_interactive(cli.options)
        };
        match result {
            Ok(()) => ExitCode::SUCCESS,
            Err(error) => {
                eprintln!("FlashLink macOS 被控端启动失败：{error}");
                ExitCode::FAILURE
            }
        }
    }

    #[cfg(not(target_os = "macos"))]
    {
        let _ = cli;
        eprintln!("请在 macOS 14.2 或更高版本的 Mac 上运行 flashlink-host-macos。");
        ExitCode::FAILURE
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_macos_flags_alongside_core_options() {
        let cli = parse_cli(
            [
                "--sunshine",
                "/opt/homebrew/bin/sunshine",
                "--port",
                "49000",
                "--ui-bridge",
            ]
            .map(OsString::from),
        )
        .unwrap()
        .unwrap();
        assert_eq!(cli.options.port, Some(49000));
        assert!(cli.ui_bridge);
        assert!(!cli.check_permissions);
    }
}
