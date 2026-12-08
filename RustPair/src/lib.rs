//! rust_pair: mint a brand-new classic-lockdown pairing record from
//! inside EiliStore, over the app's own lockdown channel.
//!
//! This is a port of eiliash v0.3.11's `pair` subcommand
//! (yongshuai1013/eiliash, ish/installer/src/pair.rs) — same request
//! shapes, same certificate shapes, same fetch chain, same waiting
//! semantics. The differences are only at the edges:
//!   - output goes to the caller as XML plist bytes (the app owns
//!     persistence; nothing is written to disk here);
//!   - progress lines go to a status callback instead of stdout,
//!     carrying the reference implementation's "[pair] ..." lines;
//!   - the request Label is "EiliStore", the identity this app's own
//!     lockdown traffic already uses (each reference stack sends its
//!     own client name; the shape is otherwise unchanged);
//!   - the key-fetch chain runs rungs 1-3 of eiliash's chain (named
//!     GetValue, keyless GetValue table, base-record SPKI). Rung 4
//!     (asking again inside a TLS session opened with the base
//!     record) is not ported: it needs eiliash's whole hand-rolled
//!     software-AES TLS ladder, and the two rungs the EiliStore
//!     specification calls for are 1 and 3.
//!
//! The ceremony mirrors libimobiledevice (lockdown.c do_pair,
//! userpref.c pair_record_generate_keys_and_certs), not idevice's
//! single-key shortcut:
//!   - two RSA-2048 keys (root + host); private keys as PKCS#8 PEM;
//!   - root cert: self-signed, serial 0, empty DN, 10-year validity,
//!     BasicConstraints critical CA:TRUE, no KeyUsage;
//!   - host cert: root-signed, serial 0, empty DN, BC critical
//!     CA:FALSE, KeyUsage critical digitalSignature+keyEncipherment;
//!   - device cert: with a base record, the base certificate's TBS
//!     bytes verbatim re-signed with the fresh root key through ring
//!     (eiliash v0.3.11 option B — the result differs from a
//!     from-scratch build only in the signature value); without one,
//!     assembled in the host cert's shape plus SubjectKeyIdentifier;
//!   - the Pair request's PairRecord is the full record minus the
//!     two private keys; the reply contributes only the EscrowBag.
//! Waiting states (PairingDialogResponsePending / PasswordProtected)
//! re-send every 2 s for up to 120 s; any other Error is returned
//! verbatim and aborts.

use std::io::{Read, Write};
use std::net::{IpAddr, TcpStream as StdTcpStream};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use plist::{Dictionary, Value};
use rsa::pkcs1::DecodeRsaPublicKey;
use rsa::pkcs8::{DecodePublicKey, EncodePrivateKey, LineEnding, SubjectPublicKeyInfo};
use rsa::{RsaPrivateKey, RsaPublicKey};
use sha2::Sha256;
use x509_cert::builder::{Builder, CertificateBuilder, Profile};
use x509_cert::der::asn1::GeneralizedTime;
use x509_cert::der::referenced::OwnedToRef;
use x509_cert::der::{Decode, Encode};
use x509_cert::der::EncodePem;
use x509_cert::ext::pkix::{BasicConstraints, KeyUsage, KeyUsages, SubjectKeyIdentifier};
use x509_cert::name::Name;
use x509_cert::serial_number::SerialNumber;
use x509_cert::spki::SubjectPublicKeyInfoOwned;
use x509_cert::time::{Time, Validity};
use x509_cert::Certificate;

const CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
const IO_TIMEOUT: Duration = Duration::from_secs(15);
const PAIR_WAIT_TOTAL: Duration = Duration::from_secs(120);
const PAIR_RETRY_EVERY: Duration = Duration::from_secs(2);
const MAX_FRAME: u32 = 1 << 24;
const LABEL: &str = "EiliStore";

// ---------------------------------------------------------------------------
// Status reporting (the FFI callback replaces pair.rs's println!).

pub struct Reporter {
    cb: Option<extern "C" fn(*const std::ffi::c_char, *mut std::ffi::c_void)>,
    ctx: *mut std::ffi::c_void,
}

// The callback is invoked synchronously on the calling thread only.
unsafe impl Send for Reporter {}

impl Reporter {
    fn line(&self, msg: impl std::fmt::Display) {
        let text = msg.to_string();
        if let Some(cb) = self.cb {
            if let Ok(c) = std::ffi::CString::new(text) {
                cb(c.as_ptr(), self.ctx);
            }
        }
    }
}

// ---------------------------------------------------------------------------
// The base pairing record (the subset of idevice's PairingFile that
// pair.rs reads), parsed from plist bytes supplied by the app.

struct BaseRecord {
    host_id: String,
    system_buid: String,
    wifi_mac_address: String,
    udid: Option<String>,
    device_certificate: Vec<u8>,
}

fn parse_base_record(bytes: &[u8]) -> Result<BaseRecord, String> {
    let value = Value::from_reader_xml(&bytes[..])
        .or_else(|_| Value::from_reader(std::io::Cursor::new(bytes)))
        .map_err(|e| format!("parse base pairing data: {e:?}"))?;
    let dict = match value {
        Value::Dictionary(d) => d,
        other => return Err(format!("base pairing data is not a dictionary: {other:?}")),
    };
    let string_field = |key: &str| -> Option<String> {
        match dict.get(key) {
            Some(Value::String(s)) if !s.is_empty() => Some(s.clone()),
            _ => None,
        }
    };
    let host_id = string_field("HostID")
        .ok_or_else(|| "base pairing data: HostID missing".to_string())?;
    let system_buid = string_field("SystemBUID")
        .ok_or_else(|| "base pairing data: SystemBUID missing".to_string())?;
    let device_certificate = match dict.get("DeviceCertificate") {
        Some(Value::Data(d)) if !d.is_empty() => normalize_cert_der(d)?,
        _ => return Err("base pairing data: DeviceCertificate missing".to_string()),
    };
    Ok(BaseRecord {
        host_id,
        system_buid,
        wifi_mac_address: string_field("WiFiMACAddress")
            .or_else(|| string_field("WifiMAC"))
            .unwrap_or_default(),
        udid: string_field("UDID").or_else(|| string_field("HardwareUDID")),
        device_certificate,
    })
}

