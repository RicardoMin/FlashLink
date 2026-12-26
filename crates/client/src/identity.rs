//! RSA-2048 client identity shared by GameStream pairing, mTLS and WAN signaling.
//! Each platform retains the encoded credentials in its own protected storage.
pub use crate::pairing::fingerprint as cert_fingerprint;
use base64::{engine::general_purpose::STANDARD, Engine as _};
use rsa::pkcs1v15::{Signature, SigningKey, VerifyingKey};
use rsa::pkcs8::{DecodePrivateKey, EncodePrivateKey, EncodePublicKey, LineEnding};
use rsa::rand_core::{CryptoRng, RngCore};
use rsa::sha2::Sha256 as RsaSha256;
use rsa::signature::{SignatureEncoding, Signer as _, Verifier as _};
use rsa::{RsaPrivateKey, RsaPublicKey};
use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::pki_types::{pem::PemObject, CertificateDer, PrivateKeyDer, ServerName, UnixTime};
use rustls::{ClientConfig, DigitallySignedStruct, SignatureScheme};
use std::io;
use std::sync::Arc;

struct OsRng;

impl RngCore for OsRng {
    fn next_u32(&mut self) -> u32 {
        let mut buf = [0u8; 4];
        self.fill_bytes(&mut buf);
        u32::from_le_bytes(buf)
    }

    fn next_u64(&mut self) -> u64 {
        let mut buf = [0u8; 8];
        self.fill_bytes(&mut buf);
        u64::from_le_bytes(buf)
    }

    fn fill_bytes(&mut self, dest: &mut [u8]) {
        getrandom::fill(dest).expect("OS CSPRNG unavailable");
    }

    fn try_fill_bytes(&mut self, dest: &mut [u8]) -> Result<(), rsa::rand_core::Error> {
        getrandom::fill(dest)
            .map_err(|_| rsa::rand_core::Error::from(std::num::NonZeroU32::new(1).unwrap()))
    }
}

impl CryptoRng for OsRng {}

#[derive(Clone)]
pub struct ClientIdentity {
    key_pem: Vec<u8>,
    cert_pem: Vec<u8>,
    cert_der: Vec<u8>,
    private_key: RsaPrivateKey,
    unique_id: String,
    fingerprint: String,
}

#[derive(serde::Serialize, serde::Deserialize)]
struct SavedIdentity {
    key: String,
    cert: String,
    id: String,
}

fn valid_id(id: &str) -> bool {
    id.len() == 16 && id.bytes().all(|b| b.is_ascii_hexdigit())
}

/// Recognize a saved record during installation without creating an identity or lock.
/// For authentication use `ClientIdentity::from_saved`, which also checks the key pair.
pub fn is_saved_identity(bytes: &[u8]) -> bool {
    serde_json::from_slice::<SavedIdentity>(bytes).is_ok_and(|saved| {
        valid_id(&saved.id)
            && saved.key.starts_with("-----BEGIN PRIVATE KEY-----")
            && saved.cert.starts_with("-----BEGIN CERTIFICATE-----")
    })
}

impl ClientIdentity {
    /// Generate a new record only when no identity exists. It contains the
    /// private key and must never be logged or sent to the host.
    pub fn generate_saved() -> io::Result<Vec<u8>> {
        let mut bytes = [0u8; 8];
        getrandom::fill(&mut bytes).map_err(|e| io::Error::other(e.to_string()))?;
        let unique_id = bytes.iter().map(|b| format!("{b:02x}")).collect();

        let private_key = RsaPrivateKey::new(&mut OsRng, 2048)
            .map_err(|e| io::Error::other(format!("生成客户端 RSA 密钥失败：{e}")))?;
        let key_pem = private_key
            .to_pkcs8_pem(LineEnding::LF)
            .map_err(|e| io::Error::other(e.to_string()))?
            .as_bytes()
            .to_vec();
        let cert_der = build_self_signed_cert(&private_key)?;
        let cert_pem = encode_cert_pem(&cert_der);

        let saved = SavedIdentity {
            key: String::from_utf8(key_pem).map_err(io::Error::other)?,
            cert: String::from_utf8(cert_pem).map_err(io::Error::other)?,
            id: unique_id,
        };
        Ok(serde_json::to_vec(&saved)?)
    }

    /// Validate a saved identity without replacing invalid or unreadable data.
    pub fn from_saved(bytes: &[u8]) -> io::Result<Self> {
        let saved: SavedIdentity = serde_json::from_slice(bytes)?;
        Self::from_pem(saved.key.into_bytes(), saved.cert.into_bytes(), saved.id)
    }

