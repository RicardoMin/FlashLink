//! POSIX child-process lifecycle guard (replaces Windows Job Objects on macOS).
#[cfg(unix)]
use flashlink_host_core::wan::BridgeSpawner;
#[cfg(unix)]
use std::io;
#[cfg(unix)]
use std::os::unix::process::CommandExt;
#[cfg(unix)]
use std::process::{Child, Command};
#[cfg(unix)]
use std::time::{Duration, Instant};

#[cfg(unix)]
pub struct ProcessGuard {
    pgid: libc::pid_t,
}

#[cfg(unix)]
impl ProcessGuard {
    /// Spawn `command` in its own POSIX process group so dropping the guard terminates both
    /// the child and any helper processes it spawned.
    pub fn spawn(command: &mut Command) -> io::Result<(Child, Self)> {
        // SAFETY: `setpgid(0, 0)` is async-signal-safe and runs between fork and exec.
        unsafe {
            command.pre_exec(|| {
                if libc::setpgid(0, 0) != 0 {
                    return Err(io::Error::last_os_error());
                }
                Ok(())
            });
        }
        let child = command.spawn()?;
        let pgid = child.id() as libc::pid_t;
        Ok((child, Self { pgid }))
    }

    /// Request graceful termination via SIGTERM, then force-kill the process group if needed.
    pub fn terminate_child(child: &mut Child, pgid: libc::pid_t, grace: Duration) {
        if child.try_wait().ok().flatten().is_some() {
            return;
        }
        unsafe {
            let _ = libc::kill(-pgid, libc::SIGTERM);
        }
        let deadline = Instant::now() + grace;
        while Instant::now() < deadline {
            if child.try_wait().ok().flatten().is_some() {
                return;
            }
            std::thread::sleep(Duration::from_millis(25));
        }
        unsafe {
            let _ = libc::kill(-pgid, libc::SIGKILL);
        }
        let _ = child.kill();
        let _ = child.wait();
    }

    pub fn pgid(&self) -> libc::pid_t {
        self.pgid
    }
}

#[cfg(unix)]
impl Drop for ProcessGuard {
    fn drop(&mut self) {
        if self.pgid > 0 {
            unsafe {
                let _ = libc::kill(-self.pgid, libc::SIGTERM);
            }
        }
    }
}

#[cfg(unix)]
pub struct MacBridgeSpawner;

#[cfg(unix)]
impl BridgeSpawner for MacBridgeSpawner {
    fn spawn(&self, command: &mut Command) -> io::Result<(Child, Box<dyn Send>)> {
        let (child, guard) = ProcessGuard::spawn(command)?;
        Ok((child, Box::new(guard)))
    }
}

#[cfg(all(unix, test))]
mod tests {
    use super::*;

    #[test]
    fn spawns_and_terminates_isolated_process_group() {
        let mut cmd = Command::new("/bin/sleep");
        cmd.arg("30");
        let (mut child, guard) = ProcessGuard::spawn(&mut cmd).unwrap();
        let pgid = guard.pgid();
        assert_eq!(pgid, child.id() as libc::pid_t);
        ProcessGuard::terminate_child(&mut child, pgid, Duration::from_millis(200));
        assert!(child.try_wait().unwrap().is_some());
    }
}