/// Records store certificates as PEM text, while the rung-3 SPKI
/// extraction and the template path work on DER (idevice's
/// PairingFile performs the same normalization on load in
/// eiliash). Accept either form; always hand back DER.
fn normalize_cert_der(data: &[u8]) -> Result<Vec<u8>, String> {
    use x509_cert::der::DecodePem as _;
    if Certificate::from_der(data).is_ok() {
        return Ok(data.to_vec());
    }
    let text = std::str::from_utf8(data)
        .map_err(|_| "base pairing data: DeviceCertificate is neither DER nor PEM".to_string())?;
    let cert = Certificate::from_pem(text)
        .map_err(|e| format!("base pairing data: DeviceCertificate PEM parse: {e:?}"))?;
    cert.to_der()
        .map_err(|e| format!("base pairing data: DeviceCertificate DER encode: {e:?}"))
}

// ---------------------------------------------------------------------------
// Key + certificate generation (userpref.c's two-key model).

fn new_uuid() -> String {
    let rng = ring::rand::SystemRandom::new();
    let mut b = [0u8; 16];
    ring::rand::SecureRandom::fill(&rng, &mut b).expect("system rng must fill");
    b[6] = (b[6] & 0x0f) | 0x40; // version 4
    b[8] = (b[8] & 0x3f) | 0x80; // variant 1
    format!(
        "{:02X}{:02X}{:02X}{:02X}-{:02X}{:02X}-{:02X}{:02X}-{:02X}{:02X}-{:02X}{:02X}{:02X}{:02X}{:02X}{:02X}",
        b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13],
        b[14], b[15]
    )
}

fn validity_10y() -> Result<Validity, String> {
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(|e| format!("system time before epoch: {e}"))?;
    let then = now + Duration::from_secs(10 * 365 * 24 * 60 * 60);
    Ok(Validity {
        not_before: Time::GeneralTime(
            GeneralizedTime::from_unix_duration(now)
                .map_err(|e| format!("validity not_before: {e:?}"))?,
        ),
        not_after: Time::GeneralTime(
            GeneralizedTime::from_unix_duration(then)
                .map_err(|e| format!("validity not_after: {e:?}"))?,
        ),
    })
}

/// Build one certificate in the userpref.c shape: serial 0, empty DN,
/// signed by `signer` (the root key). `ca` selects the root shape
/// (BC CA:TRUE, no KeyUsage, self-issued); otherwise the leaf shape
/// (BC CA:FALSE + KeyUsage), with a SubjectKeyIdentifier when
/// `with_skid` is set (the device cert).
fn build_cert(
    subject_spki: SubjectPublicKeyInfoOwned,
    ca: bool,
    with_skid: bool,
    signer: &RsaPrivateKey,
) -> Result<Vec<u8>, String> {
    let skid = if with_skid {
        // RFC 5280 method (1): SHA-1 of the BIT STRING contents.
        // NOT SubjectKeyIdentifier::try_from — that hashes inside
        // x509-cert with the sha1 crate; the digest here comes from
        // the same crate pinned to its software backend
        // (force-soft), and the extension value is the identical
        // 20-byte octet string (eiliash v0.3.10).
        use sha1::Digest as _;
        let spki_ref = subject_spki.owned_to_ref();
        let digest = sha1::Sha1::digest(spki_ref.subject_public_key.raw_bytes());
        Some(SubjectKeyIdentifier(
            x509_cert::der::asn1::OctetString::new(digest.to_vec())
                .map_err(|e| format!("subject key id: {e:?}"))?,
        ))
    } else {
        None
    };
    let profile = if ca {
        Profile::Manual { issuer: None }
    } else {
        Profile::Manual {
            issuer: Some(Name::default()),
        }
    };
    let signing_key = rsa::pkcs1v15::SigningKey::<Sha256>::new(signer.clone());
    let mut builder = CertificateBuilder::new(
        profile,
        SerialNumber::new(&[0]).map_err(|e| format!("serial number: {e:?}"))?,
        validity_10y()?,
        Name::default(),
        subject_spki,
        &signing_key,
    )
    .map_err(|e| format!("certificate builder: {e:?}"))?;
    builder
        .add_extension(&BasicConstraints {
            ca,
            path_len_constraint: None,
        })
        .map_err(|e| format!("basic constraints extension: {e:?}"))?;
    if !ca {
        builder
            .add_extension(&KeyUsage(
                KeyUsages::DigitalSignature | KeyUsages::KeyEncipherment,
            ))
            .map_err(|e| format!("key usage extension: {e:?}"))?;
    }
    if let Some(skid) = &skid {
        builder
            .add_extension(skid)
            .map_err(|e| format!("subject key id extension: {e:?}"))?;
    }
    let cert = builder
        .build()
        .map_err(|e| format!("certificate build: {e:?}"))?;
    cert.to_pem(LineEnding::LF)
        .map(|s| s.into_bytes())
        .map_err(|e| format!("certificate pem: {e:?}"))
}

/// One RSA-2048 key, generated by the rsa crate's own search
/// (RsaPrivateKey::new over OsRng) — the eiliash v0.3.7/v0.3.9
/// field-proven path. Do not swap in a prime search fed by a
/// CPUID-dispatched SIMD RNG (eiliash v0.3.8's SIGILL post-mortem).
/// Output shape: RSA-2048, e = 65537, two primes, PKCS#8 PEM via
/// key_pem below.
fn rsa_key() -> Result<RsaPrivateKey, String> {
    let mut rng = rsa::rand_core::OsRng;
    RsaPrivateKey::new(&mut rng, 2048).map_err(|e| format!("rsa keygen: {e:?}"))
}

fn key_pem(key: &RsaPrivateKey) -> Result<Vec<u8>, String> {
    key.to_pkcs8_pem(LineEnding::LF)
        .map(|s| s.as_bytes().to_vec())
        .map_err(|e| format!("private key pem: {e:?}"))
}

fn spki_of(key: &RsaPublicKey) -> Result<SubjectPublicKeyInfoOwned, String> {
    SubjectPublicKeyInfo::from_key(key.clone()).map_err(|e| format!("subject public key: {e:?}"))
}

/// The device public key as fetched over the wire: a PKCS#1 PEM on
/// the real device (libimobiledevice / idevice both read it as PEM);
/// fall back to PKCS#1 DER if the PEM parse fails.
fn device_public_key(data: &[u8]) -> Result<RsaPublicKey, String> {
    if let Ok(text) = std::str::from_utf8(data) {
        if let Ok(k) = RsaPublicKey::from_pkcs1_pem(text) {
            return Ok(k);
        }
    }
    RsaPublicKey::from_pkcs1_der(data)
        .map_err(|e| format!("DevicePublicKey is neither PKCS#1 PEM nor DER: {e:?}"))
}

