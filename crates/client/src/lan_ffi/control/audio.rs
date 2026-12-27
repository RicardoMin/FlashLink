// SPDX-License-Identifier: GPL-3.0-only
//! Match host-core's audio_wire. A stream owns one monotonically ordered
//! session. No caller can send commands for the preceding player.
use super::*;
use std::sync::{
    atomic::{AtomicU64, Ordering},
    Mutex,
};
use std::time::{SystemTime, UNIX_EPOCH};

#[derive(Deserialize, Clone, Copy, PartialEq)]
#[serde(rename_all = "lowercase")]
enum Route {
    Controller,
    Host,
    Both,
}

#[derive(Deserialize, Clone, Copy)]
#[serde(rename_all = "lowercase")]
enum After {
    Sync,
    Mute,
}

#[derive(Deserialize, Clone, Copy)]
#[serde(deny_unknown_fields)]
pub(in crate::lan_ffi) struct Sample {
    route: Route,
    after: After,
    volume: u8,
    muted: bool,
}

impl Sample {
    pub(in crate::lan_ffi) fn valid(&self) -> bool {
        self.volume <= 100
    }

    fn report(self, id: u64, sequence: u64, phase: &str) -> String {
        let route = match self.route {
            Route::Both => "both",
            Route::Host => "host",
            Route::Controller => "controller",
        };
        let after = match self.after {
            After::Sync => "sync",
            After::Mute => "mute",
        };
        format!(
            "FLASHLINK_STREAM/2 {id} {sequence} {phase} {route} {after} {} {}\n",
            self.volume,
            u8::from(self.muted)
        )
    }
}

fn next_id() -> u64 {
    static LAST: AtomicU64 = AtomicU64::new(0);
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64;
    let mut previous = LAST.load(Ordering::Relaxed);
    loop {
        let next = now.max(previous + 1);
        match LAST.compare_exchange_weak(previous, next, Ordering::Relaxed, Ordering::Relaxed) {
            Ok(_) => return next,
            Err(used) => previous = used,
        }
    }
}

pub(in crate::lan_ffi) struct Lease {
    id: u64,
    sequence: Mutex<Option<u64>>,
    // Retained only until mute preparation has been promoted or cancelled.
    prepared: Mutex<Option<Cancel>>,
}

pub(in crate::lan_ffi) struct Cancel {
    address: SocketAddr,
    tls: Arc<rustls::ClientConfig>,
    command: String,
}

impl Cancel {
    pub(in crate::lan_ffi) fn send(self) {
        let _ = request(self.address, self.tls, &self.command, &|| false);
    }
}

impl Lease {
    pub(super) fn report(&self, phase: &str, sample: Sample) -> Result<String, i32> {
        // A cancelled heartbeat can still be queued when the player leaves.
        // Seal the sequence before issuing the last report.
        let mut sequence = self.sequence.lock().map_err(|_| CANCELLED)?;
        let number = sequence.take().ok_or(CANCELLED)?;
        if phase == "live" {
            *sequence = number.checked_add(1);
        }
        Ok(sample.report(self.id, number, phase))
    }

    #[cfg(feature = "apple-wan")]
    pub(in crate::lan_ffi) fn needs_cancel(&self) -> bool {
        self.prepared.lock().is_ok_and(|p| p.is_some())
    }

    pub(super) fn confirmed(&self) {
        if let Ok(mut prepared) = self.prepared.lock() {
            prepared.take();
        }
    }

    pub(in crate::lan_ffi) fn take_cancel(self) -> Option<Cancel> {
        self.prepared.into_inner().ok().flatten()
    }
}

fn request(
    address: SocketAddr,
    tls: Arc<rustls::ClientConfig>,
    command: &str,
    cancelled: &dyn Fn() -> bool,
) -> Result<Value, i32> {
    let conn = exchange(address, pinned(tls)?, Reply::Audio, command, cancelled)?;
    read_reply(Reply::Audio, conn)
}

fn send(
    pending: &PendingLaunch,
    address: SocketAddr,
    tls: &Arc<rustls::ClientConfig>,
    command: &str,
) -> Result<Value, i32> {
    let cancelled = || pending.check().is_err();
    let mut result = request(address, tls.clone(), command, &cancelled);
    if matches!(result, Err(NETWORK)) && !cancelled() {
        result = request(address, tls.clone(), command, &cancelled);
    }
    result.map_err(|e| match e {
        IDENTITY | REVOKED | CANCELLED => e,
        _ => AUDIO_UNAVAILABLE,
    })
}

/// An explicit NO from an old host permits GameStream audio compatibility.
/// A missing reply must never silently turn on the PC speakers.
pub(in crate::lan_ffi) fn capability(
    pending: &PendingLaunch,
    client: &ClientIdentity,
    certificate: &[u8],
    address: SocketAddr,
) -> Result<u8, i32> {
    let tls = client
        .tls_config_pinned(certificate.to_vec(), true)
        .map_err(|_| IDENTITY)?;
    for (version, command) in [
        (2, "FLASHLINK_AUDIO_CAPS/2\n"),
        (1, "FLASHLINK_AUDIO_CAPS/1\n"),
    ] {
        match send(pending, address, &tls, command)?["status"].as_str() {
            Some("ok") => return Ok(version),
            Some("legacy") => continue,
            Some("in_use") => return Err(AUDIO_IN_USE),
            _ => return Err(AUDIO_UNAVAILABLE),
        }
    }
    Ok(0)
}

pub(in crate::lan_ffi) fn negotiate(
    pending: &PendingLaunch,
    client: &ClientIdentity,
    certificate: &[u8],
    address: SocketAddr,
    sample: Sample,
    verified: Option<u8>,
) -> Result<u8, i32> {
    let capability = match verified {
        Some(value) => value,
        None => capability(pending, client, certificate, address)?,
    };
    if capability == 0 {
        return Ok(0);
    }
    let id = next_id();
    let preflight = capability == 2 && sample.route == Route::Controller;
    // A cancelled TLS request might already have muted the PC. Even if
    // the reply is lost, retain a scoped rollback until a live heartbeat.
    let tls = client
        .tls_config_pinned(certificate.to_vec(), true)
        .map_err(|_| IDENTITY)?;
    let cancel = preflight.then(|| Cancel {
        address,
        tls: tls.clone(),
        command: sample.report(id, u64::MAX, "cancel"),
    });
    pending
        .audio
        .set(Lease {
            id,
            sequence: Mutex::new(Some(2)),
            prepared: Mutex::new(cancel),
        })
        .map_err(|_| BUSY)?;
    if preflight {
        match send(pending, address, &tls, &sample.report(id, 1, "prepare"))?["status"].as_str() {
            Some("ok") => (),
            Some("in_use") => return Err(AUDIO_IN_USE),
            _ => return Err(AUDIO_UNAVAILABLE),
        }
    }
    Ok(capability)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn audio_reports_are_ordered_and_bounded() {
        let sample: Sample = serde_json::from_value(
            json!({"route":"controller","after":"mute","volume":43,"muted":false}),
        )
        .unwrap();
        assert_eq!(
            sample.report(11, 2, "live"),
            "FLASHLINK_STREAM/2 11 2 live controller mute 43 0\n"
        );
        let first = next_id();
        assert!(next_id() > first);
        assert!(!Sample {
            volume: 101,
            ..sample
        }
        .valid());
        assert_eq!(
            read_reply(Reply::Audio, &b"AUDIO_ROUTE_IN_USE\n"[..]),
            Ok(json!({"status":"in_use"}))
        );
    }
}
