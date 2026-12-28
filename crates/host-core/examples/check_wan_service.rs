// SPDX-License-Identifier: GPL-3.0-only
//! Read-only release smoke check. Use the same profile validation, TLS pin
//! and capability parser as the clients. Never open or claim a room.
use flashlink_host_core::wan_http::{Coordinator, PairedCapabilities};
use flashlink_wan_signaling::{ice, quic};
use std::{env, fs, io, process::ExitCode};

fn check(caps: PairedCapabilities) -> bool {
    for (name, supported) in [
        (ice::PAIR_CAPABILITY, caps.pair),
        (ice::CAPABILITY, caps.ice),
        (ice::TURN_CAPABILITY, caps.relay),
        (quic::CAPABILITY, caps.direct),
        (ice::ONLY_CAPABILITY, caps.quic_only),
        (ice::AUDIO_CAPABILITY, caps.audio),
    ] {
        println!("{name} {}", if supported { "OK" } else { "missing" });
    }
    // Standard Apple pairing and subsequent automatic ICE connections.
    // Personal TURN and fixed-endpoint modes have additional requirements.
    caps.pair && caps.ice
}

fn main() -> io::Result<ExitCode> {
    let mut args = env::args_os().skip(1);
    let service = match (args.next(), args.next()) {
        (None, None) => Coordinator::embedded()?,
        (Some(profile), None) => Coordinator::from_profile(&fs::read(profile)?)?,
        _ => {
            eprintln!("usage: check_wan_service [wan-service.json]");
            return Ok(ExitCode::FAILURE);
        }
    };
    if check(service.paired_capabilities()?) {
        Ok(ExitCode::SUCCESS)
    } else {
        eprintln!("Coordinator lacks support for Apple QUIC pairing or automatic ICE playback");
        Ok(ExitCode::FAILURE)
    }
}

#[test]
fn pairing_and_playback_are_independent() {
    for pair in [false, true] {
        for ice in [false, true] {
            let caps = PairedCapabilities {
                pair,
                ice,
                ..Default::default()
            };
            assert_eq!(check(caps), pair && ice);
        }
    }
}