/// Rung 3's source: the device public key out of a pairing record's
/// DeviceCertificate. Real records (libimobiledevice's included)
/// carry no standalone DevicePublicKey field — the key lives in the
/// certificate's SPKI. Returns the key plus the bytes to store in
/// the new record's DevicePublicKey field (PKCS#1 DER, a form
/// device_public_key above can re-read).
fn device_key_from_cert(cert_der: &[u8]) -> Result<(RsaPublicKey, Vec<u8>), String> {
    let cert = Certificate::from_der(cert_der)
        .map_err(|e| format!("parse DeviceCertificate: {e:?}"))?;
    let spki = cert.tbs_certificate.subject_public_key_info.clone();
    let spki_der = spki
        .to_der()
        .map_err(|e| format!("encode DeviceCertificate SPKI: {e:?}"))?;
    let key = RsaPublicKey::from_public_key_der(&spki_der)
        .map_err(|e| format!("DeviceCertificate SPKI is not an RSA key: {e:?}"))?;
    let pkcs1 = rsa::pkcs1::EncodeRsaPublicKey::to_pkcs1_der(&key)
        .map_err(|e| format!("encode DevicePublicKey as PKCS#1: {e:?}"))?;
    Ok((key, pkcs1.as_bytes().to_vec()))
}

// ---------------------------------------------------------------------------
// The template device certificate (base TBS + ring re-sign), ported
// from eiliash v0.3.11. Only reached with a base record.

/// One DER TLV header at `off`: (tag, header length, content length).
fn der_tlv(buf: &[u8], off: usize) -> Result<(u8, usize, usize), String> {
    if off + 2 > buf.len() {
        return Err("DER: truncated TLV header".to_string());
    }
    let tag = buf[off];
    let b0 = buf[off + 1];
    if b0 & 0x80 == 0 {
        return Ok((tag, 2, b0 as usize));
    }
    let n = (b0 & 0x7f) as usize;
    if n == 0 || n > 4 || off + 2 + n > buf.len() {
        return Err("DER: bad long-form length".to_string());
    }
    let mut len = 0usize;
    for i in 0..n {
        len = (len << 8) | buf[off + 2 + i] as usize;
    }
    Ok((tag, 2 + n, len))
}

fn der_push_len(out: &mut Vec<u8>, len: usize) {
    if len < 0x80 {
        out.push(len as u8);
    } else if len < 0x100 {
        out.push(0x81);
        out.push(len as u8);
    } else if len < 0x1_0000 {
        out.push(0x82);
        out.push((len >> 8) as u8);
        out.push(len as u8);
    } else {
        out.push(0x83);
        out.push((len >> 16) as u8);
        out.push((len >> 8) as u8);
        out.push(len as u8);
    }
}

/// PEM (64-column base64, LF) — the encoding build_cert's output
/// and libimobiledevice's records both use.
fn pem_encode_certificate(der: &[u8]) -> Vec<u8> {
    const B64: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut enc = String::with_capacity((der.len() + 2) / 3 * 4);
    for chunk in der.chunks(3) {
        let n = (chunk[0] as u32) << 16
            | (*chunk.get(1).unwrap_or(&0) as u32) << 8
            | (*chunk.get(2).unwrap_or(&0) as u32);
        enc.push(B64[(n >> 18) as usize & 63] as char);
        enc.push(B64[(n >> 12) as usize & 63] as char);
        enc.push(if chunk.len() > 1 {
            B64[(n >> 6) as usize & 63] as char
        } else {
            '='
        });
        enc.push(if chunk.len() > 2 {
            B64[n as usize & 63] as char
        } else {
            '='
        });
    }
    let mut out = String::from("-----BEGIN CERTIFICATE-----\n");
    for line in enc.as_bytes().chunks(64) {
        out.push_str(std::str::from_utf8(line).expect("base64 is ascii"));
        out.push('\n');
    }
    out.push_str("-----END CERTIFICATE-----\n");
    out.into_bytes()
}

/// A validity time as the raw ASCII the DER carries
/// (UTCTime YYMMDDHHMMSSZ / GeneralizedTime YYYYMMDDHHMMSSZ).
fn time_ascii(t: &Time) -> Result<String, String> {
    let der = t
        .to_der()
        .map_err(|e| format!("validity time encode: {e:?}"))?;
    let (_, hlen, clen) = der_tlv(&der, 0)?;
    if hlen + clen > der.len() {
        return Err("validity time: truncated".to_string());
    }
    Ok(String::from_utf8_lossy(&der[hlen..hlen + clen]).into_owned())
}

/// The template device certificate: the base certificate's TBS
/// bytes verbatim (sliced out of the DER, never re-encoded),
/// re-signed with the fresh root key through ring, reassembled
/// as SEQUENCE { tbs, sha256WithRSAEncryption algId, BIT STRING
/// signature } and PEM-encoded like build_cert's output.
fn device_cert_from_template(
    base: &BaseRecord,
    root_key: &RsaPrivateKey,
    report: &Reporter,
) -> Result<Vec<u8>, String> {
    let cert_der = &base.device_certificate;
    let (tag, outer_hlen, outer_clen) = der_tlv(cert_der, 0)?;
    if tag != 0x30 || outer_hlen + outer_clen > cert_der.len() {
        return Err("base DeviceCertificate: not a well-formed DER SEQUENCE".to_string());
    }
    let (ttag, tbs_hlen, tbs_clen) = der_tlv(cert_der, outer_hlen)?;
    if ttag != 0x30 || outer_hlen + tbs_hlen + tbs_clen > cert_der.len() {
        return Err("base DeviceCertificate: TBS is not a well-formed SEQUENCE".to_string());
    }
    let tbs = &cert_der[outer_hlen..outer_hlen + tbs_hlen + tbs_clen];
    let parsed = Certificate::from_der(cert_der)
        .map_err(|e| format!("base DeviceCertificate parse: {e:?}"))?;
    let nb = time_ascii(&parsed.tbs_certificate.validity.not_before)?;
    let na = time_ascii(&parsed.tbs_certificate.validity.not_after)?;

    let pkcs8 = root_key
        .to_pkcs8_der()
        .map_err(|e| format!("root key PKCS#8: {e:?}"))?;
    let signer = ring::signature::RsaKeyPair::from_pkcs8(pkcs8.as_bytes())
        .map_err(|e| format!("ring root key: {e:?}"))?;
    let rng = ring::rand::SystemRandom::new();
    let mut sig = vec![0u8; signer.public().modulus_len()];
    signer
        .sign(&ring::signature::RSA_PKCS1_SHA256, &rng, tbs, &mut sig)
        .map_err(|e| format!("ring sign device TBS: {e:?}"))?;
    report.line(format!(
        "[pair] device certificate: template TBS from base ({} bytes, validity {nb}..{na}), re-signed with new root",
        tbs.len()
    ));

    const ALG_ID: &[u8] = &[
        0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x0b, 0x05, 0x00,
    ];
    let mut body = Vec::with_capacity(tbs.len() + ALG_ID.len() + sig.len() + 8);
    body.extend_from_slice(tbs);
    body.extend_from_slice(ALG_ID);
    body.push(0x03);
    der_push_len(&mut body, sig.len() + 1);
    body.push(0x00);
    body.extend_from_slice(&sig);
    let mut der = vec![0x30];
    der_push_len(&mut der, body.len());
    der.extend_from_slice(&body);
    Ok(pem_encode_certificate(&der))
}

