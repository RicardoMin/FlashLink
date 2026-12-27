// SPDX-License-Identifier: GPL-3.0-only
use super::*;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Capture {
    verb: String,
    token: String,
}

impl Capture {
    pub(super) fn command(&self) -> Result<String, i32> {
        if !matches!(self.verb.as_str(), "start" | "poll" | "cancel")
            || self.token.len() != 32
            || !self
                .token
                .bytes()
                .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
        {
            return Err(INVALID);
        }
        Ok(format!(
            "FLASHLINK_SHORTCUT/1 {} {}\n",
            self.verb, self.token
        ))
    }
}

pub(super) fn reply(line: &str) -> Result<Value, i32> {
    let code = line.strip_prefix("SHORTCUT/1 ").ok_or(PROTOCOL)?;
    match code {
        "STARTING" | "APPROVAL" | "WAIT" | "CANCELLED" | "PRIVACY" | "LOCKED" | "MULTIPLE"
        | "PAIRING" | "NOT_READY" | "BUSY" | "UNAVAILABLE" => Ok(json!({"status":code})),
        _ => {
            let (vk, flags) = code
                .strip_prefix("OK ")
                .and_then(|s| s.split_once(' '))
                .ok_or(PROTOCOL)?;
            let number = |text: &str, digits| {
                (text.len() <= digits && text.bytes().all(|x| x.is_ascii_digit()))
                    .then(|| text.parse::<u8>().ok())
                    .flatten()
                    .ok_or(PROTOCOL)
            };
            let vk = number(vk, 3)?;
            let flags = number(flags, 2)?;
            if (vk == 0 && flags == 0) || flags > 15 {
                return Err(PROTOCOL);
            }
            Ok(json!({"status":"OK", "vk":vk, "modifiers":flags}))
        }
    }
}

#[test]
fn accept_only_the_shortcut_vocabulary_and_a_single_chord() {
    assert_eq!(
        reply("SHORTCUT/1 OK 65 3"),
        Ok(json!({"status":"OK", "vk":65, "modifiers":3}))
    );
    for line in [
        "OK",
        "SHORTCUT/1 OK 1 16",
        "SHORTCUT/1 OK +1 1",
        "SHORTCUT/1 OK 2 3 text",
        "SHORTCUT/1 UNKNOWN",
    ] {
        assert_eq!(reply(line), Err(PROTOCOL));
    }
    let mut capture = Capture {
        verb: "start".into(),
        token: "a".repeat(32),
    };
    assert!(capture.command().is_ok());
    capture.token.replace_range(..1, "\n");
    assert_eq!(capture.command(), Err(INVALID));
}
