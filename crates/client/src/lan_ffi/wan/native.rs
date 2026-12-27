// SPDX-License-Identifier: GPL-3.0-only
//! An optional, user-supplied GameStream base endpoint. DNS is resolved once
//! under cancellation. A response from signaling or discovery can never add
//! an address here, nor redirect the player, audio or control sockets.
use super::super::*;
use std::net::{IpAddr, Ipv6Addr, SocketAddr};

fn allowed(ip: IpAddr) -> bool {
    if ip.is_unspecified() || ip.is_loopback() || ip.is_multicast() {
        return false;
    }
    match ip {
        IpAddr::V4(v4) => !v4.is_link_local() && !v4.is_broadcast() && v4.octets()[0] != 0,
        IpAddr::V6(v6) => !v6.is_unicast_link_local() && v6.to_ipv4().is_none(),
    }
}

pub(super) fn parse(value: &str, default: u16) -> Result<(&str, u16), i32> {
    if value.len() > 261 || value.is_empty() || !value.is_ascii() || value.contains('%') {
        return Err(BAD_NATIVE);
    }
    let port = |s: &str| -> Result<u16, i32> {
        let port = s.parse::<u16>().map_err(|_| BAD_NATIVE)?;
        if port.to_string() != s || !(1032..=65514).contains(&port) {
            return Err(BAD_NATIVE);
        }
        Ok(port)
    };
    let (host, base) = if let Some(suffix) = value.strip_prefix('[') {
        let (host, tail) = suffix.split_once(']').ok_or(BAD_NATIVE)?;
        if host.parse::<Ipv6Addr>().is_err() {
            return Err(BAD_NATIVE);
        }
        let base = if tail.is_empty() {
            default
        } else {
            port(tail.strip_prefix(':').ok_or(BAD_NATIVE)?)?
        };
        (host, base)
    } else if value.parse::<Ipv6Addr>().is_ok() {
        (value, default)
    } else if let Some((host, number)) = value.split_once(':') {
        (host, port(number)?)
    } else {
        (value, default)
    };
    if let Ok(ip) = host.parse::<IpAddr>() {
        if !allowed(ip) {
            return Err(BAD_NATIVE);
        }
    } else if !host.contains('.')
        || host.len() > 253
        || host.ends_with('.')
        || host.contains('_')
        || host.to_ascii_lowercase().ends_with(".localhost")
        || host.bytes().all(|c| c == b'.' || c.is_ascii_digit())
        || rustls::pki_types::DnsName::try_from(host).is_err()
    {
        return Err(BAD_NATIVE);
    }
    Ok((host, base))
}

pub(in crate::lan_ffi) struct Verified {
    pub endpoint: SocketAddr,
    pub info: gamestream::ServerInfo,
    pub capability: u8,
}

pub(in crate::lan_ffi) fn probe(
    pending: &PendingLaunch,
    target: &Target,
    client: &ClientIdentity,
    saved: &Record,
) -> Result<Option<Verified>, LaunchError> {
    if target.just_paired || target.force_relay {
        return Ok(None);
    }
    let Some(network) = &target.network else {
        return Ok(None);
    };
    let Some((host, port)) = network
        .native(target.port)
        .map_err(|_| Failure::Protocol("native".into()))?
    else {
        return Ok(None);
    };
    let candidates = pending.worker.resolve(host, port).unwrap_or_default();
    pending.check()?;
    // Limit a multi-homed name to a small bounded set. Never turn an
    // authentication failure on the first responding endpoint into a retry.
    for address in candidates
        .into_iter()
        .filter(|value| allowed(value.ip()))
        .take(2)
    {
        if let Some(verified) = verify(pending, client, saved, address)? {
            return Ok(Some(verified));
        }
    }
    Ok(None)
}

pub(in crate::lan_ffi) fn verify(
    pending: &PendingLaunch,
    client: &ClientIdentity,
    saved: &Record,
    endpoint: SocketAddr,
) -> Result<Option<Verified>, LaunchError> {
    pending.check()?;
    let gs = GameStreamClient::new(
        client,
        &endpoint.ip().to_string(),
        endpoint.port(),
        Some(saved.certificate.clone()),
    )
    .with_request(&pending.worker);
    let info = match gs.server_info_https(Duration::from_millis(2500)) {
        Err(GameStreamError::Unreachable(_)) => return Ok(None),
        result => result?,
    };
    pairing::verify_peer(&saved.uuid, &info.unique_id, info.paired)?;
    pending.check()?;
    // A forwarded HTTPS port alone is insufficient. Prove the control
    // sidecar is reachable before making any change to the desktop.
    let sidecar = SocketAddr::new(endpoint.ip(), endpoint.port() - 8);
    let capability = match control::audio::capability(pending, client, &saved.certificate, sidecar)
    {
        Ok(0) | Err(AUDIO_UNAVAILABLE) => return Ok(None),
        other => other.map_err(LaunchError::Audio)?,
    };
    Ok(Some(Verified {
        endpoint,
        info,
        capability,
    }))
}

/// The Windows RTSP URL can contain a private address under NAT. Preserve
/// only its authenticated scheme and standard port. Use the pinned peer IP.
pub(in crate::lan_ffi) fn rtsp(url: &str, peer: SocketAddr) -> Result<String, Failure> {
    let bad = || Failure::Protocol("native RTSP".into());
    let (scheme, authority) = url.split_once("://").ok_or_else(bad)?;
    if !matches!(scheme, "rtsp" | "rtspenc") {
        return Err(bad());
    }
    let (ip, port) = authority.rsplit_once(':').ok_or_else(bad)?;
    let ip = ip
        .strip_prefix('[')
        .and_then(|s| s.strip_suffix(']'))
        .unwrap_or(ip);
    if ip.parse::<IpAddr>().is_err() || port != (peer.port() + 21).to_string() {
        return Err(bad());
    }
    Ok(format!(
        "{scheme}://{}",
        SocketAddr::new(peer.ip(), peer.port() + 21)
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn explicit_endpoint_is_strict_and_preserves_the_pinned_destination() {
        for (raw, want) in [
            ("pc.example.org", ("pc.example.org", 47989)),
            ("192.0.2.10:50000", ("192.0.2.10", 50000)),
            ("[2001:db8::1]:1032", ("2001:db8::1", 1032)),
            ("2001:db8::11", ("2001:db8::11", 47989)),
        ] {
            assert_eq!(parse(raw, 47989), Ok(want));
        }
        for text in [
            "",
            "192.0.2.1:0",
            "pc.example:65515",
            "https://pc.example",
            "user@pc.example",
            "pc.example/a",
            "pc.localhost",
            "127.0.0.1",
            "169.254.1.1",
            "1.2.3",
            "0.1.1.1",
            "[::ffff:127.0.0.1]:1032",
            "[::1]",
            "[::]",
            "[fe80::1%en1]",
            "255.255.255.255",
        ] {
            assert_eq!(parse(text, 47989), Err(BAD_NATIVE), "{text}");
        }
        let peer = "[2001:db8::1]:47989".parse().unwrap();
        assert_eq!(
            rtsp("rtspenc://192.168.1.10:48010", peer).unwrap(),
            "rtspenc://[2001:db8::1]:48010"
        );
        for bad in [
            "rtsp://wrong:48010",
            "rtsp://192.0.2.1:48011",
            "https://192.0.2.1:48010",
        ] {
            assert!(rtsp(bad, peer).is_err());
        }
    }
}