struct KeyMaterial {
    root_key_pem: Vec<u8>,
    host_key_pem: Vec<u8>,
    root_cert_pem: Vec<u8>,
    host_cert_pem: Vec<u8>,
    root_key: RsaPrivateKey,
}

fn generate_keys(report: &Reporter) -> Result<KeyMaterial, String> {
    // Root and host keys are independent: search for them in
    // parallel (two threads), one progress line as each lands.
    let root_thread = std::thread::spawn(rsa_key);
    let host_thread = std::thread::spawn(rsa_key);
    let root_key = root_thread
        .join()
        .map_err(|_| "root key generation thread panicked".to_string())??;
    report.line("[pair] root RSA-2048 key ready");
    let host_key = host_thread
        .join()
        .map_err(|_| "host key generation thread panicked".to_string())??;
    report.line("[pair] host RSA-2048 key ready");
    let root_cert_pem = build_cert(spki_of(&RsaPublicKey::from(&root_key))?, true, false, &root_key)?;
    let host_cert_pem = build_cert(
        spki_of(&RsaPublicKey::from(&host_key))?,
        false,
        false,
        &root_key,
    )?;
    Ok(KeyMaterial {
        root_key_pem: key_pem(&root_key)?,
        host_key_pem: key_pem(&host_key)?,
        root_cert_pem,
        host_cert_pem,
        root_key,
    })
}

// ---------------------------------------------------------------------------
// Plaintext lockdown wire helpers (framing identical to eiliash
// diag's std_send_frame / std_recv_dict).

fn send_frame(io: &mut impl Write, dict: &Dictionary) -> Result<(), String> {
    let mut body = Vec::new();
    Value::Dictionary(dict.clone())
        .to_writer_xml(&mut body)
        .map_err(|e| format!("serialize request: {e:?}"))?;
    let mut frame = (body.len() as u32).to_be_bytes().to_vec();
    frame.extend_from_slice(&body);
    io.write_all(&frame).map_err(|e| format!("write: {e:?}"))
}

fn recv_dict(io: &mut impl Read) -> Result<Dictionary, String> {
    let mut hdr = [0u8; 4];
    io.read_exact(&mut hdr).map_err(|e| format!("read header: {e:?}"))?;
    let len = u32::from_be_bytes(hdr);
    if len == 0 || len > MAX_FRAME {
        return Err(format!("implausible frame length {len}"));
    }
    let mut body = vec![0u8; len as usize];
    io.read_exact(&mut body).map_err(|e| format!("read body: {e:?}"))?;
    match Value::from_reader_xml(&body[..]) {
        Ok(Value::Dictionary(d)) => Ok(d),
        Ok(other) => Err(format!("response is not a dictionary: {other:?}")),
        Err(e) => Err(format!("parse: {e:?}")),
    }
}

fn request_dict(pairs: &[(&str, Value)]) -> Dictionary {
    let mut d = Dictionary::new();
    d.insert("Label".to_string(), Value::String(LABEL.to_string()));
    for (k, v) in pairs {
        d.insert(k.to_string(), v.clone());
    }
    d
}

fn get_value(io: &mut StdTcpStream, key: &str) -> Result<Option<Value>, String> {
    let req = request_dict(&[
        ("Request", Value::String("GetValue".to_string())),
        ("Key", Value::String(key.to_string())),
    ]);
    send_frame(io, &req)?;
    let resp = recv_dict(io)?;
    if let Some(e) = resp.get("Error") {
        return Err(format!("GetValue {key}: device replied Error {e:?}"));
    }
    Ok(resp.get("Value").cloned())
}

/// Keyless GetValue: no Key, no Domain — the device answers with
/// its full value table as one dictionary (the read pymobiledevice3
/// performs in _initialize before it ever names a key).
fn get_value_table(io: &mut StdTcpStream) -> Result<Dictionary, String> {
    let req = request_dict(&[("Request", Value::String("GetValue".to_string()))]);
    send_frame(io, &req)?;
    let resp = recv_dict(io)?;
    if let Some(e) = resp.get("Error") {
        return Err(format!("keyless GetValue: device replied Error {e:?}"));
    }
    match resp.get("Value") {
        Some(Value::Dictionary(d)) => Ok(d.clone()),
        other => Err(format!(
            "keyless GetValue: Value = {other:?}, expected a dictionary"
        )),
    }
}

fn get_string(io: &mut StdTcpStream, key: &str) -> Result<Option<String>, String> {
    match get_value(io, key)? {
        Some(Value::String(s)) if !s.is_empty() => Ok(Some(s)),
        _ => Ok(None),
    }
}

/// Connect and run the QueryType prologue, checking the reply's
/// Type really names the lockdown service.
fn open_checked(
    addr: IpAddr,
    port: u16,
    report: &Reporter,
) -> Result<StdTcpStream, (i32, String)> {
    let mut io = match StdTcpStream::connect_timeout(&(addr, port).into(), CONNECT_TIMEOUT) {
        Ok(s) => s,
        Err(e) => return Err((3, format!("connect {addr}:{port}: {e:?}"))),
    };
    let _ = io.set_read_timeout(Some(IO_TIMEOUT));
    let _ = io.set_write_timeout(Some(IO_TIMEOUT));
    report.line(format!("[pair] connect {addr}:{port}: ok"));
    let q = request_dict(&[("Request", Value::String("QueryType".to_string()))]);
    send_frame(&mut io, &q).map_err(|e| (4, e))?;
    let resp = recv_dict(&mut io).map_err(|e| (4, e))?;
    match resp.get("Type") {
        Some(Value::String(t)) if t == "com.apple.mobile.lockdown" => Ok(io),
        other => Err((
            4,
            format!("QueryType reply Type = {other:?}, expected \"com.apple.mobile.lockdown\""),
        )),
    }
}

