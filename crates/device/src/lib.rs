//! Authenticated peer metadata. Only the platform and roles may outlive a session.
use serde::{Deserialize, Serialize};

pub const QUERY: &str = "FLASHLINK_CAPABILITIES/1 query\n";

#[derive(Debug, Default, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PrivacyState {
    Available,
    Unavailable,
    Unsupported,
    #[default]
    #[serde(other)]
    Unknown,
}

impl PrivacyState {
    fn is_unknown(&self) -> bool {
        *self == Self::Unknown
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Available => "available",
            Self::Unavailable => "unavailable",
            Self::Unsupported => "unsupported",
            Self::Unknown => "unknown",
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn availability_is_scoped_to_the_authenticated_link() {
        for peer in [
            DeviceInfo::windows(PrivacyState::Available, "none"),
            DeviceInfo::windows(PrivacyState::Unavailable, "heartbeat_required"),
            DeviceInfo::macos(),
        ] {
            assert_eq!(DeviceInfo::parse(&peer.response()), Some(peer.clone()));
            assert_eq!(peer.identity().privacy, PrivacyState::Unknown);
            assert!(peer.identity().reason.is_empty());
            assert_eq!(peer.identity().platform, peer.platform);
            assert_eq!(peer.identity().roles, peer.roles);
        }
    }

    #[test]
    fn older_peers_and_unrecognized_values_do_not_grant_availability() {
        for line in [
            "NO\n",
            "CAPABILITIES/2 windows host available none",
            "CAPABILITIES/1 windows host available none\nextra\n",
            "CAPABILITIES/1 windows host available none ignored",
            "CAPABILITIES/1 windows  available none",
            "CAPABILITIES/1",
        ] {
            assert_eq!(DeviceInfo::parse(line), None);
        }
        for suffix in [
            "host",
            "host unknown",
            "host available",
            "client available none",
            "host future none",
        ] {
            let peer = DeviceInfo::parse(&format!("CAPABILITIES/1 windows {suffix}")).unwrap();
            assert_eq!(peer.privacy, PrivacyState::Unknown);
        }
        let future =
            DeviceInfo::parse("CAPABILITIES/1 future host,observer,host hidden later\r\n").unwrap();
        assert_eq!(future.platform, "unknown");
        assert_eq!(future.roles, ["host"]);
        assert_eq!(future.privacy, PrivacyState::Unknown);
    }
}

#[derive(Debug, Default, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct DeviceInfo {
    pub platform: String,
    pub roles: Vec<String>,
    #[serde(skip_serializing_if = "PrivacyState::is_unknown")]
    pub privacy: PrivacyState,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub reason: String,
}

impl DeviceInfo {
    pub fn windows(privacy: PrivacyState, reason: &str) -> Self {
        Self {
            platform: "windows".into(),
            roles: vec!["host".into(), "client".into()],
            privacy,
            reason: reason.into(),
        }
    }

    pub fn macos() -> Self {
        Self {
            platform: "macos".into(),
            roles: vec!["host".into()],
            privacy: PrivacyState::Unsupported,
            reason: "unsupported".into(),
        }
    }

    pub fn identity(&self) -> Self {
        Self {
            platform: self.platform.clone(),
            roles: self.roles.clone(),
            ..Self::default()
        }
    }

    pub fn response(&self) -> String {
        format!(
            "CAPABILITIES/1 {} {} {} {}\n",
            self.platform,
            if self.roles.is_empty() {
                "unknown".to_owned()
            } else {
                self.roles.join(",")
            },
            self.privacy.as_str(),
            self.reason
        )
    }

    /// Accept a single bounded line, including when the platform already stripped its terminator.
    /// Unrecognised extensions must never enable an operation or change the peer's identity.
    pub fn parse(line: &str) -> Option<Self> {
        if line.len() > 256 {
            return None;
        }
        let line = line
            .strip_suffix("\r\n")
            .or_else(|| line.strip_suffix('\n'))
            .unwrap_or(line);
        let mut fields = line.strip_prefix("CAPABILITIES/1 ")?.split(' ');
        let token = |s: &str| {
            !s.is_empty()
                && s.len() <= 48
                && s.bytes()
                    .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'_')
        };
        let platform = fields.next().filter(|p| token(p))?;
        let mut roles = Vec::new();
        for role in fields.next()?.split(',') {
            if !token(role) {
                return None;
            }
            if matches!(role, "host" | "client") && !roles.iter().any(|r| r == role) {
                roles.push(role.to_owned());
            }
        }
        let state = fields.next().unwrap_or("unknown");
        let reason = fields.next().unwrap_or("unknown");
        if !token(state) || !token(reason) || fields.next().is_some() {
            return None;
        }
        let privacy = match state {
            "available" if reason == "none" && roles.iter().any(|r| r == "host") => {
                PrivacyState::Available
            }
            "unavailable" => PrivacyState::Unavailable,
            "unsupported" => PrivacyState::Unsupported,
            _ => PrivacyState::Unknown,
        };
        Some(Self {
            platform: match platform {
                "windows" | "macos" | "android" | "ios" | "ipados" | "linux" => platform,
                _ => "unknown",
            }
            .into(),
            roles,
            privacy,
            reason: reason.into(),
        })
    }
}
