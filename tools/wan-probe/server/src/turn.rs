// SPDX-License-Identifier: GPL-3.0-only
use base64::{engine::general_purpose::STANDARD, Engine};
use ring::hmac;
use serde_json::{json, Value};
use std::{
    collections::{BTreeSet, HashMap},
    fs,
    net::IpAddr,
    path::PathBuf,
};

const MAX_SOURCES: usize = 4096;
const HOSTS_PER_SOURCE: usize = 8;

pub fn source_network(ip: IpAddr) -> IpAddr {
    match ip.to_canonical() {
        IpAddr::V6(v6) => IpAddr::V6((u128::from(v6) & (u128::MAX << 64)).into()),
        v4 => v4,
    }
}

#[derive(Default)]
pub struct Options {
    pub host: Option<String>,
    pub secret_file: Option<PathBuf>,
    pub hosts_file: Option<PathBuf>,
    pub port: Option<u16>,
    pub relay_only: bool,
}

pub struct Issuer {
    host: String,
    port: u16,
    key: hmac::Key,
    hosts: Option<BTreeSet<String>>,
    relay_only: bool,
    granted: HashMap<IpAddr, HashMap<String, u64>>,
}

impl Options {
    pub fn load(self) -> Result<Option<Issuer>, super::Error> {
        if self.host.is_none()
            && self.secret_file.is_none()
            && self.hosts_file.is_none()
            && self.port.is_none()
            && !self.relay_only
        {
            return Ok(None);
        }
        let host = self.host.ok_or("--turn-host required")?;
        if host.is_empty()
            || host.len() > 253
            || !host
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b".-:".contains(&b))
        {
            return Err("invalid TURN hostname or IP".into());
        }
        let port = self.port.unwrap_or(3478);
        if port == 0 {
            return Err("invalid TURN port".into());
        }
        let secret = fs::read_to_string(self.secret_file.ok_or("--turn-secret-file required")?)?;
        let secret = secret.trim();
        if secret.len() < 32 || secret.len() > 256 || !secret.bytes().all(|b| b.is_ascii_graphic())
        {
            return Err("supply a random 32-256 character TURN secret".into());
        }
        let hosts = match self.hosts_file {
            Some(path) => {
                let mut allowed = BTreeSet::new();
                for id in fs::read_to_string(path)?
                    .lines()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    if !crate::rooms::lower_hex(id, 64) {
                        return Err("invalid allowed host fingerprint".into());
                    }
                    allowed.insert(id.to_owned());
                }
                Some(allowed)
            }
            None => None,
        };
        Ok(Some(Issuer {
            host,
            port,
            key: hmac::Key::new(hmac::HMAC_SHA1_FOR_LEGACY_USE_ONLY, secret.as_bytes()),
            hosts,
            relay_only: self.relay_only,
            granted: HashMap::new(),
        }))
    }
}

impl Issuer {
    #[cfg(test)]
    pub(crate) fn for_test() -> Self {
        Self {
            host: "turn.example".into(),
            port: 3478,
            key: hmac::Key::new(
                hmac::HMAC_SHA1_FOR_LEGACY_USE_ONLY,
                b"0123456789abcdef0123456789abcdef",
            ),
            hosts: None,
            relay_only: false,
            granted: HashMap::new(),
        }
    }

    pub fn issue(&mut self, peer: IpAddr, host: &str, role: &str, now: u64) -> Option<Value> {
        if self
            .hosts
            .as_ref()
            .is_some_and(|hosts| !hosts.contains(host))
        {
            return None;
        }
        let source = source_network(peer);
        if self.granted.len() >= MAX_SOURCES && !self.granted.contains_key(&source) {
            self.granted
                .retain(|_, hosts| hosts.values().any(|until| *until > now));
            if self.granted.len() >= MAX_SOURCES {
                return None;
            }
        }
        let hosts = self.granted.entry(source).or_default();
        hosts.retain(|_, until| *until > now);
        if hosts.len() >= HOSTS_PER_SOURCE && !hosts.contains_key(host) {
            return None;
        }
        let expires = (now / 600 + 2) * 600;
        hosts.insert(host.to_owned(), expires);
        Some(self.credentials(host, role, now))
    }

    fn credentials(&self, host: &str, role: &str, now: u64) -> Value {
        // One quota identity per registered PC and role in this time bucket.
        // Repeating locate, rotating session nonces, or adding paired clients
        // does not create new coturn quota identities. Hide the certificate pin.
        let tag = hmac::sign(&self.key, format!("flashlink/{role}/{host}").as_bytes());
        let id: String = tag.as_ref()[..10]
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect();
        let expires = (now / 600 + 2) * 600;
        let username = format!("{expires}:{id}");
        let password = STANDARD.encode(hmac::sign(&self.key, username.as_bytes()).as_ref());
        json!({"host": self.host, "port": self.port, "username": username, "password": password,
               "relayOnly": self.relay_only})
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sybil_registrations_share_a_budget_per_source_network_and_grants_expire() {
        let mut issuer = Issuer::for_test();
        let a = "2001:db8::1".parse().unwrap();
        let b = "2001:db8::ffff".parse().unwrap();
        for n in 0..HOSTS_PER_SOURCE {
            assert!(issuer
                .issue(a, &format!("{n:064x}"), "client", 100)
                .is_some());
        }
        let extra = "f".repeat(64);
        assert!(issuer.issue(b, &extra, "client", 101).is_none());
        assert!(issuer
            .issue(b, &format!("{:064x}", 0), "client", 101)
            .is_some());
        assert!(issuer.issue(b, &extra, "client", 1200).is_some());
        issuer.hosts = Some(BTreeSet::new());
        assert!(issuer.issue(b, &extra, "client", 1201).is_none());
    }

    #[test]
    fn rest_credentials_match_coturn_and_use_stable_quota_identities() {
        let issuer = Issuer::for_test();
        let host = "a".repeat(64);
        let c = issuer.credentials(&host, "client", 100);
        assert_eq!(c["username"], "1200:487dae27ed277a886f65");
        assert_eq!(c["password"], "96iXp2yBGPh5T2hCzzWCZYUiKmg=");
        assert_eq!(
            c["username"],
            issuer.credentials(&host, "client", 599)["username"]
        );
        assert_ne!(
            c["username"],
            issuer.credentials(&host, "client", 600)["username"]
        );
        assert_ne!(
            c["username"],
            issuer.credentials(&host, "host", 100)["username"]
        );
    }
}