// ---------------------------------------------------------------------------
// The device-public-key fetch chain (eiliash v0.3.8 rungs 1-3; rung 4
// not ported — see the module doc). Every rung reports its own
// outcome; the first rung that lands a parsable key wins.

struct FetchedKey {
    key: RsaPublicKey,
    /// The bytes to store in the new record's DevicePublicKey field.
    data: Vec<u8>,
}

fn fetch_device_key(
    addr: IpAddr,
    port: u16,
    base: Option<&BaseRecord>,
    report: &Reporter,
) -> Result<FetchedKey, (i32, String)> {
    // Rungs 1-2 share one plaintext connection.
    let mut io = open_checked(addr, port, report)?;

    // Rung 1: named GetValue (the v0.3.7 path).
    match get_value(&mut io, "DevicePublicKey") {
        Ok(Some(Value::Data(d))) => match device_public_key(&d) {
            Ok(k) => {
                report.line(format!(
                    "[pair] key fetch rung 1 (named GetValue DevicePublicKey): ok ({} bytes)",
                    d.len()
                ));
                return Ok(FetchedKey { key: k, data: d });
            }
            Err(e) => report.line(format!(
                "[pair] key fetch rung 1 (named GetValue DevicePublicKey): unparsable key: {e}"
            )),
        },
        Ok(other) => report.line(format!(
            "[pair] key fetch rung 1 (named GetValue DevicePublicKey): no data value (Value = {other:?})"
        )),
        Err(e) => report.line(format!(
            "[pair] key fetch rung 1 (named GetValue DevicePublicKey): failed: {e}"
        )),
    }

    // Rung 2: keyless GetValue — pick the key out of the full table.
    match get_value_table(&mut io) {
        Ok(table) => match table.get("DevicePublicKey") {
            Some(Value::Data(d)) => match device_public_key(d) {
                Ok(k) => {
                    report.line(format!(
                        "[pair] key fetch rung 2 (keyless GetValue table): ok ({} bytes)",
                        d.len()
                    ));
                    return Ok(FetchedKey {
                        key: k,
                        data: d.clone(),
                    });
                }
                Err(e) => report.line(format!(
                    "[pair] key fetch rung 2 (keyless GetValue table): unparsable key: {e}"
                )),
            },
            other => report.line(format!(
                "[pair] key fetch rung 2 (keyless GetValue table): no DevicePublicKey data in table (entry = {other:?})"
            )),
        },
        Err(e) => report.line(format!(
            "[pair] key fetch rung 2 (keyless GetValue table): failed: {e}"
        )),
    }
    drop(io);

    if let Some(base) = base {
        // Rung 3: the base record's DeviceCertificate carries the
        // device key in its SPKI — no wire at all.
        match device_key_from_cert(&base.device_certificate) {
            Ok((k, d)) => {
                report.line(format!(
                    "[pair] key fetch rung 3 (base file DeviceCertificate SPKI): ok ({} bytes)",
                    d.len()
                ));
                return Ok(FetchedKey { key: k, data: d });
            }
            Err(e) => report.line(format!(
                "[pair] key fetch rung 3 (base file DeviceCertificate SPKI): failed: {e}"
            )),
        }
    }

    Err((
        4,
        "device public key: every fetch rung failed (see the rung lines above)".to_string(),
    ))
}

// ---------------------------------------------------------------------------
// The pair run itself. Error codes mirror eiliash pair's exit codes:
// 2 base/output problems, 3 connect, 4 protocol / device refusal,
// 5 trust-wait timeout, 6 self-verification failure.

