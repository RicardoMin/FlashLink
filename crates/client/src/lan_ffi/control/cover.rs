// SPDX-License-Identifier: GPL-3.0-only
//! Conditional wallpaper retrieval. The only control allowed without a player
//! is a read from a paired LAN host, using that pair's exact TLS certificate.
use super::*;
use sha2::{Digest, Sha256};

const POSTER: usize = 512 * 1024;
const MOTION: usize = 2 * 1024 * 1024;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Known {
    poster: String,
    motion: String,
}

fn digest(value: &str) -> bool {
    value.len() == 64
        && value
            .bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
}

impl Known {
    pub(super) fn command(&self) -> Result<String, i32> {
        for field in [&self.poster, &self.motion] {
            if field != "-" && !digest(field) {
                return Err(INVALID);
            }
        }
        Ok(format!(
            "FLASHLINK_COVER/1 {} {}\n",
            self.poster, self.motion
        ))
    }

    pub(super) fn read(&self, stream: impl Read) -> Result<Vec<u8>, i32> {
        let mut reader = BufReader::new(stream);
        let header = line(&mut reader)?;
        let mut bytes = match header.as_str() {
            "COVER/1 PENDING" => b"PENDING\n".to_vec(),
            "COVER/1 EMPTY" | "NO" => b"EMPTY\n".to_vec(),
            "COVER/1 DENIED" => b"DENIED\n".to_vec(),
            _ => {
                let fields: Vec<_> = header.split(' ').collect();
                let ["COVER/1", "OK", poster, size, motion, n] = fields.as_slice() else {
                    return Err(PROTOCOL);
                };
                if !digest(poster) || (*motion != "-" && !digest(motion)) {
                    return Err(PROTOCOL);
                }
                let mut bytes = format!("OK {poster} {size} {motion} {n}\n").into_bytes();
                asset(&mut reader, &mut bytes, poster, size, &self.poster, POSTER)?;
                asset(&mut reader, &mut bytes, motion, n, &self.motion, MOTION)?;
                bytes
            }
        };
        if !reader.buffer().is_empty() {
            return Err(PROTOCOL);
        }
        bytes.shrink_to_fit();
        Ok(bytes)
    }
}

fn asset(
    reader: &mut impl Read,
    bytes: &mut Vec<u8>,
    tag: &str,
    size: &str,
    known: &str,
    max: usize,
) -> Result<(), i32> {
    if size.len() > 7 || !size.bytes().all(|b| b.is_ascii_digit()) {
        return Err(PROTOCOL);
    }
    let count = size.parse::<usize>().map_err(|_| PROTOCOL)?;
    if count == 0 && (tag == "-" || tag == known) {
        return Ok(());
    }
    if count == 0 || count > max || tag == "-" {
        return Err(PROTOCOL);
    }
    let start = bytes.len();
    bytes.resize(start + count, 0);
    let received = &mut bytes[start..];
    reader.read_exact(received).map_err(io_error)?;
    if format!("{:x}", Sha256::digest(received)) != tag {
        return Err(PROTOCOL);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn conditional_assets_are_bounded_and_verified_before_delivery() {
        let p = format!("{:x}", Sha256::digest(b"abc"));
        let m = format!("{:x}", Sha256::digest(b"clip"));
        let known = Known {
            poster: p.clone(),
            motion: "-".into(),
        };
        for (header, payload) in [
            (format!("OK {p} 0 {m} 4"), "clip"),
            (format!("OK {p} 3 {m} 4"), "abcclip"),
            (format!("OK {p} 0 - 0"), ""),
            ("EMPTY".into(), ""),
            ("PENDING".into(), ""),
            ("DENIED".into(), ""),
        ] {
            let expected = format!("{header}\n{payload}");
            assert_eq!(
                known
                    .read(format!("COVER/1 {expected}").as_bytes())
                    .unwrap(),
                expected.as_bytes()
            );
        }
        for bad in [
            format!("OK {m} 0 - 0\n"),
            format!("OK {p} 3 - 0\nxyz"),
            format!("OK {p} 0 {m} 4\nx"),
            format!("OK {p} 0 {m} 2097153\n"),
            format!("OK {p} 524289 - 0\n"),
            format!("OK {p} 0 - 1\nx"),
            format!("OK {p} 0 - 0\nextra"),
            "DENIED\r\n".to_owned(),
        ] {
            assert!(known.read(format!("COVER/1 {bad}").as_bytes()).is_err());
        }
    }
}