    /// Import the three fields of a legacy device record with the same checks as a saved one.
    pub fn from_pem(key_pem: Vec<u8>, cert_pem: Vec<u8>, unique_id: String) -> io::Result<Self> {
        if !valid_id(&unique_id) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "无效的客户端设备 ID",
            ));
        }
        let unique_id = unique_id.to_ascii_lowercase();
        let key_str = std::str::from_utf8(&key_pem).map_err(io::Error::other)?;
        let private_key = RsaPrivateKey::from_pkcs8_pem(key_str)
            .map_err(|e| io::Error::other(format!("解析客户端私钥失败：{e}")))?;
        let cert = CertificateDer::from_pem_slice(&cert_pem).map_err(io::Error::other)?;
        let cert_der = cert.as_ref().to_vec();
        let public = private_key
            .to_public_key()
            .to_public_key_der()
            .map_err(io::Error::other)?;
        if public.as_bytes() != extract_x509_spki(&cert_der)? {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "客户端证书与私钥不匹配",
            ));
        }
        let fingerprint = cert_fingerprint(&cert_der);
        Ok(Self {
            key_pem,
            cert_pem,
            cert_der,
            private_key,
            unique_id,
            fingerprint,
        })
    }

    pub fn cert_pem(&self) -> &[u8] {
        &self.cert_pem
    }

    pub fn cert_der(&self) -> &[u8] {
        &self.cert_der
    }

    pub fn unique_id(&self) -> &str {
        &self.unique_id
    }

    pub fn fingerprint(&self) -> &str {
        &self.fingerprint
    }

    pub fn cert_signature(&self) -> io::Result<Vec<u8>> {
        extract_x509_signature(&self.cert_der)
    }

    pub fn sign_sha256(&self, data: &[u8]) -> Vec<u8> {
        let signing_key = SigningKey::<RsaSha256>::new(self.private_key.clone());
        signing_key.sign(data).to_bytes().to_vec()
    }

    #[cfg(any(windows, feature = "apple-wan"))]
    pub fn wan_identity(&self) -> io::Result<flashlink_wan_signaling::Identity> {
        flashlink_wan_signaling::Identity::from_pem(&self.cert_pem, &self.key_pem)
            .map_err(io::Error::other)
    }

    #[cfg(any(all(windows, feature = "native-ice"), feature = "apple-wan"))]
    pub fn tunnel_identity(&self) -> io::Result<flashlink_wan_tunnel::Identity> {
        flashlink_wan_tunnel::Identity::from_pem(&self.cert_pem, &self.key_pem)
    }

    pub fn tls_config_pinned(
        &self,
        expected_server_der: Vec<u8>,
        send_client_cert: bool,
    ) -> io::Result<Arc<ClientConfig>> {
        let verifier = Arc::new(PinnedCertVerifier {
            expected_der: expected_server_der,
        });
        let builder = ClientConfig::builder()
            .dangerous()
            .with_custom_certificate_verifier(verifier);
        let config = if send_client_cert {
            let cert = CertificateDer::from(self.cert_der.clone());
            let key = PrivateKeyDer::from_pem_slice(&self.key_pem).map_err(io::Error::other)?;
            builder
                .with_client_auth_cert(vec![cert], key)
                .map_err(io::Error::other)?
        } else {
            builder.with_no_client_auth()
        };
        Ok(Arc::new(config))
    }

    pub fn tls_config_pinned_fingerprint(
        &self,
        expected_fingerprint: String,
    ) -> io::Result<Arc<ClientConfig>> {
        let verifier = Arc::new(PinnedFingerprintVerifier {
            expected_fingerprint,
        });
        let config = ClientConfig::builder()
            .dangerous()
            .with_custom_certificate_verifier(verifier)
            .with_no_client_auth();
        Ok(Arc::new(config))
    }
}

pub fn encode_cert_pem(der: &[u8]) -> Vec<u8> {
    let b64 = STANDARD.encode(der);
    let mut out = String::from("-----BEGIN CERTIFICATE-----\n");
    for chunk in b64.as_bytes().chunks(64) {
        out.push_str(std::str::from_utf8(chunk).unwrap());
        out.push('\n');
    }
    out.push_str("-----END CERTIFICATE-----\n");
    out.into_bytes()
}

pub fn parse_cert_pem(pem: &[u8]) -> io::Result<Vec<u8>> {
    let cert = CertificateDer::from_pem_slice(pem).map_err(io::Error::other)?;
    Ok(cert.as_ref().to_vec())
}