fn pair_on_connection(
    io: &mut StdTcpStream,
    keys: &KeyMaterial,
    host_id: &str,
    fetched: &FetchedKey,
    base: Option<&BaseRecord>,
    report: &Reporter,
) -> Result<Vec<u8>, (i32, String)> {
    let bad = |e: String| (4, e);

    // The record's host-side values. SystemBUID is a host-side
    // identifier in all three reference stacks (usbmuxd's BUID /
    // a stored UUID), never a device GetValue: reuse the base
    // record's, or mint one and store it in the new record.
    let (system_buid, buid_src) = match base {
        Some(b) => (b.system_buid.clone(), "from base pairing file"),
        None => (new_uuid(), "generated (no base file)"),
    };
    // WiFiAddress: a plaintext fetch on this connection (after the
    // key, before Pair — the order libimobiledevice insists on);
    // then the base record's stored value; else the empty string
    // the parser accepts.
    let wifi_mac = get_string(io, "WiFiAddress")
        .ok()
        .flatten()
        .or_else(|| {
            base.map(|b| b.wifi_mac_address.clone())
                .filter(|s| !s.is_empty())
        })
        .unwrap_or_default();
    // UDID is not fetched before pairing (the project's own
    // 2026-10-12 EiliStore lesson: it draws GetProhibited and the
    // ceremony does not need it); reuse the base record's or omit
    // the field.
    let udid = base.and_then(|b| b.udid.clone());
    report.line(format!(
        "[pair] device values: SystemBUID {system_buid} ({buid_src}), WiFiMACAddress {}, UDID {}",
        if wifi_mac.is_empty() { "(none)" } else { &wifi_mac },
        udid.as_deref().unwrap_or("(none)")
    ));

    // Produce the device certificate (template re-sign with a
    // base record, assembled from scratch without one) and
    // assemble the record (this is the exact dict that gets
    // saved, minus the private keys for the wire copy).
    report.line("[pair] building device certificate");
    let device_cert_pem = match base {
        // Template path: the base certificate's TBS re-signed with
        // the new root. A failure here aborts the pair — no silent
        // fallback to the assembled path, so a field verdict never
        // mixes the two constructions.
        Some(b) => device_cert_from_template(b, &keys.root_key, report).map_err(bad)?,
        None => {
            report.line("[pair] device certificate: assembled (no base file)");
            build_cert(
                spki_of(&fetched.key).map_err(bad)?,
                false,
                true,
                &keys.root_key,
            )
            .map_err(bad)?
        }
    };
    report.line(format!(
        "[pair] device certificate built ({} bytes)",
        device_cert_pem.len()
    ));
    let mut record = Dictionary::new();
    record.insert(
        "DeviceCertificate".to_string(),
        Value::Data(device_cert_pem),
    );
    record.insert(
        "DevicePublicKey".to_string(),
        Value::Data(fetched.data.clone()),
    );
    record.insert(
        "HostCertificate".to_string(),
        Value::Data(keys.host_cert_pem.clone()),
    );
    record.insert("HostID".to_string(), Value::String(host_id.to_string()));
    record.insert(
        "RootCertificate".to_string(),
        Value::Data(keys.root_cert_pem.clone()),
    );
    record.insert("SystemBUID".to_string(), Value::String(system_buid));
    record.insert("WiFiMACAddress".to_string(), Value::String(wifi_mac));
    if let Some(u) = &udid {
        record.insert("UDID".to_string(), Value::String(u.clone()));
    }

    let mut options = Dictionary::new();
    options.insert(
        "ExtendedPairingErrors".to_string(),
        Value::Boolean(true),
    );
    let req = request_dict(&[
        ("Request", Value::String("Pair".to_string())),
        ("PairRecord", Value::Dictionary(record.clone())),
        ("ProtocolVersion", Value::String("2".to_string())),
        ("PairingOptions", Value::Dictionary(options)),
    ]);
    let mut rec_buf: Vec<u8> = Vec::new();
    plist::to_writer_binary(&mut rec_buf, &Value::Dictionary(record.clone()))
        .map_err(|e| bad(format!("serialize pair record: {e:?}")))?;
    report.line(format!("[pair] pair record assembled ({} bytes)", rec_buf.len()));
    report.line("[pair] sending Pair");

    // Send Pair; waiting states re-send until the deadline.
    let escrow_bag: Vec<u8> = {
        let deadline = Instant::now() + PAIR_WAIT_TOTAL;
        loop {
            send_frame(io, &req).map_err(bad)?;
            let resp = recv_dict(io).map_err(bad)?;
            match resp.get("Error") {
                None => match resp.get("EscrowBag") {
                    Some(Value::Data(b)) => break b.clone(),
                    other => {
                        let mut keys_seen: Vec<&String> = resp.keys().collect();
                        keys_seen.sort();
                        return Err(bad(format!(
                            "Pair reply has no Error but EscrowBag = {other:?} (reply keys: {keys_seen:?})"
                        )));
                    }
                },
                Some(Value::String(name))
                    if name == "PairingDialogResponsePending" || name == "PasswordProtected" =>
                {
                    if Instant::now() >= deadline {
                        return Err((
                            5,
                            format!(
                                "device still waiting after {}s (last state: {name})",
                                PAIR_WAIT_TOTAL.as_secs()
                            ),
                        ));
                    }
                    report.line(format!("[pair] waiting: {name}"));
                    std::thread::sleep(PAIR_RETRY_EVERY);
                }
                Some(other) => {
                    return Err(bad(format!("Pair: device replied Error {other:?}")));
                }
            }
        }
    };
    report.line(format!("[pair] device accepted; EscrowBag {} bytes", escrow_bag.len()));

    // Complete the record and hand it to the caller as XML plist
    // bytes (the app persists it; this crate writes no files).
    record.insert("EscrowBag".to_string(), Value::Data(escrow_bag));
    record.insert(
        "HostPrivateKey".to_string(),
        Value::Data(keys.host_key_pem.clone()),
    );
    record.insert(
        "RootPrivateKey".to_string(),
        Value::Data(keys.root_key_pem.clone()),
    );
    let mut buf: Vec<u8> = Vec::new();
    plist::to_writer_xml(&mut buf, &Value::Dictionary(record))
        .map_err(|e| (2, format!("serialize pairing file: {e:?}")))?;

    // Self-verification: re-parse the exact bytes the caller will
    // store and run the same consistency checks eiliash runs
    // before it calls a written file good (HostID round-trip,
    // EscrowBag present, and the phase-0 verdict: the host
    // certificate's SPKI must be the SPKI of the host private key).
    self_check(&buf, host_id).map_err(|e| (6, format!("self-verify: {e}")))?;
    report.line(format!("[pair] OK: generated pairing record ({} bytes)", buf.len()));
    Ok(buf)
}

