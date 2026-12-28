// SPDX-License-Identifier: GPL-3.0-only
//! Local emulator fixture. Real host supervisor and sidecar, loopback echo
//! endpoints in place of Sunshine.
use flashlink_host_core::{lan::Nearby, wan};
use flashlink_wan_signaling::fingerprint;
use flashlink_wan_tunnel::validate_base_port;
use rustls::pki_types::{pem::PemObject, CertificateDer};
use serde_json::json;
use std::io::{self, BufRead};
use std::net::{Ipv4Addr, SocketAddr, TcpListener, UdpSocket};
use std::path::PathBuf;
use std::{env, fs, sync::Arc, thread};

fn echo(base: u16, pairing: bool) -> io::Result<()> {
    for port in [base - 5, base + 21]
        .into_iter()
        .chain(pairing.then_some(base))
    {
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, port))?;
        thread::spawn(move || {
            for stream in listener.incoming().flatten() {
                let peer = stream.peer_addr().map(|p| p.ip()).ok();
                if !(peer == Some(Ipv4Addr::new(127, 0, 0, 2).into()) && port != base
                    || pairing && port != base + 21 && peer == Some(Ipv4Addr::LOCALHOST.into()))
                {
                    continue;
                }
                thread::spawn(move || {
                    let _ = io::copy(&mut &stream, &mut &stream);
                });
            }
        });
    }
    for port in [base + 9, base + 10, base + 11] {
        // The Android playback fixture owns the video and control endpoints.
        if port != base + 11 && env::var_os("FLASHLINK_TEST_VIDEO").is_some() {
            continue;
        }
        let socket = UdpSocket::bind((Ipv4Addr::LOCALHOST, port))?;
        thread::spawn(move || {
            let mut data = [0; 16384];
            while let Ok((n, peer)) = socket.recv_from(&mut data) {
                if peer.ip() == Ipv4Addr::new(127, 0, 0, 2) {
                    let _ = socket.send_to(&data[..n], peer);
                }
            }
        });
    }
    Ok(())
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let args: Vec<_> = env::args().skip(1).collect();
    let [folder, port, endpoint, base, options @ ..] = args.as_slice() else {
        return Err(
            "expected <temporary folder> <HTTPS port> <loopback IP:port> <base> [--ice|--pair-ice stun_port [alternate_port]]"
                .into(),
        );
    };
    let (stun, direct, pairing, alternate) = match options {
        [] => (3478, true, false, None),
        [mode, stun, extra @ ..]
            if matches!(mode.as_str(), "--ice" | "--pair-ice")
                && cfg!(feature = "native-ice")
                && extra.len() <= 1 =>
        {
            env::remove_var("FLASHLINK_QUIC_ICE");
            (
                stun.parse::<u16>()?,
                false,
                mode == "--pair-ice",
                extra.first().map(|s| s.parse::<u16>()).transpose()?,
            )
        }
        _ => return Err("unexpected arguments".into()),
    };
    let folder = PathBuf::from(folder);
    let port: u16 = port.parse()?;
    let endpoint: SocketAddr = endpoint.parse()?;
    let base = validate_base_port(base.parse()?)?;
    if !endpoint.ip().is_loopback() || port == 0 || endpoint.port() == 0 {
        return Err("expected local test endpoints".into());
    }
    let dir = folder.join(format!("probe-{}", std::process::id()));
    fs::create_dir(&dir)?;
    let cert = dir.join("flashlink-cert.pem");
    let key = dir.join("flashlink-key.pem");
    fs::copy(folder.join("host.pem"), &cert)?;
    fs::copy(folder.join("host.key"), &key)?;
    let client = fs::read_to_string(folder.join("client.pem"))?;
    let roster = dir.join("devices.json");
    let authorized = json!({"root":{"named_devices":[{"cert":client}]}}).to_string();
    fs::write(&roster, if pairing { "{}" } else { &authorized })?;
    let server = fs::read_to_string(folder.join("server.pem"))?;
    let pin = fingerprint(CertificateDer::from_pem_slice(server.as_bytes())?.as_ref());
    let profile = dir.join("local.json");
    let mut config = json!({
        "url": format!("https://127.0.0.1:{port}"),
        "stun": format!("stun:127.0.0.1:{stun}"), "certSha256": pin, "caPem": server
    });
    if let Some(extra) = alternate {
        config["stunAlternate"] = format!("stun:127.0.0.1:{extra}").into();
    }
    fs::write(&profile, config.to_string())?;
    env::set_var("FLASHLINK_WAN_CONFIG", profile);
    env::remove_var("FLASHLINK_QUIC_LISTEN");
    if direct {
        fs::write(dir.join("quic-listen.txt"), endpoint.to_string())?;
    }
    echo(base, pairing)?;
    let nearby = Nearby::listen(
        Ipv4Addr::LOCALHOST,
        base,
        0,
        "probe",
        &cert,
        &key,
        &roster,
        Arc::new(|| false),
    )?;
    println!("listening");
    let (pair_tx, pair_rx) = std::sync::mpsc::channel();
    let host = wan::Host::start_with_pairing(
        &dir,
        base,
        "probe".into(),
        nearby.session_controls.clone(),
        |s| {
            if s.registration == wan::Registration::Registered {
                println!("registered");
            } else if s.registration == wan::Registration::CoordinatorUnsupported {
                println!("coordinator_unsupported");
            } else if s.registration == wan::Registration::ComponentUnavailable {
                println!("unavailable");
            } else {
                eprintln!("registration={:?}", s.registration);
            }
        },
        move |status| {
            let _ = pair_tx.send(status);
        },
    )
    .ok_or("could not start host worker")?;
    for line in io::stdin().lock().lines() {
        match line?.trim() {
            "pair" if pairing => {
                if !host.open_pair_code() {
                    return Err("no supervisor".into());
                }
                while let Some(info) = pair_rx.recv_timeout(std::time::Duration::from_secs(8))? {
                    if !info.code.is_empty() {
                        println!("pair {}", info.code.replace('-', ""));
                        break;
                    }
                    if !info.status.starts_with("正在生成") {
                        println!("pair unavailable");
                        break;
                    }
                }
            }
            "close-pair" if pairing => {
                host.close_pair_code();
                while pair_rx
                    .recv_timeout(std::time::Duration::from_secs(8))?
                    .is_some()
                {}
                println!("pair closed");
            }
            "authorize" if pairing => fs::write(&roster, &authorized)?,
            "bad-roster" if pairing => fs::write(&roster, b"{")?,
            "revoke" => fs::write(&roster, b"{}")?,
            "quit" => break,
            _ => return Err("unexpected input".into()),
        }
    }
    Ok(())
}