/// Verify an RSA PKCS#1 v1.5 SHA-256 signature against an X.509 DER certificate's public key.
pub fn verify_cert_sha256(cert_der: &[u8], data: &[u8], signature: &[u8]) -> io::Result<bool> {
    use rsa::pkcs8::DecodePublicKey;
    let spki = extract_x509_spki(cert_der)?;
    let public_key = RsaPublicKey::from_public_key_der(&spki)
        .map_err(|e| io::Error::other(format!("解析对端公钥失败：{e}")))?;
    let verifying_key = VerifyingKey::<RsaSha256>::new(public_key);
    let Ok(sig) = Signature::try_from(signature) else {
        return Ok(false);
    };
    Ok(verifying_key.verify(data, &sig).is_ok())
}

/// Extract the raw signature bytes (without the leading unused-bits octet) from an X.509 DER cert.
pub fn extract_x509_signature(cert_der: &[u8]) -> io::Result<Vec<u8>> {
    let (_, cert_body) = der_read_tlv(cert_der, 0x30)?;
    let (rest, _) = der_read_tlv(cert_body, 0x30)?; // tbsCertificate
    let (rest, _) = der_read_tlv(rest, 0x30)?; // signatureAlgorithm
    let (_, sig_bits) = der_read_tlv(rest, 0x03)?; // signatureValue BIT STRING
    if sig_bits.is_empty() || sig_bits[0] != 0 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "invalid X.509 signature BIT STRING",
        ));
    }
    Ok(sig_bits[1..].to_vec())
}

/// Extract the SubjectPublicKeyInfo TLV (including outer SEQUENCE tag+len) from an X.509 DER cert.
fn extract_x509_spki(cert_der: &[u8]) -> io::Result<Vec<u8>> {
    let (_, cert_body) = der_read_tlv(cert_der, 0x30)?;
    let (_, mut tbs) = der_read_tlv(cert_body, 0x30)?;
    // Optional [0] EXPLICIT version
    if tbs.first() == Some(&0xA0) {
        let (next, _) = der_read_tlv(tbs, 0xA0)?;
        tbs = next;
    }
    let (tbs, _) = der_read_tlv(tbs, 0x02)?; // serialNumber
    let (tbs, _) = der_read_tlv(tbs, 0x30)?; // signature
    let (tbs, _) = der_read_tlv(tbs, 0x30)?; // issuer
    let (tbs, _) = der_read_tlv(tbs, 0x30)?; // validity
    let (tbs, _) = der_read_tlv(tbs, 0x30)?; // subject
    let spki_start = tbs;
    let (after_spki, _) = der_read_tlv(spki_start, 0x30)?;
    let spki_len = spki_start.len() - after_spki.len();
    Ok(spki_start[..spki_len].to_vec())
}

fn der_read_tlv(input: &[u8], expected_tag: u8) -> io::Result<(&[u8], &[u8])> {
    if input.len() < 2 || input[0] != expected_tag {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "unexpected ASN.1 tag",
        ));
    }
    let (len, header_len) = if input[1] & 0x80 == 0 {
        (input[1] as usize, 2)
    } else {
        let num_bytes = (input[1] & 0x7f) as usize;
        if num_bytes == 0 || num_bytes > 4 || input.len() < 2 + num_bytes {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "invalid ASN.1 length",
            ));
        }
        let mut len = 0usize;
        for &b in &input[2..2 + num_bytes] {
            len = (len << 8) | (b as usize);
        }
        (len, 2 + num_bytes)
    };
    if input.len() < header_len + len {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "truncated ASN.1 element",
        ));
    }
    Ok((
        &input[header_len + len..],
        &input[header_len..header_len + len],
    ))
}

fn der_tlv(tag: u8, body: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(body.len() + 5);
    out.push(tag);
    if body.len() < 128 {
        out.push(body.len() as u8);
    } else if body.len() <= 0xFF {
        out.push(0x81);
        out.push(body.len() as u8);
    } else if body.len() <= 0xFFFF {
        out.push(0x82);
        out.push((body.len() >> 8) as u8);
        out.push((body.len() & 0xFF) as u8);
    } else {
        out.push(0x83);
        out.push((body.len() >> 16) as u8);
        out.push(((body.len() >> 8) & 0xFF) as u8);
        out.push((body.len() & 0xFF) as u8);
    }
    out.extend_from_slice(body);
    out
}