/// The post-generation self-check, mirroring eiliash's reload +
/// diag::pairing_self_check verdict (MATCH required).
fn self_check(xml: &[u8], host_id: &str) -> Result<(), String> {
    use rsa::pkcs8::DecodePrivateKey as _;
    use x509_cert::der::DecodePem as _;
    let dict = match Value::from_reader_xml(&xml[..]) {
        Ok(Value::Dictionary(d)) => d,
        Ok(other) => return Err(format!("reloaded record is not a dictionary: {other:?}")),
        Err(e) => return Err(format!("reload generated record: {e:?}")),
    };
    match dict.get("HostID") {
        Some(Value::String(h)) if h == host_id => {}
        other => return Err(format!("HostID mismatch after reload (found {other:?})")),
    }
    match dict.get("EscrowBag") {
        Some(Value::Data(b)) if !b.is_empty() => {}
        _ => return Err("EscrowBag missing after reload".to_string()),
    }
    let cert_pem = match dict.get("HostCertificate") {
        Some(Value::Data(d)) => d.clone(),
        _ => return Err("HostCertificate missing after reload".to_string()),
    };
    let key_pem = match dict.get("HostPrivateKey") {
        Some(Value::Data(d)) => d.clone(),
        _ => return Err("HostPrivateKey missing after reload".to_string()),
    };
    let cert_text = std::str::from_utf8(&cert_pem)
        .map_err(|_| "HostCertificate is not PEM text".to_string())?;
    let cert = Certificate::from_pem(cert_text)
        .map_err(|e| format!("parse HostCertificate: {e:?}"))?;
    let cert_spki = cert
        .tbs_certificate
        .subject_public_key_info
        .to_der()
        .map_err(|e| format!("encode HostCertificate SPKI: {e:?}"))?;
    let key_text = std::str::from_utf8(&key_pem)
        .map_err(|_| "HostPrivateKey is not PEM text".to_string())?;
    let priv_key = RsaPrivateKey::from_pkcs8_pem(key_text)
        .map_err(|e| format!("parse HostPrivateKey: {e:?}"))?;
    let key_spki = spki_of(&RsaPublicKey::from(&priv_key))?
        .to_der()
        .map_err(|e| format!("encode HostPrivateKey SPKI: {e:?}"))?;
    if cert_spki != key_spki {
        return Err("pairing self-check verdict MISMATCH, not MATCH".to_string());
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// The whole run, returning the minted record's XML plist bytes.

fn run_pair(
    addr: IpAddr,
    port: u16,
    base: Option<&BaseRecord>,
    report: &Reporter,
) -> Result<Vec<u8>, (i32, String)> {
    if let Some(b) = base {
        report.line(format!(
            "[pair] base pairing: (HostID {}, SystemBUID {})",
            b.host_id, b.system_buid
        ));
    }

    report.line("[pair] generating root + host RSA-2048 key material");
    let keys = match generate_keys(report) {
        Ok(k) => k,
        Err(e) => {
            return Err((4, format!("key generation: {e}")));
        }
    };
    let host_id = new_uuid();
    report.line(format!("[pair] HostID {host_id}"));

    let fetched = fetch_device_key(addr, port, base, report)?;

    // The Pair request goes over its own fresh plaintext connection,
    // whatever rung produced the key.
    let mut io = open_checked(addr, port, report)?;
    pair_on_connection(&mut io, &keys, &host_id, &fetched, base, report)
}

// ---------------------------------------------------------------------------
// C FFI (see include/rust_pair.h for the contract).

use std::ffi::{c_char, c_void, CStr, CString};

#[repr(C)]
pub struct RustPairBuffer {
    pub data: *mut u8,
    pub len: usize,
}

fn set_error(out_error: *mut *mut c_char, msg: &str) {
    if out_error.is_null() {
        return;
    }
    if let Ok(c) = CString::new(msg) {
        unsafe { *out_error = c.into_raw() };
    }
}

/// # Safety
/// All pointers must follow the contract in rust_pair.h: `host` a
/// NUL-terminated UTF-8 string naming an IPv4 address; `base_plist`
/// either NULL (no base record) or `base_plist_len` readable bytes;
/// `out_plist` / `out_error` either NULL or writable out-slots.
#[no_mangle]
pub unsafe extern "C" fn rust_pair_generate(
    host: *const c_char,
    port: u16,
    base_plist: *const u8,
    base_plist_len: usize,
    status_cb: Option<extern "C" fn(*const c_char, *mut c_void)>,
    status_ctx: *mut c_void,
    out_plist: *mut RustPairBuffer,
    out_error: *mut *mut c_char,
) -> i32 {
    if host.is_null() || (base_plist.is_null() && base_plist_len > 0) {
        set_error(out_error, "invalid argument: null pointer");
        return -2;
    }
    let host_str = match CStr::from_ptr(host).to_str() {
        Ok(s) => s,
        Err(_) => {
            set_error(out_error, "invalid argument: host is not UTF-8");
            return -2;
        }
    };
    let addr: IpAddr = match host_str.parse() {
        Ok(a) => a,
        Err(_) => {
            set_error(out_error, "invalid argument: host is not an IP address");
            return -2;
        }
    };
    let base = if base_plist.is_null() {
        None
    } else {
        let bytes = std::slice::from_raw_parts(base_plist, base_plist_len);
        match parse_base_record(bytes) {
            Ok(b) => Some(b),
            Err(e) => {
                set_error(out_error, &format!("base pairing data: {e}"));
                return 2;
            }
        }
    };
    let report = Reporter {
        cb: status_cb,
        ctx: status_ctx,
    };
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        run_pair(addr, port, base.as_ref(), &report)
    }));
    match result {
        Ok(Ok(xml)) => {
            if !out_plist.is_null() {
                let mut boxed = xml.into_boxed_slice();
                let ptr = boxed.as_mut_ptr();
                let len = boxed.len();
                std::mem::forget(boxed);
                *out_plist = RustPairBuffer { data: ptr, len };
            }
            0
        }
        Ok(Err((code, msg))) => {
            set_error(out_error, &msg);
            code
        }
        Err(_) => {
            set_error(out_error, "rust_pair_generate: internal panic");
            -1
        }
    }
}

/// # Safety
/// `buffer` must be NULL or a buffer previously filled by
/// rust_pair_generate and not yet freed.
#[no_mangle]
pub unsafe extern "C" fn rust_pair_free_buffer(buffer: *mut RustPairBuffer) {
    if buffer.is_null() {
        return;
    }
    let b = &mut *buffer;
    if !b.data.is_null() && b.len > 0 {
        let _ = Box::from_raw(std::slice::from_raw_parts_mut(b.data, b.len));
        b.data = std::ptr::null_mut();
        b.len = 0;
    }
}

/// # Safety
/// `s` must be NULL or a string previously returned via out_error.
#[no_mangle]
pub unsafe extern "C" fn rust_pair_free_string(s: *mut c_char) {
    if !s.is_null() {
        let _ = CString::from_raw(s);
    }
}

// ---------------------------------------------------------------------------
// Tests: a mock plaintext lockdownd on 127.0.0.1. The no-base test
// exercises rung 1 + the assembled device certificate; the base
// test exercises the GetProhibited refusal, rung 3, and the
// template (TBS re-sign) device certificate.

#[cfg(test)]
mod tests {
    use super::*;
    use rsa::pkcs1::EncodeRsaPublicKey;
    use std::net::TcpListener;
    use std::sync::{Arc, Mutex};

    fn read_frame(s: &mut StdTcpStream) -> Dictionary {
        let mut hdr = [0u8; 4];
        s.read_exact(&mut hdr).unwrap();
        let len = u32::from_be_bytes(hdr) as usize;
        let mut body = vec![0u8; len];
        s.read_exact(&mut body).unwrap();
        match Value::from_reader_xml(&body[..]).unwrap() {
            Value::Dictionary(d) => d,
            other => panic!("not a dict: {other:?}"),
        }
    }

    fn write_frame(s: &mut StdTcpStream, pairs: &[(&str, Value)]) {
        let mut d = Dictionary::new();
        for (k, v) in pairs {
            d.insert(k.to_string(), v.clone());
        }
        send_frame(s, &d).unwrap();
    }

    struct Mock {
        port: u16,
        pair_record: Arc<Mutex<Option<Dictionary>>>,
    }

    fn spawn_mock(device_key: RsaPublicKey, prohibit_named: bool) -> Mock {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let pair_record: Arc<Mutex<Option<Dictionary>>> = Arc::new(Mutex::new(None));
        let slot = pair_record.clone();
        std::thread::spawn(move || {
            let pem = device_key
                .to_pkcs1_pem(LineEnding::LF)
                .unwrap()
                .as_bytes()
                .to_vec();
            // Connection 1: the key-fetch rungs.
            let (mut s, _) = listener.accept().unwrap();
            let q = read_frame(&mut s);
            assert_eq!(q.get("Request"), Some(&Value::String("QueryType".into())));
            write_frame(&mut s, &[("Type", Value::String("com.apple.mobile.lockdown".into()))]);
            let g = read_frame(&mut s);
            assert_eq!(g.get("Request"), Some(&Value::String("GetValue".into())));
            if prohibit_named {
                write_frame(&mut s, &[("Error", Value::String("GetProhibited".into()))]);
                let g2 = read_frame(&mut s);
                assert!(g2.get("Key").is_none(), "rung 2 must be keyless");
                write_frame(&mut s, &[("Value", Value::Dictionary(Dictionary::new()))]);
            } else {
                write_frame(&mut s, &[("Value", Value::Data(pem))]);
            }
            drop(s);
            // Connection 2: WiFiAddress fetch, then Pair.
            let (mut s, _) = listener.accept().unwrap();
            let _q = read_frame(&mut s);
            write_frame(&mut s, &[("Type", Value::String("com.apple.mobile.lockdown".into()))]);
            let w = read_frame(&mut s);
            assert_eq!(w.get("Key"), Some(&Value::String("WiFiAddress".into())));
            write_frame(&mut s, &[("Value", Value::String("aa:bb:cc:dd:ee:ff".into()))]);
            let p = read_frame(&mut s);
            assert_eq!(p.get("Request"), Some(&Value::String("Pair".into())));
            if let Some(Value::Dictionary(rec)) = p.get("PairRecord") {
                *slot.lock().unwrap() = Some(rec.clone());
            } else {
                panic!("Pair request carries no PairRecord dictionary");
            }
            write_frame(&mut s, &[("EscrowBag", Value::Data(vec![7u8; 32]))]);
        });
        Mock { port, pair_record }
    }

