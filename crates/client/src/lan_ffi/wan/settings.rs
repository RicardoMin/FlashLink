// SPDX-License-Identifier: GPL-3.0-only
//! Per-device inputs from Keychain. Neither TURN credentials nor the private
//! service profile may enter a launch response, signed envelope or diagnostic.
use flashlink_host_core::wan_http::Coordinator;
use serde::{de, Deserialize};
use std::net::{Ipv4Addr, Ipv6Addr, SocketAddr};

const BAD_PROFILE: i32 = -17;
const BAD_TURN: i32 = -18;

#[derive(Default, Deserialize)]
#[serde(rename_all = "lowercase")]
enum Mode {
    #[default]
    Direct,
    Auto,
    Relay,
}

#[derive(Default, Deserialize)]
#[serde(deny_unknown_fields)]
struct Fields {
    mode: Mode,
    #[serde(default, deserialize_with = "profile")]
    endpoint: Option<String>,
    #[serde(default, deserialize_with = "profile")]
    native: Option<String>,
    #[serde(default, deserialize_with = "profile")]
    profile: Option<String>,
    #[serde(default)]
    address: String,
    #[serde(default)]
    username: String,
    #[serde(default)]
    password: String,
}

fn profile<'de, D: serde::Deserializer<'de>>(d: D) -> Result<Option<String>, D::Error> {
    String::deserialize(d).map(Some)
}

#[derive(Default)]
pub(in crate::lan_ffi) struct Settings(Fields);

// Only an omitted settings object is a legacy direct connection. Do not
// accept positional arrays, missing modes or unknown fields as defaults.
impl<'de> Deserialize<'de> for Settings {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct Object;
        impl<'de> de::Visitor<'de> for Object {
            type Value = Settings;

            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("a WAN settings object")
            }

            fn visit_map<M: de::MapAccess<'de>>(self, map: M) -> Result<Settings, M::Error> {
                Fields::deserialize(de::value::MapAccessDeserializer::new(map)).map(Settings)
            }
        }
        deserializer.deserialize_map(Object)
    }
}

pub(super) struct Turn<'a> {
    pub url: String,
    pub username: &'a str,
    pub password: &'a str,
}

impl Settings {
    pub(in crate::lan_ffi) fn is_direct(&self) -> bool {
        matches!(self.0.mode, Mode::Direct)
    }

    pub(in crate::lan_ffi) fn is_relay(&self) -> bool {
        matches!(self.0.mode, Mode::Relay)
    }

    pub(in crate::lan_ffi) fn validate(&self) -> Result<(), i32> {
        self.fixed()?;
        self.native(47989)?;
        self.coordinator()?;
        self.turn()?;
        Ok(())
    }

    pub(in crate::lan_ffi) fn native(&self, base: u16) -> Result<Option<(&str, u16)>, i32> {
        let Some(text) = &self.0.native else {
            return Ok(None);
        };
        if self.is_relay() {
            return Err(super::super::BAD_NATIVE);
        }
        super::native::parse(text, base).map(Some)
    }

    /// A fixed QUIC endpoint comes only from this device. Never follow
    /// a redirect from signaling or resolve an arbitrary host name.
    pub(in crate::lan_ffi) fn fixed(&self) -> Result<Option<SocketAddr>, i32> {
        let Some(text) = &self.0.endpoint else {
            return Ok(None);
        };
        let invalid = super::super::BAD_ENDPOINT;
        let value: SocketAddr = text.parse().map_err(|_| invalid)?;
        let ip = value.ip();
        if self.is_relay()
            || text.len() > 64
            || text != &value.to_string()
            || ip.is_loopback()
            || ip.is_unspecified()
            || ip.is_multicast()
            || value.port() == 0
            || matches!(value, SocketAddr::V4(v) if v.ip().is_broadcast() || v.ip().is_link_local())
            || matches!(value, SocketAddr::V6(v) if v.ip().is_unicast_link_local()
                || v.ip().to_ipv4().is_some() || v.scope_id()!=0 || v.flowinfo()!=0)
        {
            return Err(invalid);
        }
        Ok(Some(value))
    }

    pub(super) fn coordinator(&self) -> Result<Coordinator, i32> {
        match &self.0.profile {
            None => Coordinator::embedded(),
            Some(profile) if profile.trim_start().starts_with('{') => {
                Coordinator::from_profile(profile.as_bytes())
            }
            Some(_) => return Err(BAD_PROFILE),
        }
        .map_err(|_| BAD_PROFILE)
    }

    pub(super) fn turn(&self) -> Result<Option<Turn<'_>>, i32> {
        let fields = &self.0;
        if self.is_direct()
            && fields.address.is_empty()
            && fields.username.is_empty()
            && fields.password.is_empty()
        {
            return Ok(None);
        }
        let url = turn_url(&fields.address).ok_or(BAD_TURN)?;
        let username = fields.username.trim();
        let password = fields.password.as_str();
        if [username, password]
            .iter()
            .any(|s| s.is_empty() || s.len() > 255 || s.chars().any(char::is_control))
        {
            return Err(BAD_TURN);
        }
        Ok((!self.is_direct()).then_some(Turn {
            url,
            username,
            password,
        }))
    }
}

