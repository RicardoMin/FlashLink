use flashlink_wan_signaling::{lower_hex, unix_time};
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::Instant;

const MAX_LOG_SIZE: u64 = 64 * 1024;
static LOG_LOCK: Mutex<()> = Mutex::new(());

#[derive(Clone)]
pub(super) struct Trace {
    path: PathBuf,
    id: String,
    started: Instant,
}

impl Trace {
    pub(super) fn new(dir: &Path, session: &str) -> Option<Self> {
        lower_hex(session, 32).then(|| Self {
            path: dir.join("wan-diagnostics.log"),
            id: session[..12].into(),
            started: Instant::now(),
        })
    }

    pub(super) fn record(&self, event: &str) {
        // Measure from local offer verification, not from a remote wall clock.
        let elapsed = self.started.elapsed().as_millis();
        let Ok(_lock) = LOG_LOCK.lock() else { return };
        let line = format!(
            "wan_trace unix={} elapsed_ms={elapsed} id={} event={}\n",
            unix_time(),
            self.id,
            event
        );
        if fs::metadata(&self.path).is_ok_and(|m| m.len() + line.len() as u64 > MAX_LOG_SIZE)
            && fs::rename(&self.path, self.path.with_extension("log.1")).is_err()
        {
            return;
        }
        if let Ok(mut file) = OpenOptions::new()
            .create(true)
            .append(true)
            .open(&self.path)
        {
            let _ = file.write_all(line.as_bytes());
        }
    }
}

#[cfg(test)]
#[test]
fn refuse_malformed_diagnostic_ids() {
    assert!(Trace::new(Path::new("."), &"0".repeat(64)).is_none());
    assert!(Trace::new(Path::new("."), &"a".repeat(32)).is_some());
}