    extern "C" fn collect(line: *const c_char, ctx: *mut c_void) {
        let v = unsafe { &*(ctx as *const Mutex<Vec<String>>) };
        let s = unsafe { CStr::from_ptr(line) }.to_string_lossy().into_owned();
        v.lock().unwrap().push(s);
    }

    fn reporter(lines: &Mutex<Vec<String>>) -> Reporter {
        Reporter {
            cb: Some(collect),
            ctx: lines as *const Mutex<Vec<String>> as *mut c_void,
        }
    }

    fn parse_record(xml: &[u8]) -> Dictionary {
        match Value::from_reader_xml(&xml[..]).unwrap() {
            Value::Dictionary(d) => d,
            other => panic!("record is not a dict: {other:?}"),
        }
    }

    fn tbs_of(cert_der: &[u8]) -> Vec<u8> {
        let (_, oh, oc) = der_tlv(cert_der, 0).unwrap();
        assert!(oh + oc <= cert_der.len());
        let (_, th, tc) = der_tlv(cert_der, oh).unwrap();
        cert_der[oh..oh + th + tc].to_vec()
    }

    #[test]
    fn pair_no_base_rung1_assembled() {
        let device_key = rsa_key().unwrap();
        let mock = spawn_mock(device_key.to_public_key().clone(), false);
        let lines = Mutex::new(Vec::new());
        let xml = run_pair("127.0.0.1".parse().unwrap(), mock.port, None, &reporter(&lines))
            .expect("pair must succeed against the mock");
        let rec = parse_record(&xml);
        assert_eq!(
            rec.get("EscrowBag"),
            Some(&Value::Data(vec![7u8; 32])),
            "record must carry the mock's EscrowBag"
        );
        assert_eq!(
            rec.get("WiFiMACAddress"),
            Some(&Value::String("aa:bb:cc:dd:ee:ff".into()))
        );
        assert!(matches!(rec.get("HostPrivateKey"), Some(Value::Data(_))));
        assert!(matches!(rec.get("RootPrivateKey"), Some(Value::Data(_))));
        let wire = mock.pair_record.lock().unwrap().clone().expect("Pair seen");
        assert!(wire.get("HostPrivateKey").is_none(), "wire record must omit private keys");
        assert!(wire.get("RootPrivateKey").is_none());
        // The assembled device certificate must carry the device key.
        let cert_pem = match wire.get("DeviceCertificate") {
            Some(Value::Data(d)) => d.clone(),
            other => panic!("no DeviceCertificate: {other:?}"),
        };
        let der = normalize_cert_der(&cert_pem).unwrap();
        let (k, _) = device_key_from_cert(&der).unwrap();
        assert_eq!(k, device_key.to_public_key());
        let text = lines.lock().unwrap().join("\n");
        assert!(text.contains("rung 1"), "status lines:\n{text}");
        assert!(text.contains("assembled (no base file)"), "status lines:\n{text}");
    }

    #[test]
    fn pair_with_base_rung3_template() {
        let device_key = rsa_key().unwrap();
        let base_root = rsa_key().unwrap();
        let base_cert_pem = build_cert(
            spki_of(&device_key.to_public_key()).unwrap(),
            false,
            true,
            &base_root,
        )
        .unwrap();
        let mut base_dict = Dictionary::new();
        base_dict.insert("HostID".into(), Value::String("BASE-HOST-ID".into()));
        base_dict.insert("SystemBUID".into(), Value::String("BASE-BUID".into()));
        base_dict.insert("WiFiMACAddress".into(), Value::String("11:22:33:44:55:66".into()));
        base_dict.insert("UDID".into(), Value::String("test-udid".into()));
        base_dict.insert("DeviceCertificate".into(), Value::Data(base_cert_pem.clone()));
        let mut base_xml = Vec::new();
        plist::to_writer_xml(&mut base_xml, &Value::Dictionary(base_dict)).unwrap();
        let base = parse_base_record(&base_xml).unwrap();

        let mock = spawn_mock(device_key.to_public_key().clone(), true);
        let lines = Mutex::new(Vec::new());
        let xml = run_pair(
            "127.0.0.1".parse().unwrap(),
            mock.port,
            Some(&base),
            &reporter(&lines),
        )
        .expect("pair must succeed via rung 3 + template");
        let rec = parse_record(&xml);
        assert_eq!(
            rec.get("SystemBUID"),
            Some(&Value::String("BASE-BUID".into())),
            "SystemBUID must be reused from the base record"
        );
        assert_eq!(rec.get("UDID"), Some(&Value::String("test-udid".into())));
        // Template path: the new device certificate's TBS must be
        // byte-identical to the base certificate's TBS.
        let new_cert_pem = match rec.get("DeviceCertificate") {
            Some(Value::Data(d)) => d.clone(),
            other => panic!("no DeviceCertificate: {other:?}"),
        };
        let new_der = normalize_cert_der(&new_cert_pem).unwrap();
        let base_der = normalize_cert_der(&base_cert_pem).unwrap();
        assert_eq!(tbs_of(&new_der), tbs_of(&base_der), "template TBS must be verbatim");
        assert_ne!(new_der, base_der, "re-signing must change the signature");
        let text = lines.lock().unwrap().join("\n");
        assert!(text.contains("rung 1 (named GetValue DevicePublicKey): failed"), "lines:\n{text}");
        assert!(text.contains("rung 3"), "status lines:\n{text}");
        assert!(text.contains("template TBS from base"), "status lines:\n{text}");
    }
}