fn build_self_signed_cert(key: &RsaPrivateKey) -> io::Result<Vec<u8>> {
    // sha256WithRSAEncryption: 1.2.840.113549.1.1.11 + NULL
    let sig_alg = der_tlv(
        0x30,
        &[
            der_tlv(
                0x06,
                &[0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0B],
            ),
            der_tlv(0x05, &[]),
        ]
        .concat(),
    );

    // version [0] EXPLICIT INTEGER 2 (v3)
    let version = der_tlv(0xA0, &der_tlv(0x02, &[2]));

    // Positive 16-byte random serialNumber
    let mut serial = [0u8; 16];
    getrandom::fill(&mut serial).map_err(|e| io::Error::other(e.to_string()))?;
    serial[0] &= 0x7F;
    if serial[0] == 0 {
        serial[0] = 1;
    }
    let serial_der = der_tlv(0x02, &serial);

    // CN=NVIDIA GameStream Client (standard Moonlight client CN)
    let cn_oid = der_tlv(0x06, &[0x55, 0x04, 0x03]);
    let cn_val = der_tlv(0x0C, b"NVIDIA GameStream Client");
    let rdn_attr = der_tlv(0x30, &[cn_oid, cn_val].concat());
    let rdn_set = der_tlv(0x31, &rdn_attr);
    let name = der_tlv(0x30, &rdn_set);

    // Validity: 2020-01-01 to 2049-12-31 (UTCTime)
    let not_before = der_tlv(0x17, b"200101000000Z");
    let not_after = der_tlv(0x17, b"491231235959Z");
    let validity = der_tlv(0x30, &[not_before, not_after].concat());

    let spki = RsaPublicKey::from(key)
        .to_public_key_der()
        .map_err(|e| io::Error::other(e.to_string()))?;

    let tbs_body = [
        version,
        serial_der,
        sig_alg.clone(),
        name.clone(),
        validity,
        name,
        spki.as_bytes().to_vec(),
    ]
    .concat();
    let tbs = der_tlv(0x30, &tbs_body);

    let signing_key = SigningKey::<RsaSha256>::new(key.clone());
    let signature = signing_key.sign(&tbs).to_bytes();
    let mut sig_bits = Vec::with_capacity(signature.len() + 1);
    sig_bits.push(0);
    sig_bits.extend_from_slice(&signature);
    let sig_bit_string = der_tlv(0x03, &sig_bits);

    Ok(der_tlv(0x30, &[tbs, sig_alg, sig_bit_string].concat()))
}

#[derive(Debug)]
struct PinnedCertVerifier {
    expected_der: Vec<u8>,
}

impl ServerCertVerifier for PinnedCertVerifier {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp_response: &[u8],
        _now: UnixTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
        if end_entity.as_ref() == self.expected_der.as_slice() {
            Ok(ServerCertVerified::assertion())
        } else {
            Err(rustls::Error::InvalidCertificate(
                rustls::CertificateError::BadSignature,
            ))
        }
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls12_signature(
            message,
            cert,
            dss,
            &rustls::crypto::ring::default_provider().signature_verification_algorithms,
        )
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls13_signature(
            message,
            cert,
            dss,
            &rustls::crypto::ring::default_provider().signature_verification_algorithms,
        )
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        rustls::crypto::ring::default_provider()
            .signature_verification_algorithms
            .supported_schemes()
    }
}

#[derive(Debug)]
struct PinnedFingerprintVerifier {
    expected_fingerprint: String,
}

impl ServerCertVerifier for PinnedFingerprintVerifier {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp_response: &[u8],
        _now: UnixTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
        if cert_fingerprint(end_entity.as_ref()) == self.expected_fingerprint {
            Ok(ServerCertVerified::assertion())
        } else {
            Err(rustls::Error::InvalidCertificate(
                rustls::CertificateError::BadSignature,
            ))
        }
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls12_signature(
            message,
            cert,
            dss,
            &rustls::crypto::ring::default_provider().signature_verification_algorithms,
        )
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls13_signature(
            message,
            cert,
            dss,
            &rustls::crypto::ring::default_provider().signature_verification_algorithms,
        )
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        rustls::crypto::ring::default_provider()
            .signature_verification_algorithms
            .supported_schemes()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn saved_identity_round_trips_without_files_or_implicit_replacement() {
        let bytes = ClientIdentity::generate_saved().unwrap();
        assert!(is_saved_identity(&bytes));
        let id = ClientIdentity::from_saved(&bytes).unwrap();
        let restored = ClientIdentity::from_saved(&bytes).unwrap();
        assert_eq!(id.unique_id(), restored.unique_id());
        assert_eq!(id.fingerprint(), restored.fingerprint());
        let message = b"FlashLink identity test";
        let signed = restored.sign_sha256(message);
        assert!(verify_cert_sha256(id.cert_der(), message, &signed).unwrap());

        let mut record: SavedIdentity = serde_json::from_slice(&bytes).unwrap();
        record.id = "invalid".into();
        let bad_id = serde_json::to_vec(&record).unwrap();
        assert!(!is_saved_identity(&bad_id));
        assert!(ClientIdentity::from_saved(&bad_id).is_err());
        record.id = id.unique_id().to_owned();
        record.key.clear();
        assert!(ClientIdentity::from_saved(&serde_json::to_vec(&record).unwrap()).is_err());
        assert!(ClientIdentity::from_saved(b"{}").is_err());
    }
}