// Match the native ICE adapter's TURN/UDP listener rules without a DNS query
// or allocation while editing. The resolved address is checked again by ICE.
fn turn_url(raw: &str) -> Option<String> {
    let value = raw.trim();
    let value = value.strip_prefix("turn:").unwrap_or(value);
    let value = value.strip_suffix("?transport=udp").unwrap_or(value);
    if value.is_empty() || value.len() > 261 {
        return None;
    }
    let (host, port) = if let Some(rest) = value.strip_prefix('[') {
        let (ip, tail) = rest.split_once(']')?;
        let ip = ip.parse::<Ipv6Addr>().ok()?;
        if !ip.is_loopback() && !matches!(ip.octets()[0], 0x20..=0x3f | 0xfc..=0xfd) {
            return None;
        }
        let port = if tail.is_empty() {
            "3478"
        } else {
            tail.strip_prefix(':')?
        };
        (format!("[{ip}]"), port)
    } else {
        let (host, port) = value.split_once(':').unwrap_or((value, "3478"));
        rustls::pki_types::ServerName::try_from(host).ok()?;
        if host.len() > 253 || host.ends_with('.') || host.contains('_') {
            return None;
        }
        if let Ok(ip) = host.parse::<Ipv4Addr>() {
            if ip.is_unspecified() || ip.is_multicast() || ip.is_broadcast() {
                return None;
            }
        }
        (host.to_owned(), port)
    };
    if port.len() > 5 || !port.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let port = port.parse::<std::num::NonZeroU16>().ok()?;
    Some(format!("turn:{host}:{port}"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn fixed_quic_requires_a_numeric_endpoint_and_excludes_relay() {
        let parse = |mode: &str, endpoint: &str| {
            let settings: Settings =
                serde_json::from_value(json!({"mode": mode,"endpoint":endpoint})).unwrap();
            settings.fixed()
        };
        for text in ["192.0.2.20:443", "[2001:db8::2]:60000"] {
            assert_eq!(parse("direct", text), Ok(Some(text.parse().unwrap())));
            assert_eq!(parse("relay", text), Err(super::super::super::BAD_ENDPOINT));
        }
        for text in [
            "",
            "example.org:3478",
            "192.0.2.2:0",
            "192.0.2.2:0443",
            "127.0.0.1:80",
            "[::ffff:127.0.0.1]:80",
            "[fe80::1]:90",
            "0.0.0.0:80",
            "224.0.0.1:1",
        ] {
            assert!(parse("auto", text).is_err());
        }
    }

    #[test]
    fn accepts_only_unambiguous_udp_listeners() {
        for (raw, want) in [
            (" relay.example ", "turn:relay.example:3478"),
            ("turn:192.0.2.1:5349?transport=udp", "turn:192.0.2.1:5349"),
            ("[2001:db8::1]", "turn:[2001:db8::1]:3478"),
            ("turn:[fd00::10]:12345", "turn:[fd00::10]:12345"),
        ] {
            assert_eq!(turn_url(raw).as_deref(), Some(want));
        }
        for bad in [
            "turn:",
            "turn:host:",
            "host:0",
            "host:+80",
            "host:65536",
            "host:1234/path",
            "user:pass@host",
            "turns:host",
            "turn://host",
            "host?transport=tcp",
            "host#fragment",
            "0.0.0.0",
            "255.255.255.255",
            "[fe80::1%25en0]",
            "[::]",
            "2001:db8::1",
            "host..example",
            "host_.example",
            "host name",
            "host\0",
        ] {
            assert!(turn_url(bad).is_none(), "{bad}");
        }
    }

    #[test]
    fn credentials_and_optional_profile_never_default_on_bad_input() {
        for bad in [
            json!({}),
            json!(["direct", null, "", "", ""]),
            json!({"mode":"unknown"}),
            json!({"mode":"auto","turn":true}),
            json!({"mode":"direct","profile":null}),
        ] {
            assert!(serde_json::from_value::<Settings>(bad).is_err());
        }
        for profile in ["", "[]", "{}", r#"{"url":"http://example.org"}"#] {
            let input = json!({"mode":"direct", "profile":profile});
            assert_eq!(
                serde_json::from_value::<Settings>(input)
                    .unwrap()
                    .validate(),
                Err(BAD_PROFILE)
            );
        }
        let mut settings: Settings = serde_json::from_value(json!({
            "mode":"auto", "address":"turn.example", "username":" test ", "password":" secret "
        }))
        .unwrap();
        let turn = settings.turn().unwrap().unwrap();
        assert_eq!(turn.username, "test");
        assert_eq!(turn.password, " secret ");
        settings.0.mode = Mode::Direct;
        assert!(settings.turn().unwrap().is_none());
        settings.0.mode = Mode::Relay;
        for bad in ["", "bad\rsecret", &"汉".repeat(86)] {
            settings.0.password = bad.into();
            assert_eq!(settings.validate(), Err(BAD_TURN));
        }
    }
}
