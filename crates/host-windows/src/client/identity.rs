//! Windows file storage, locking and legacy imports for the shared client identity.
pub use flashlink_client::identity::{
    cert_fingerprint, encode_cert_pem, is_saved_identity, parse_cert_pem, ClientIdentity,
};
use std::fs;
use std::io;
use std::path::Path;

pub(crate) const IDENTITY_FILE: &str = "identity.json";
pub(crate) const IDENTITY_LOCK: &str = "identity.lock";
pub(crate) const LEGACY_KEY: &str = "client-key.pem";
pub(crate) const LEGACY_CERT: &str = "client-cert.pem";
pub(crate) const LEGACY_ID: &str = "client-id.txt";

pub fn load_or_create(dir: &Path) -> io::Result<ClientIdentity> {
    fs::create_dir_all(dir)?;
    let lock = fs::File::options()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(dir.join(IDENTITY_LOCK))?;
    lock.lock()?;
    let path = dir.join(IDENTITY_FILE);
    match fs::read(&path) {
        Ok(bytes) => return ClientIdentity::from_saved(&bytes),
        Err(e) if e.kind() == io::ErrorKind::NotFound => {}
        Err(e) => return Err(e),
    }
    let key = dir.join(LEGACY_KEY);
    let cert = dir.join(LEGACY_CERT);
    let uid = dir.join(LEGACY_ID);
    if key.try_exists()? || cert.try_exists()? {
        return ClientIdentity::from_pem(
            fs::read_to_string(key)?.into_bytes(),
            fs::read_to_string(cert)?.into_bytes(),
            fs::read_to_string(uid)?.trim().to_owned(),
        );
    }
    let encoded = ClientIdentity::generate_saved()?;
    let identity = ClientIdentity::from_saved(&encoded)?;
    super::store::atomic_write(&path, &encoded)?;
    Ok(identity)
}

#[cfg(test)]
mod tests {
    use super::*;
    use flashlink_client::identity::verify_cert_sha256;
    use std::sync::Arc;

    fn saved_key(dir: &Path) -> String {
        let saved: serde_json::Value =
            serde_json::from_slice(&fs::read(dir.join(IDENTITY_FILE)).unwrap()).unwrap();
        saved["key"].as_str().unwrap().to_owned()
    }

    #[test]
    fn capability_probe_uses_the_pinned_host_and_current_client_grant() {
        use super::super::gamestream::{random_hex, GameStreamClient};
        use flashlink_device::DeviceInfo;
        use flashlink_host_core::lan::{Nearby, StreamOp};
        use sha2::{Digest, Sha256};
        use std::{net::Ipv4Addr, sync::atomic::AtomicBool, thread, time::Duration};

        let root = std::env::temp_dir().join(format!("flashlink-mtls-{}", random_hex(8).unwrap()));
        let server = load_or_create(&root.join("server")).unwrap();
        let client = load_or_create(&root.join("client")).unwrap();
        let cert = root.join("host.pem");
        let key = root.join("key.pem");
        let roster = root.join("roster.json");
        fs::write(&cert, server.cert_pem()).unwrap();
        fs::write(&key, saved_key(&root.join("server"))).unwrap();
        let grant = |enabled| {
            let pem = std::str::from_utf8(client.cert_pem()).unwrap();
            let record = serde_json::json!({"cert": pem, "enabled": enabled});
            let data = serde_json::json!({"root": {"named_devices": [record]}});
            fs::write(&roster, data.to_string()).unwrap();
        };
        grant(true);
        // Port zero for both LAN sockets. Query the real room-specific sidecar.
        let nearby = Nearby::listen(
            Ipv4Addr::LOCALHOST,
            8,
            0,
            "PC",
            &cert,
            &key,
            &roster,
            Arc::new(|| false),
        )
        .unwrap();
        let owner = Sha256::digest(client.cert_der()).into();
        let (room, base) = loop {
            let room = nearby.session_controls.listen_quic(owner).unwrap();
            if let Some(base) = room.port().unwrap().checked_add(8) {
                break (room, base);
            }
        };
        let exchange = |pin: &[u8], revoke: bool| {
            let gs = GameStreamClient::new(&client, "127.0.0.1", base, Some(pin.to_vec()));
            let probe = gs.capability_probe().unwrap();
            let result = thread::spawn(move || probe(&AtomicBool::new(false)));
            let mut received = false;
            while !result.is_finished() {
                room.accept();
                for request in nearby.control_requests() {
                    assert_eq!(request.op, StreamOp::Capabilities);
                    assert_eq!(request.owner, owner);
                    received = true;
                    if revoke {
                        grant(false);
                    }
                    request.reply.send(DeviceInfo::macos().response()).unwrap();
                }
                thread::sleep(Duration::from_millis(5));
            }
            (received, result.join().unwrap())
        };
        assert_eq!(exchange(client.cert_der(), false), (false, None));
        assert_eq!(
            exchange(server.cert_der(), false),
            (true, Some(DeviceInfo::macos()))
        );
        assert_eq!(exchange(server.cert_der(), true), (true, None));
        assert_eq!(exchange(server.cert_der(), false), (false, None));
        drop(room);
        drop(nearby);
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn generates_valid_rsa_cert_and_signaling_identity() {
        let dir = std::env::temp_dir().join(format!("flashlink-client-id-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        let barrier = std::sync::Barrier::new(2);
        let id = std::thread::scope(|scope| {
            let first = scope.spawn(|| {
                barrier.wait();
                load_or_create(&dir).unwrap()
            });
            barrier.wait();
            let second = load_or_create(&dir).unwrap();
            let first = first.join().unwrap();
            assert_eq!(first.unique_id(), second.unique_id());
            assert_eq!(first.fingerprint(), second.fingerprint());
            first
        });
        assert_eq!(id.fingerprint().len(), 64);
        assert_eq!(id.unique_id().len(), 16);
        let sig_bytes = id.cert_signature().unwrap();
        assert_eq!(sig_bytes.len(), 256);

        // Sign and verify data using the cert's SPKI.
        let payload = b"flashlink-pairing-secret";
        let sig = id.sign_sha256(payload);
        assert!(verify_cert_sha256(id.cert_der(), payload, &sig).unwrap());
        assert!(!verify_cert_sha256(id.cert_der(), b"tampered", &sig).unwrap());

        // Reload must return identical fingerprint and unique_id.
        let reloaded = load_or_create(&dir).unwrap();
        assert_eq!(reloaded.fingerprint(), id.fingerprint());
        assert_eq!(reloaded.unique_id(), id.unique_id());

        #[cfg(windows)]
        {
            let wan = id.wan_identity().unwrap();
            assert_eq!(wan.id(), id.fingerprint());
        }
        fs::write(dir.join("client-key.pem"), saved_key(&dir)).unwrap();
        fs::write(dir.join("client-cert.pem"), id.cert_pem()).unwrap();
        fs::write(dir.join("client-id.txt"), id.unique_id()).unwrap();
        fs::remove_file(dir.join("identity.json")).unwrap();
        let legacy = load_or_create(&dir).unwrap();
        assert_eq!(legacy.fingerprint(), id.fingerprint());
        assert_eq!(legacy.unique_id(), id.unique_id());
        let _ = fs::remove_dir_all(&dir);
    }
}
