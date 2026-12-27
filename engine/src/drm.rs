//! Widevine L3 DRM pipeline (pywidevine-compatible wire protocol) + CENC decrypt.
//!
//! Scope: software CDM devices (L3) only. Hardware-backed DRM (Widevine L1,
//! FairPlay, PlayReady SL3000) cannot be decrypted by a software CDM; this
//! module implements the parts that can be done with a WVD device:
//!   1. parse a `.wvd` (device type, security level, RSA key, client id)
//!   2. parse PSSH (box or raw WidevineCencHeader)
//!   3. build a signed LicenseRequest (SignedMessage) challenge
//!   4. parse a LICENSE SignedMessage, derive session keys, verify HMAC,
//!      decrypt the content keys
//!   5. decrypt CENC media with the extracted key via FFmpeg
//!
//! Nothing here embeds a CDM key or a license server URL.

use std::collections::HashSet;
use std::process::{Command, Stdio};
use std::sync::OnceLock;

use aes::cipher::generic_array::GenericArray;
use aes::cipher::{
    block_padding::Pkcs7, BlockDecrypt, BlockDecryptMut, BlockEncrypt, BlockEncryptMut,
    KeyInit, KeyIvInit,
};
use aes::{Aes128, Aes192, Aes256};
use cbc::{Decryptor, Encryptor};
use cmac::Cmac;
use hmac::{Hmac, Mac};
use rand::rngs::OsRng;
use rand::RngCore;
use rsa::pkcs1::DecodeRsaPrivateKey;
use rsa::pkcs8::DecodePrivateKey;
use rsa::pss::{BlindedSigningKey, Signature as PssSignature, VerifyingKey as PssVerifyingKey};
use rsa::signature::{RandomizedSigner, SignatureEncoding, Verifier};
use rsa::traits::PublicKeyParts;
use rsa::{Oaep, RsaPrivateKey, RsaPublicKey};
use sha1::Sha1;
use sha2::Sha256;

use crate::json::escape;

pub const WIDEVINE_SYSTEM_ID: [u8; 16] = [
    0xed, 0xef, 0x8b, 0xa9, 0x79, 0xd6, 0x4a, 0xce, 0xa3, 0xc8, 0x27, 0xdc, 0xd5, 0x1d, 0x21, 0xed,
];

/// PlayReady system id (`9a04f079-9840-4286-ab92-e65be0885f95`).
pub const PLAYREADY_SYSTEM_ID: [u8; 16] = [
    0x9a, 0x04, 0xf0, 0x79, 0x98, 0x40, 0x42, 0x86, 0xab, 0x92, 0xe6, 0x5b, 0xe0, 0x88, 0x5f, 0x95,
];

/// Apple FairPlay Streaming system id (`94ce86fb-07ff-4f43-adb8-93d2fa968ca2`).
pub const FAIRPLAY_SYSTEM_ID: [u8; 16] = [
    0x94, 0xce, 0x86, 0xfb, 0x07, 0xff, 0x4f, 0x43, 0xad, 0xb8, 0x93, 0xd2, 0xfa, 0x96, 0x8c, 0xa2,
];

pub fn uuid_string(id: &[u8; 16]) -> String {
    format!(
        "{:02x}{:02x}{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}{:02x}{:02x}{:02x}{:02x}",
        id[0], id[1], id[2], id[3], id[4], id[5], id[6], id[7], id[8], id[9], id[10], id[11], id[12], id[13], id[14], id[15]
    )
}

// ---------------------------------------------------------------------------
// Minimal protobuf wire format (proto2, only what Widevine needs)
// ---------------------------------------------------------------------------

pub mod pb {
    #[derive(Debug, Clone)]
    pub enum Wire<'a> {
        Varint(u64),
        Bytes(&'a [u8]),
        Fixed32(u32),
        Fixed64(u64),
    }

    pub struct Writer {
        pub buf: Vec<u8>,
    }

    impl Writer {
        pub fn new() -> Self {
            Writer { buf: Vec::new() }
        }

        pub fn raw_varint(&mut self, mut v: u64) {
            loop {
                let mut b = (v & 0x7f) as u8;
                v >>= 7;
                if v != 0 {
                    b |= 0x80;
                }
                self.buf.push(b);
                if v == 0 {
                    break;
                }
            }
        }

        pub fn varint(&mut self, field: u32, v: u64) {
            self.raw_varint(((field as u64) << 3) | 0);
            self.raw_varint(v);
        }

        pub fn bytes(&mut self, field: u32, data: &[u8]) {
            self.raw_varint(((field as u64) << 3) | 2);
            self.raw_varint(data.len() as u64);
            self.buf.extend_from_slice(data);
        }

        pub fn into_vec(self) -> Vec<u8> {
            self.buf
        }
    }

    pub struct Reader<'a> {
        data: &'a [u8],
        pos: usize,
    }

    impl<'a> Reader<'a> {
        pub fn new(data: &'a [u8]) -> Self {
            Reader { data, pos: 0 }
        }

        fn read_varint(&mut self) -> Result<u64, String> {
            let mut result: u64 = 0;
            let mut shift = 0u32;
            loop {
                if self.pos >= self.data.len() {
                    return Err("truncated varint".into());
                }
                let b = self.data[self.pos];
                self.pos += 1;
                if shift >= 64 {
                    return Err("varint too long".into());
                }
                result |= ((b & 0x7f) as u64) << shift;
                if b & 0x80 == 0 {
                    return Ok(result);
                }
                shift += 7;
            }
        }

        pub fn next(&mut self) -> Result<Option<(u32, Wire<'a>)>, String> {
            if self.pos >= self.data.len() {
                return Ok(None);
            }
            let key = self.read_varint()?;
            let field = (key >> 3) as u32;
            let wire_type = (key & 7) as u8;
            let value = match wire_type {
                0 => Wire::Varint(self.read_varint()?),
                2 => {
                    let len = self.read_varint()? as usize;
                    if self.pos.checked_add(len).map_or(true, |end| end > self.data.len()) {
                        return Err("truncated length-delimited field".into());
                    }
                    let slice = &self.data[self.pos..self.pos + len];
                    self.pos += len;
                    Wire::Bytes(slice)
                }
                1 => {
                    if self.pos + 8 > self.data.len() {
                        return Err("truncated fixed64".into());
                    }
                    let mut arr = [0u8; 8];
                    arr.copy_from_slice(&self.data[self.pos..self.pos + 8]);
                    self.pos += 8;
                    Wire::Fixed64(u64::from_le_bytes(arr))
                }
                5 => {
                    if self.pos + 4 > self.data.len() {
                        return Err("truncated fixed32".into());
                    }
                    let mut arr = [0u8; 4];
                    arr.copy_from_slice(&self.data[self.pos..self.pos + 4]);
                    self.pos += 4;
                    Wire::Fixed32(u32::from_le_bytes(arr))
                }
                other => return Err(format!("unsupported protobuf wire type {other}")),
            };
            Ok(Some((field, value)))
        }
    }

    pub fn as_bytes<'a>(w: Wire<'a>) -> Result<&'a [u8], String> {
        match w {
            Wire::Bytes(b) => Ok(b),
            _ => Err("expected bytes field".into()),
        }
    }

    pub fn as_varint(w: Wire) -> Result<u64, String> {
        match w {
            Wire::Varint(v) => Ok(v),
            _ => Err("expected varint field".into()),
        }
    }
}

// ---------------------------------------------------------------------------
// Hex / base64 helpers
// ---------------------------------------------------------------------------

pub fn hex_encode(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        out.push_str(&format!("{:02x}", b));
    }
    out
}

pub fn hex_decode(text: &str) -> Result<Vec<u8>, String> {
    let t: String = text.chars().filter(|c| !c.is_whitespace()).collect();
    let t = t.strip_prefix("0x").unwrap_or(&t).to_string();
    if t.len() % 2 != 0 {
        return Err("hex string has odd length".into());
    }
    let bytes = t.as_bytes();
    let mut out = Vec::with_capacity(t.len() / 2);
    for i in (0..bytes.len()).step_by(2) {
        let hi = (bytes[i] as char).to_digit(16).ok_or_else(|| "invalid hex".to_string())?;
        let lo = (bytes[i + 1] as char).to_digit(16).ok_or_else(|| "invalid hex".to_string())?;
        out.push(((hi << 4) | lo) as u8);
    }
    Ok(out)
}

pub fn base64_encode(data: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity((data.len() + 2) / 3 * 4);
    for chunk in data.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = *chunk.get(1).unwrap_or(&0) as u32;
        let b2 = *chunk.get(2).unwrap_or(&0) as u32;
        let triple = (b0 << 16) | (b1 << 8) | b2;
        out.push(TABLE[((triple >> 18) & 0x3f) as usize] as char);
        out.push(TABLE[((triple >> 12) & 0x3f) as usize] as char);
        if chunk.len() > 1 {
            out.push(TABLE[((triple >> 6) & 0x3f) as usize] as char);
        } else {
            out.push('=');
        }
        if chunk.len() > 2 {
            out.push(TABLE[(triple & 0x3f) as usize] as char);
        } else {
            out.push('=');
        }
    }
    out
}

pub fn base64_decode(text: &str) -> Result<Vec<u8>, String> {
    fn val(c: u8) -> Option<u8> {
        match c {
            b'A'..=b'Z' => Some(c - b'A'),
            b'a'..=b'z' => Some(c - b'a' + 26),
            b'0'..=b'9' => Some(c - b'0' + 52),
            b'+' | b'-' => Some(62),
            b'/' | b'_' => Some(63),
            _ => None,
        }
    }
    let clean: Vec<u8> = text
        .bytes()
        .filter(|b| !b.is_ascii_whitespace() && *b != b'=')
        .collect();
    let mut out = Vec::with_capacity(clean.len() * 3 / 4);
    let mut i = 0usize;
    while i < clean.len() {
        let a = val(clean[i]).ok_or_else(|| "invalid base64 character".to_string())? as u32;
        let b = if i + 1 < clean.len() {
            val(clean[i + 1]).ok_or_else(|| "invalid base64 character".to_string())? as u32
        } else {
            0
        };
        let c = if i + 2 < clean.len() {
            val(clean[i + 2]).ok_or_else(|| "invalid base64 character".to_string())? as u32
        } else {
            0
        };
        let d = if i + 3 < clean.len() {
            val(clean[i + 3]).ok_or_else(|| "invalid base64 character".to_string())? as u32
        } else {
            0
        };
        let triple = (a << 18) | (b << 12) | (c << 6) | d;
        out.push(((triple >> 16) & 0xff) as u8);
        if i + 2 < clean.len() {
            out.push(((triple >> 8) & 0xff) as u8);
        }
        if i + 3 < clean.len() {
            out.push((triple & 0xff) as u8);
        }
        i += 4;
    }
    Ok(out)
}

// ---------------------------------------------------------------------------
// PSSH
// ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Pssh {
    pub system_id: [u8; 16],
    pub key_ids: Vec<Vec<u8>>,
    pub init_data: Vec<u8>,
    pub raw_box: Vec<u8>,
}

fn widevine_key_ids(data: &[u8]) -> Vec<Vec<u8>> {
    let mut reader = pb::Reader::new(data);
    let mut kids = Vec::new();
    while let Ok(Some((field, value))) = reader.next() {
        if field == 2 {
            if let pb::Wire::Bytes(b) = value {
                kids.push(b.to_vec());
            }
        }
    }
    kids
}

fn build_pssh_box(system_id: &[u8; 16], key_ids: &[Vec<u8>], init_data: &[u8]) -> Vec<u8> {
    let version = if key_ids.is_empty() { 0u8 } else { 1u8 };
    let mut body = Vec::new();
    body.extend_from_slice(&[version, 0, 0, 0]);
    body.extend_from_slice(system_id);
    if version == 1 {
        body.extend_from_slice(&(key_ids.len() as u32).to_be_bytes());
        for kid in key_ids {
            body.extend_from_slice(kid);
        }
    }
    body.extend_from_slice(&(init_data.len() as u32).to_be_bytes());
    body.extend_from_slice(init_data);
    let size = (8 + body.len()) as u32;
    let mut out = Vec::with_capacity(size as usize);
    out.extend_from_slice(&size.to_be_bytes());
    out.extend_from_slice(b"pssh");
    out.extend_from_slice(&body);
    out
}

impl Pssh {
    /// Accepts a full `pssh` MP4 box, a raw WidevineCencHeader, or lenient
    /// custom init data (wrapped into a v0 Widevine PSSH box).
    pub fn parse(data: &[u8]) -> Result<Pssh, String> {
        if data.is_empty() {
            return Err("empty PSSH data".into());
        }
        if data.len() >= 32 && &data[4..8] == b"pssh" {
            let size = u32::from_be_bytes([data[0], data[1], data[2], data[3]]) as usize;
            let full = if size == 0 || size > data.len() { data.len() } else { size };
            if full < 32 {
                return Err("truncated pssh box".into());
            }
            let version = data[8];
            let system_id: [u8; 16] = data[12..28].try_into().map_err(|_| "bad pssh system id".to_string())?;
            let mut off = 28usize;
            let mut key_ids: Vec<Vec<u8>> = Vec::new();
            if version > 0 {
                if off + 4 > full {
                    return Err("truncated pssh key id count".into());
                }
                let count = u32::from_be_bytes(data[off..off + 4].try_into().unwrap()) as usize;
                off += 4;
                for _ in 0..count {
                    if off + 16 > full {
                        return Err("truncated pssh key ids".into());
                    }
                    key_ids.push(data[off..off + 16].to_vec());
                    off += 16;
                }
            }
            if off + 4 > full {
                return Err("truncated pssh data size".into());
            }
            let data_size = u32::from_be_bytes(data[off..off + 4].try_into().unwrap()) as usize;
            off += 4;
            if off + data_size > full {
                return Err("truncated pssh init data".into());
            }
            let init_data = data[off..off + data_size].to_vec();
            if key_ids.is_empty() && system_id == WIDEVINE_SYSTEM_ID {
                key_ids = widevine_key_ids(&init_data);
            } else if key_ids.is_empty() && system_id == PLAYREADY_SYSTEM_ID {
                if let Ok(pro) = parse_playready_object(&init_data) {
                    key_ids = pro.key_ids.iter().filter_map(|k| hex_decode(k).ok()).collect();
                }
            }
            return Ok(Pssh {
                system_id,
                key_ids,
                init_data,
                raw_box: data[..full].to_vec(),
            });
        }
        // Raw WidevineCencHeader or lenient custom init data.
        let key_ids = widevine_key_ids(data);
        let raw_box = build_pssh_box(&WIDEVINE_SYSTEM_ID, &[], data);
        Ok(Pssh {
            system_id: WIDEVINE_SYSTEM_ID,
            key_ids,
            init_data: data.to_vec(),
            raw_box,
        })
    }

    pub fn is_widevine(&self) -> bool {
        self.system_id == WIDEVINE_SYSTEM_ID
    }

    pub fn is_playready(&self) -> bool {
        self.system_id == PLAYREADY_SYSTEM_ID
    }

    pub fn is_fairplay(&self) -> bool {
        self.system_id == FAIRPLAY_SYSTEM_ID
    }

    pub fn system_name(&self) -> &'static str {
        if self.is_widevine() {
            "Widevine"
        } else if self.is_playready() {
            "PlayReady"
        } else if self.is_fairplay() {
            "FairPlay"
        } else {
            "Unknown"
        }
    }

    pub fn key_ids_hex(&self) -> Vec<String> {
        self.key_ids.iter().map(|k| hex_encode(k)).collect()
    }
}

// ---------------------------------------------------------------------------
// PlayReady Object (PRO) parsing + FairPlay skd/cert/external key map
// ---------------------------------------------------------------------------
//
// Honest limitation: neither Apple FairPlay binary key exchange (requires an
// Apple FPS certificate/private key + device FairPlay CDM) nor PlayReady
// license acquisition (sealed SL2000/SL3000 CDM / license server protocol) is
// implemented here. The code below parses metadata (PSSH, PRO/WRMHEADER,
// skd:// URIs, certificates) and decrypts CENC/CBCS samples using externally
// supplied content keys.

fn decode_utf16le(data: &[u8]) -> String {
    let mut off = 0usize;
    if data.len() >= 2 && data[0] == 0xff && data[1] == 0xfe {
        off = 2;
    }
    let mut units: Vec<u16> = Vec::new();
    while off + 1 < data.len() {
        let unit = u16::from_le_bytes([data[off], data[off + 1]]);
        if !(units.is_empty() && unit == 0xfeff) && unit != 0 {
            units.push(unit);
        }
        off += 2;
    }
    if units.is_empty() {
        return String::from_utf8_lossy(data).to_string();
    }
    String::from_utf16_lossy(&units)
}

fn decode_maybe_utf16le(data: &[u8]) -> String {
    if data.len() >= 2 && data[0] == 0xff && data[1] == 0xfe {
        return decode_utf16le(data);
    }
    if data.len() >= 4 {
        let limit = data.len().min(64);
        let odd_nuls = (1..limit).step_by(2).filter(|&i| data[i] == 0).count();
        if odd_nuls > limit / 4 {
            return decode_utf16le(data);
        }
    }
    String::from_utf8(data.to_vec()).unwrap_or_else(|_| String::from_utf8_lossy(data).to_string())
}

fn find_ci(haystack: &str, needle: &str, from: usize) -> Option<usize> {
    if from > haystack.len() {
        return None;
    }
    let lower = haystack.to_ascii_lowercase();
    let needle_lower = needle.to_ascii_lowercase();
    lower[from..].find(&needle_lower).map(|i| i + from)
}

fn extract_xml_tag_values(xml: &str, tag: &str) -> Vec<String> {
    let mut out = Vec::new();
    let open_prefix = format!("<{}", tag.to_ascii_lowercase());
    let close_tag = format!("</{}>", tag.to_ascii_lowercase());
    let mut search = 0usize;
    let lower = xml.to_ascii_lowercase();
    while let Some(rel) = lower[search..].find(&open_prefix) {
        let start = search + rel;
        let after_tag = start + open_prefix.len();
        // Ensure tag boundary (space, '>', or '/') rather than `<KIDx`.
        if let Some(ch) = lower.as_bytes().get(after_tag) {
            if !matches!(*ch, b' ' | b'>' | b'\t' | b'\r' | b'\n' | b'/') {
                search = after_tag;
                continue;
            }
        }
        let Some(gt_rel) = xml[start..].find('>') else { break };
        let content_start = start + gt_rel + 1;
        let Some(close_rel) = find_ci(xml, &close_tag, content_start) else {
            search = content_start;
            continue;
        };
        let value = xml[content_start..close_rel].trim().to_string();
        if !value.is_empty() {
            out.push(value);
        }
        search = close_rel + close_tag.len();
    }
    out
}

pub fn normalize_kid_hex(value: &str) -> Option<String> {
    let mut t = value.trim().trim_matches(|c| c == '{' || c == '}').replace('-', "");
    if t.len() == 32 && t.chars().all(|c| c.is_ascii_hexdigit()) {
        return Some(t.to_ascii_lowercase());
    }
    // Base64 encoded 16-byte KID.
    if let Ok(bytes) = base64_decode(value.trim()) {
        if bytes.len() == 16 {
            return Some(hex_encode(&bytes));
        }
    }
    t.clear();
    None
}

pub fn guid_swapped_kid_hex(kid: &str) -> String {
    let Ok(bytes) = hex_decode(kid) else {
        return kid.to_ascii_lowercase();
    };
    if bytes.len() != 16 {
        return kid.to_ascii_lowercase();
    }
    let mut swapped = bytes.clone();
    swapped[0..4].reverse();
    swapped[4..6].reverse();
    swapped[6..8].reverse();
    hex_encode(&swapped)
}

fn kids_from_header_text(xml: &str) -> Vec<String> {
    let mut out = Vec::new();
    for raw in extract_xml_tag_values(xml, "KID") {
        if let Some(kid) = normalize_kid_hex(&raw) {
            if !out.contains(&kid) {
                out.push(kid);
            }
        }
    }
    out
}

#[derive(Debug, Clone)]
pub struct PlayReadyRecord {
    pub record_type: u16,
    pub data: Vec<u8>,
}

#[derive(Debug, Clone)]
pub struct PlayReadyObject {
    pub records: Vec<PlayReadyRecord>,
    pub key_ids: Vec<String>,
    pub headers: Vec<String>,
    pub license_url: Option<String>,
}

pub fn parse_playready_object(data: &[u8]) -> Result<PlayReadyObject, String> {
    if data.len() < 6 {
        return Err(format!("PlayReady Object too short ({} bytes)", data.len()));
    }
    let total_len = u32::from_le_bytes([data[0], data[1], data[2], data[3]]) as usize;
    let record_count = u16::from_le_bytes([data[4], data[5]]) as usize;
    if total_len < 6 || total_len > data.len() {
        return Err(format!(
            "PlayReady Object length header {total_len} exceeds {} bytes",
            data.len()
        ));
    }
    let mut off = 6usize;
    let mut records = Vec::new();
    let mut key_ids: Vec<String> = Vec::new();
    let mut headers: Vec<String> = Vec::new();
    let mut license_url: Option<String> = None;
    for i in 0..record_count {
        if off + 4 > total_len {
            return Err(format!("PlayReady Object record {i} header truncated"));
        }
        let record_type = u16::from_le_bytes([data[off], data[off + 1]]);
        let len = u16::from_le_bytes([data[off + 2], data[off + 3]]) as usize;
        off += 4;
        if off + len > total_len {
            return Err(format!("PlayReady Object record {i} data truncated"));
        }
        let rec_data = data[off..off + len].to_vec();
        off += len;
        records.push(PlayReadyRecord {
            record_type,
            data: rec_data.clone(),
        });
        let text = decode_maybe_utf16le(&rec_data).trim().to_string();
        if !text.is_empty() {
            match record_type {
                1 => {
                    headers.push(text.clone());
                    for kid in kids_from_header_text(&text) {
                        if !key_ids.contains(&kid) {
                            key_ids.push(kid);
                        }
                    }
                    if license_url.is_none() {
                        if let Some(url) = extract_xml_tag_values(&text, "LA_URL").into_iter().next() {
                            license_url = Some(url);
                        }
                    }
                }
                2 => {
                    let url: String = text.chars().filter(|c| !c.is_whitespace() && *c != '\0').collect();
                    if url.starts_with("http") && license_url.is_none() {
                        license_url = Some(url);
                    }
                }
                _ => {
                    for kid in kids_from_header_text(&text) {
                        if !key_ids.contains(&kid) {
                            key_ids.push(kid);
                        }
                    }
                }
            }
        }
    }
    Ok(PlayReadyObject {
        records,
        key_ids,
        headers,
        license_url,
    })
}

#[derive(Debug, Clone)]
pub struct FairPlaySkd {
    pub raw_uri: String,
    pub asset_id: String,
    pub key_id: Option<String>,
    pub query: Vec<(String, String)>,
}

fn percent_decode(text: &str) -> String {
    let bytes = text.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            let h = (bytes[i + 1] as char).to_digit(16);
            let l = (bytes[i + 2] as char).to_digit(16);
            if let (Some(h), Some(l)) = (h, l) {
                out.push(((h << 4) | l) as u8);
                i += 3;
                continue;
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).to_string()
}

pub fn parse_skd_uri(uri: &str) -> Result<FairPlaySkd, String> {
    let raw = uri.trim();
    let lower = raw.to_ascii_lowercase();
    if !lower.starts_with("skd://") {
        return Err(format!("not a FairPlay skd:// URI: {uri:?}"));
    }
    let mut rest = &raw[6..];
    if let Some(hash) = rest.find('#') {
        rest = &rest[..hash];
    }
    let (asset_part, query_part) = match rest.find('?') {
        Some(q) => (&rest[..q], &rest[q + 1..]),
        None => (rest, ""),
    };
    let mut query = Vec::new();
    for pair in query_part.split('&') {
        if pair.is_empty() {
            continue;
        }
        let (k, v) = pair.split_once('=').unwrap_or((pair, ""));
        query.push((percent_decode(k), percent_decode(v)));
    }
    let mut asset_id = percent_decode(asset_part);
    while let Some(stripped) = asset_id.strip_prefix('/') {
        asset_id = stripped.to_string();
    }
    if asset_id.is_empty() {
        return Err(format!("skd:// URI has no asset id: {uri:?}"));
    }
    let mut key_id = None;
    for (k, v) in &query {
        let kl = k.to_ascii_lowercase();
        if matches!(kl.as_str(), "kid" | "keyid" | "key_id" | "id") {
            if let Some(kid) = normalize_kid_hex(v) {
                key_id = Some(kid);
                break;
            }
        }
    }
    if key_id.is_none() {
        key_id = normalize_kid_hex(&asset_id);
    }
    Ok(FairPlaySkd {
        raw_uri: raw.to_string(),
        asset_id,
        key_id,
        query,
    })
}

#[derive(Debug, Clone)]
pub struct FairPlayCertificate {
    pub byte_len: usize,
    pub is_cms_signed_data: bool,
    pub has_fairplay_oid: bool,
    pub oid_count: usize,
}

fn der_read_tlv(data: &[u8], off: usize) -> Option<(u8, usize, usize, usize)> {
    if off + 2 > data.len() {
        return None;
    }
    let tag = data[off];
    let first = data[off + 1];
    let mut pos = off + 2;
    let len: usize;
    if first < 0x80 {
        len = first as usize;
    } else {
        let n = (first & 0x7f) as usize;
        if n == 0 || n > 4 || pos + n > data.len() {
            return None;
        }
        let mut l = 0usize;
        for i in 0..n {
            l = (l << 8) | data[pos + i] as usize;
        }
        pos += n;
        len = l;
    }
    if pos.checked_add(len).map_or(true, |e| e > data.len()) {
        return None;
    }
    Some((tag, pos, pos + len, pos + len))
}

fn decode_der_oid(content: &[u8]) -> String {
    if content.is_empty() {
        return String::new();
    }
    let first = content[0] as u32;
    let mut parts = vec![(first / 40) as u64, (first % 40) as u64];
    let mut value: u64 = 0;
    for b in &content[1..] {
        value = (value << 7) | (*b & 0x7f) as u64;
        if b & 0x80 == 0 {
            parts.push(value);
            value = 0;
        }
    }
    parts
        .iter()
        .map(|p| p.to_string())
        .collect::<Vec<_>>()
        .join(".")
}

fn scan_der_oids(data: &[u8], start: usize, end: usize, depth: usize, oids: &mut Vec<String>) {
    if depth > 12 {
        return;
    }
    let mut off = start;
    while off + 2 <= end {
        let Some((tag, cs, ce, tlv_end)) = der_read_tlv(&data[..end], off) else {
            off += 1;
            continue;
        };
        if tag == 0x06 {
            let oid = decode_der_oid(&data[cs..ce]);
            if !oid.is_empty() {
                oids.push(oid);
            }
        } else if tag & 0x20 != 0 {
            scan_der_oids(data, cs, ce, depth + 1, oids);
        }
        if tlv_end <= off {
            break;
        }
        off = tlv_end;
    }
}

pub fn parse_fairplay_certificate(data: &[u8]) -> Result<FairPlayCertificate, String> {
    if data.is_empty() {
        return Err("FairPlay certificate is empty".into());
    }
    if data.len() < 8 {
        return Err(format!("FairPlay certificate too short ({} bytes)", data.len()));
    }
    let Some((tag, cs, ce, end)) = der_read_tlv(data, 0) else {
        return Err("FairPlay certificate is not valid DER (bad TLV)".into());
    };
    if tag != 0x30 {
        return Err(format!(
            "FairPlay certificate must be a DER SEQUENCE (got tag 0x{tag:02x})"
        ));
    }
    if end != data.len() {
        return Err(format!(
            "FairPlay certificate has {} trailing byte(s)",
            data.len() - end
        ));
    }
    if ce - cs < 8 {
        return Err("FairPlay certificate SEQUENCE is too small".into());
    }
    let mut oids = Vec::new();
    scan_der_oids(data, cs, ce, 0, &mut oids);
    if oids.is_empty() {
        return Err("FairPlay certificate contains no DER object identifiers".into());
    }
    let is_cms = oids.iter().any(|o| o == "1.2.840.113549.1.7.2");
    let has_fairplay = oids.iter().any(|o| o.starts_with("1.2.840.113635.100."));
    Ok(FairPlayCertificate {
        byte_len: data.len(),
        is_cms_signed_data: is_cms,
        has_fairplay_oid: has_fairplay,
        oid_count: oids.len(),
    })
}

#[derive(Debug, Clone)]
pub struct FairPlayKeyRequest {
    pub key_format: String,
    pub skd: FairPlaySkd,
    pub certificate: Option<FairPlayCertificate>,
}

impl FairPlayKeyRequest {
    pub fn from_skd(uri: &str, certificate: Option<&[u8]>) -> Result<Self, String> {
        let skd = parse_skd_uri(uri)?;
        let cert = match certificate {
            Some(bytes) => Some(parse_fairplay_certificate(bytes)?),
            None => None,
        };
        Ok(FairPlayKeyRequest {
            key_format: "com.apple.streamingkeydelivery".to_string(),
            skd,
            certificate: cert,
        })
    }
}

#[derive(Debug, Clone)]
pub struct ExternalKeyEntry {
    pub identifier: String,
    pub kid: Option<String>,
    pub asset_id: Option<String>,
    pub key_hex: String,
}

#[derive(Debug, Clone, Default)]
pub struct ExternalKeyMap {
    pub entries: Vec<ExternalKeyEntry>,
    pub bare_keys: Vec<String>,
}

fn normalize_external_key_hex(value: &str) -> Option<String> {
    let t = value.trim().trim_start_matches("0x").trim_start_matches("0X");
    if !matches!(t.len(), 32 | 48 | 64) || !t.chars().all(|c| c.is_ascii_hexdigit()) {
        return None;
    }
    Some(t.to_ascii_lowercase())
}

impl ExternalKeyMap {
    /// Parse `kid:key`, `assetId:key`, `skd://...:key`, bare key hex lines.
    pub fn parse_text(text: &str) -> Result<ExternalKeyMap, String> {
        let mut map = ExternalKeyMap::default();
        for raw in text.split(|c| c == '\n' || c == '\r' || c == ',' || c == ';') {
            let line = raw.trim();
            if line.is_empty() || line.starts_with('#') || line.starts_with("//") {
                continue;
            }
            let (ident, key_part) = match line.rfind(':') {
                Some(idx) => (Some(line[..idx].trim()), line[idx + 1..].trim()),
                None => (None, line),
            };
            let key_hex = normalize_external_key_hex(key_part)
                .ok_or_else(|| format!("invalid external key line (expected 16/24/32-byte hex key): {line:?}"))?;
            match ident {
                None => {
                    if !map.bare_keys.contains(&key_hex) {
                        map.bare_keys.push(key_hex);
                    }
                }
                Some(id) if id.is_empty() => {
                    return Err(format!("external key line has empty identifier: {line:?}"));
                }
                Some(id) => {
                    let mut identifier = id.to_string();
                    let mut kid = None;
                    let mut asset_id = None;
                    if id.to_ascii_lowercase().starts_with("skd://") {
                        let skd = parse_skd_uri(id)?;
                        asset_id = Some(skd.asset_id);
                        kid = skd.key_id;
                    } else if let Some(norm_kid) = normalize_kid_hex(id) {
                        kid = Some(norm_kid);
                    } else {
                        identifier = id
                            .trim_start_matches("asset:")
                            .trim_start_matches("ASSET:")
                            .to_string();
                        asset_id = Some(identifier.clone());
                    }
                    map.entries.push(ExternalKeyEntry {
                        identifier,
                        kid,
                        asset_id,
                        key_hex,
                    });
                }
            }
        }
        Ok(map)
    }

    pub fn is_empty(&self) -> bool {
        self.entries.is_empty() && self.bare_keys.is_empty()
    }

    pub fn resolve_kid(&self, kid: &str) -> Option<String> {
        let norm = normalize_kid_hex(kid)?;
        let variants = [norm.clone(), guid_swapped_kid_hex(&norm)];
        for e in &self.entries {
            if let Some(ek) = &e.kid {
                if variants.contains(ek) || variants.contains(&guid_swapped_kid_hex(ek)) {
                    return Some(e.key_hex.clone());
                }
            }
        }
        None
    }

    pub fn resolve_asset(&self, asset: &str) -> Option<String> {
        let a = asset.to_ascii_lowercase();
        let with_scheme = format!("skd://{a}");
        for e in &self.entries {
            if let Some(ea) = &e.asset_id {
                let c = ea.to_ascii_lowercase();
                if c == a || c == with_scheme {
                    return Some(e.key_hex.clone());
                }
            }
        }
        for e in &self.entries {
            if e.kid.is_some() {
                continue;
            }
            let c = e.identifier.to_ascii_lowercase();
            if c == a || c == with_scheme {
                return Some(e.key_hex.clone());
            }
        }
        None
    }

    /// Resolve keys for a FairPlay skd request: (kid, key_hex) pairs, kid may
    /// be empty for asset-id/bare keys.
    pub fn keys_for_skd(&self, skd: &FairPlaySkd) -> Vec<(String, String)> {
        let mut out: Vec<(String, String)> = Vec::new();
        if let Some(kid) = &skd.key_id {
            if let Some(key) = self.resolve_kid(kid).or_else(|| self.resolve_asset(&skd.asset_id)) {
                out.push((kid.clone(), key));
            }
        } else if let Some(key) = self.resolve_asset(&skd.asset_id) {
            out.push((String::new(), key));
        }
        if out.is_empty() {
            for key in &self.bare_keys {
                out.push((String::new(), key.clone()));
            }
        }
        out
    }

    pub fn all_pairs(&self) -> Vec<(String, String)> {
        let mut out = Vec::new();
        for e in &self.entries {
            let kid = e
                .kid
                .clone()
                .or_else(|| e.asset_id.as_deref().and_then(normalize_kid_hex))
                .unwrap_or_default();
            let pair = (kid, e.key_hex.clone());
            if !out.contains(&pair) {
                out.push(pair);
            }
        }
        for key in &self.bare_keys {
            let pair = (String::new(), key.clone());
            if !out.contains(&pair) {
                out.push(pair);
            }
        }
        out
    }

    pub fn require_key_for_kid(&self, kid: &str) -> Result<String, String> {
        self.resolve_kid(kid).ok_or_else(|| {
            if self.is_empty() {
                format!(
                    "no external content keys provided for KID {kid} (license server / sealed CDM not supported)"
                )
            } else {
                format!("no external key matches KID {kid}")
            }
        })
    }
}

/// Decrypt one CENC/CBCS sample using an external key map (PlayReady/FairPlay
/// external-key mode).
pub fn decrypt_cenc_sample_with_external_keys(
    keys: &ExternalKeyMap,
    kid: &str,
    iv: &[u8],
    data: &[u8],
    scheme: &str,
    subsamples: &[CencSubsample],
    crypt_blocks: u8,
    skip_blocks: u8,
) -> Result<Vec<u8>, String> {
    if keys.is_empty() {
        return Err(format!(
            "no external content keys provided for KID {kid} (license server / sealed CDM not supported)"
        ));
    }
    let key_hex = if kid.is_empty() {
        keys.bare_keys
            .first()
            .cloned()
            .or_else(|| keys.all_pairs().into_iter().next().map(|(_, k)| k))
            .ok_or_else(|| "no external content keys provided".to_string())?
    } else {
        keys.resolve_kid(kid)
            .or_else(|| if keys.bare_keys.len() == 1 { Some(keys.bare_keys[0].clone()) } else { None })
            .ok_or_else(|| format!("no external key matches KID {kid}"))?
    };
    let key = hex_decode(&key_hex)?;
    cenc_decrypt_sample(&key, iv, data, scheme, subsamples, crypt_blocks, skip_blocks)
}

// ---------------------------------------------------------------------------
// Codec support matrix (H.264/HEVC/VP9/AV1/AAC/Opus/AC-3/E-AC-3)
// ---------------------------------------------------------------------------
//
// Mirrors app/lib/drm/codec_support.dart. FFmpeg flags:
//   * HEVC stream copy into MP4: `-tag:v hvc1` (Apple compatibility)
//   * Opus / VP9 in MP4: `-strict -2` (experimental in FFmpeg's MP4 muxer)

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum DrmCodec {
    Avc,
    Hevc,
    Vp9,
    Av1,
    Aac,
    Opus,
    Ac3,
    Eac3,
}

impl DrmCodec {
    pub fn name(self) -> &'static str {
        match self {
            DrmCodec::Avc => "H.264/AVC",
            DrmCodec::Hevc => "HEVC/H.265",
            DrmCodec::Vp9 => "VP9",
            DrmCodec::Av1 => "AV1",
            DrmCodec::Aac => "AAC",
            DrmCodec::Opus => "Opus",
            DrmCodec::Ac3 => "AC-3",
            DrmCodec::Eac3 => "E-AC-3",
        }
    }

    pub fn is_video(self) -> bool {
        matches!(
            self,
            DrmCodec::Avc | DrmCodec::Hevc | DrmCodec::Vp9 | DrmCodec::Av1
        )
    }
}

#[derive(Debug, Clone)]
pub struct DrmCodecSupport {
    pub codec: DrmCodec,
    pub codec_strings: &'static [&'static str],
    pub ffmpeg_decoders: &'static [&'static str],
    pub sample_entry: &'static str,
}

pub fn drm_codec_support_matrix() -> &'static [DrmCodecSupport] {
    static MATRIX: OnceLock<Vec<DrmCodecSupport>> = OnceLock::new();
    MATRIX.get_or_init(|| {
        vec![
            DrmCodecSupport {
                codec: DrmCodec::Avc,
                codec_strings: &["avc1", "avc3", "h264", "avc"],
                ffmpeg_decoders: &["h264"],
                sample_entry: "avc1",
            },
            DrmCodecSupport {
                codec: DrmCodec::Hevc,
                codec_strings: &["hvc1", "hev1", "dvh1", "dvhe", "hevc", "h265"],
                ffmpeg_decoders: &["hevc"],
                sample_entry: "hvc1",
            },
            DrmCodecSupport {
                codec: DrmCodec::Vp9,
                codec_strings: &["vp09", "vp9"],
                ffmpeg_decoders: &["vp9", "libvpx-vp9"],
                sample_entry: "vp09",
            },
            DrmCodecSupport {
                codec: DrmCodec::Av1,
                codec_strings: &["av01", "av1"],
                ffmpeg_decoders: &["libdav1d", "av1", "libaom-av1"],
                sample_entry: "av01",
            },
            DrmCodecSupport {
                codec: DrmCodec::Aac,
                codec_strings: &["mp4a", "aac"],
                ffmpeg_decoders: &["aac"],
                sample_entry: "mp4a",
            },
            DrmCodecSupport {
                codec: DrmCodec::Opus,
                codec_strings: &["opus"],
                ffmpeg_decoders: &["opus", "libopus"],
                sample_entry: "Opus",
            },
            DrmCodecSupport {
                codec: DrmCodec::Ac3,
                codec_strings: &["ac-3", "ac3"],
                ffmpeg_decoders: &["ac3"],
                sample_entry: "ac-3",
            },
            DrmCodecSupport {
                codec: DrmCodec::Eac3,
                codec_strings: &["ec-3", "eac3"],
                ffmpeg_decoders: &["eac3"],
                sample_entry: "ec-3",
            },
        ]
    })
}

pub fn drm_codec_support(codec: DrmCodec) -> Option<&'static DrmCodecSupport> {
    drm_codec_support_matrix()
        .iter()
        .find(|entry| entry.codec == codec)
}

pub fn parse_drm_codec_list(codecs: &str) -> Vec<String> {
    codecs
        .split(|c: char| c == ',' || c.is_whitespace())
        .map(|s| s.trim().trim_matches('"').trim_matches('\'').to_ascii_lowercase())
        .filter(|s| !s.is_empty())
        .collect()
}

pub fn classify_drm_codec(codec: &str) -> Option<DrmCodec> {
    let c = codec.trim().to_ascii_lowercase();
    if c.is_empty() {
        return None;
    }
    if c.starts_with("avc1") || c.starts_with("avc3") || c == "h264" || c == "avc" {
        Some(DrmCodec::Avc)
    } else if c.starts_with("hvc1")
        || c.starts_with("hev1")
        || c.starts_with("dvh1")
        || c.starts_with("dvhe")
        || c == "hevc"
        || c == "h265"
    {
        Some(DrmCodec::Hevc)
    } else if c.starts_with("vp09") || c == "vp9" || c.starts_with("vp9.") {
        Some(DrmCodec::Vp9)
    } else if c.starts_with("av01") || c == "av1" {
        Some(DrmCodec::Av1)
    } else if c.starts_with("mp4a") || c == "aac" {
        Some(DrmCodec::Aac)
    } else if c.starts_with("opus") {
        Some(DrmCodec::Opus)
    } else if c == "ac-3" || c.starts_with("ac-3.") || c == "ac3" || c.starts_with("ac3.") {
        Some(DrmCodec::Ac3)
    } else if c == "ec-3" || c.starts_with("ec-3.") || c == "eac3" || c.starts_with("eac3.") {
        Some(DrmCodec::Eac3)
    } else {
        None
    }
}

/// Parse `ffmpeg -hide_banner -decoders` once. Returns None when FFmpeg is
/// unavailable (callers then allow the static matrix).
pub fn detect_ffmpeg_decoders() -> Option<&'static HashSet<String>> {
    static DECODERS: OnceLock<Option<HashSet<String>>> = OnceLock::new();
    DECODERS
        .get_or_init(|| {
            let out = Command::new("ffmpeg")
                .args(["-hide_banner", "-decoders"])
                .stdin(Stdio::null())
                .stderr(Stdio::null())
                .output()
                .ok()?;
            if !out.status.success() {
                return None;
            }
            let mut set = HashSet::new();
            for line in String::from_utf8_lossy(&out.stdout).lines() {
                let mut parts = line.split_whitespace();
                let Some(flags) = parts.next() else { continue };
                let Some(name) = parts.next() else { continue };
                if flags.len() == 6 && !flags.starts_with('-') && flags.chars().all(|c| c == '.' || c.is_ascii_uppercase()) {
                    set.insert(name.to_ascii_lowercase());
                }
            }
            Some(set)
        })
        .as_ref()
}

pub fn ffmpeg_decoder_available(codec: DrmCodec) -> Option<bool> {
    let decoders = detect_ffmpeg_decoders()?;
    let support = drm_codec_support(codec)?;
    Some(
        support
            .ffmpeg_decoders
            .iter()
            .any(|d| decoders.contains(*d)),
    )
}

pub fn drm_ffmpeg_args(codecs: &[DrmCodec]) -> Vec<String> {
    let mut args: Vec<String> = Vec::new();
    let mut add = |flag: &str, value: &str| {
        let f = flag.to_string();
        let v = value.to_string();
        for i in (0..args.len()).step_by(2) {
            if args[i] == f && args[i + 1] == v {
                return;
            }
        }
        args.push(f);
        args.push(v);
    };
    for codec in codecs {
        match codec {
            DrmCodec::Hevc => add("-tag:v", "hvc1"),
            DrmCodec::Opus | DrmCodec::Vp9 => add("-strict", "-2"),
            _ => {}
        }
    }
    args
}

#[derive(Debug, Clone, Default)]
pub struct CodecValidation {
    pub codecs: Vec<String>,
    pub known: Vec<DrmCodec>,
    pub unknown: Vec<String>,
    pub missing_decoders: Vec<DrmCodec>,
    pub ffmpeg_args: Vec<String>,
}

pub fn validate_drm_codecs(codecs: &str, decoders: Option<&HashSet<String>>) -> CodecValidation {
    let list = parse_drm_codec_list(codecs);
    let mut result = CodecValidation {
        codecs: list.clone(),
        ..Default::default()
    };
    for c in list {
        match classify_drm_codec(&c) {
            None => result.unknown.push(c),
            Some(codec) => {
                if !result.known.contains(&codec) {
                    result.known.push(codec);
                    if let (Some(dec), Some(support)) = (decoders, drm_codec_support(codec)) {
                        if !support.ffmpeg_decoders.iter().any(|d| dec.contains(*d)) {
                            result.missing_decoders.push(codec);
                        }
                    }
                }
            }
        }
    }
    result.ffmpeg_args = drm_ffmpeg_args(&result.known);
    result
}

fn probe_input_codec_names(input: &str) -> Vec<DrmCodec> {
    let Ok(out) = Command::new("ffprobe")
        .args([
            "-v",
            "error",
            "-show_entries",
            "stream=codec_name",
            "-of",
            "default=nw=1:nk=1",
            input,
        ])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
    else {
        return Vec::new();
    };
    if !out.status.success() {
        return Vec::new();
    }
    String::from_utf8_lossy(&out.stdout)
        .lines()
        .filter_map(classify_drm_codec)
        .collect()
}

fn input_drm_codecs_for_mux(video: &str, audio: Option<&str>) -> Vec<DrmCodec> {
    let mut out = probe_input_codec_names(video);
    if let Some(a) = audio {
        for c in probe_input_codec_names(a) {
            if !out.contains(&c) {
                out.push(c);
            }
        }
    }
    out
}

/// Find the first `pssh` box inside an MP4 file.
pub fn extract_pssh_from_mp4_bytes(data: &[u8]) -> Option<Vec<u8>> {
    fn scan(data: &[u8]) -> Option<Vec<u8>> {
        let mut off = 0usize;
        while off + 8 <= data.len() {
            let size32 = u32::from_be_bytes(data[off..off + 4].try_into().unwrap()) as usize;
            let typ = &data[off + 4..off + 8];
            let (box_size, header) = if size32 == 1 {
                if off + 16 > data.len() {
                    break;
                }
                (
                    u64::from_be_bytes(data[off + 8..off + 16].try_into().unwrap()) as usize,
                    16usize,
                )
            } else if size32 == 0 {
                (data.len() - off, 8usize)
            } else {
                (size32, 8usize)
            };
            if box_size < header || off.checked_add(box_size).map_or(true, |e| e > data.len()) {
                break;
            }
            let body = &data[off + header..off + box_size];
            if typ == b"pssh" {
                return Some(data[off..off + box_size].to_vec());
            }
            if matches!(
                typ,
                b"moov" | b"trak" | b"mdia" | b"minf" | b"stbl" | b"moof" | b"traf" | b"mvex"
            ) {
                if let Some(found) = scan(body) {
                    return Some(found);
                }
            }
            if box_size == 0 {
                break;
            }
            off += box_size;
        }
        None
    }
    scan(data)
}

pub fn extract_pssh_from_mp4_file(path: &str) -> Result<Vec<u8>, String> {
    let data = std::fs::read(path).map_err(|e| format!("read {path}: {e}"))?;
    extract_pssh_from_mp4_bytes(&data).ok_or_else(|| "no pssh box found in file".to_string())
}

// ---------------------------------------------------------------------------
// WVD device
// ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Wvd {
    pub device_type: u8, // 1 = CHROME, 2 = ANDROID
    pub security_level: u8,
    pub private_key_der: Vec<u8>,
    pub client_id: Vec<u8>,
}

impl Wvd {
    pub fn load(path: &str) -> Result<Wvd, String> {
        let data = std::fs::read(path).map_err(|e| format!("read WVD {path}: {e}"))?;
        Wvd::parse(&data)
    }

    pub fn parse(data: &[u8]) -> Result<Wvd, String> {
        if data.len() < 9 || &data[0..3] != b"WVD" {
            return Err("not a WVD file (bad magic)".into());
        }
        let version = data[3];
        if version != 2 {
            return Err(format!("unsupported WVD version {version} (need v2)"));
        }
        let device_type = data[4];
        let security_level = data[5];
        let mut off = 7usize; // magic(3) + version(1) + type(1) + level(1) + flags(1)
        if off + 2 > data.len() {
            return Err("truncated WVD".into());
        }
        let pk_len = u16::from_be_bytes([data[off], data[off + 1]]) as usize;
        off += 2;
        if off + pk_len + 2 > data.len() {
            return Err("truncated WVD private key".into());
        }
        let private_key_der = data[off..off + pk_len].to_vec();
        off += pk_len;
        let cid_len = u16::from_be_bytes([data[off], data[off + 1]]) as usize;
        off += 2;
        if off + cid_len > data.len() {
            return Err("truncated WVD client id".into());
        }
        let client_id = data[off..off + cid_len].to_vec();
        if private_key_der.is_empty() {
            return Err("WVD has no private key".into());
        }
        if client_id.is_empty() {
            return Err("WVD has no client id".into());
        }
        Ok(Wvd {
            device_type,
            security_level,
            private_key_der,
            client_id,
        })
    }

    pub fn dumps(&self) -> Vec<u8> {
        let mut out = Vec::new();
        out.extend_from_slice(b"WVD");
        out.push(2);
        out.push(self.device_type);
        out.push(self.security_level);
        out.push(0); // flags
        out.extend_from_slice(&(self.private_key_der.len() as u16).to_be_bytes());
        out.extend_from_slice(&self.private_key_der);
        out.extend_from_slice(&(self.client_id.len() as u16).to_be_bytes());
        out.extend_from_slice(&self.client_id);
        out
    }
}

// ---------------------------------------------------------------------------
// Crypto helpers
// ---------------------------------------------------------------------------

fn parse_private_key(der: &[u8]) -> Result<RsaPrivateKey, String> {
    RsaPrivateKey::from_pkcs8_der(der)
        .or_else(|_| RsaPrivateKey::from_pkcs1_der(der))
        .map_err(|e| format!("could not parse RSA private key (need PKCS#8 or PKCS#1 DER): {e}"))
}

pub fn rsa_key_from_wvd(wvd: &Wvd) -> Result<RsaPrivateKey, String> {
    parse_private_key(&wvd.private_key_der)
}

pub fn aes_cbc_encrypt(key: &[u8], iv: &[u8], data: &[u8]) -> Result<Vec<u8>, String> {
    if key.len() != 16 || iv.len() != 16 {
        return Err("AES-128-CBC needs 16-byte key and IV".into());
    }
    let enc = Encryptor::<Aes128>::new_from_slices(key, iv).map_err(|_| "bad AES params".to_string())?;
    Ok(enc.encrypt_padded_vec_mut::<Pkcs7>(data))
}

fn aes_cbc_decrypt(key: &[u8], iv: &[u8], data: &[u8]) -> Result<Vec<u8>, String> {
    if key.len() != 16 {
        return Err("AES-128-CBC key must be 16 bytes".into());
    }
    // Widevine KeyContainer.iv is normally 16 bytes; tolerate empty IV as zeros.
    let zeros = [0u8; 16];
    let iv_bytes: &[u8] = if iv.is_empty() { &zeros } else { iv };
    if iv_bytes.len() != 16 {
        return Err("AES-128-CBC IV must be 16 bytes".into());
    }
    let dec = Decryptor::<Aes128>::new_from_slices(key, iv_bytes).map_err(|_| "bad AES params".to_string())?;
    dec.decrypt_padded_vec_mut::<Pkcs7>(data)
        .map_err(|_| "AES-CBC decrypt/unpad failed".to_string())
}

fn cmac16(key: &[u8], data: &[u8]) -> Result<[u8; 16], String> {
    let mut out = [0u8; 16];
    match key.len() {
        16 => {
            let mut mac = <Cmac<Aes128> as Mac>::new_from_slice(key).map_err(|_| "bad CMAC key".to_string())?;
            mac.update(data);
            let tag = mac.finalize().into_bytes();
            out.copy_from_slice(&tag);
            Ok(out)
        }
        24 => {
            use aes::Aes192;
            let mut mac = <Cmac<Aes192> as Mac>::new_from_slice(key).map_err(|_| "bad CMAC key".to_string())?;
            mac.update(data);
            let tag = mac.finalize().into_bytes();
            out.copy_from_slice(&tag);
            Ok(out)
        }
        32 => {
            let mut mac = <Cmac<Aes256> as Mac>::new_from_slice(key).map_err(|_| "bad CMAC key".to_string())?;
            mac.update(data);
            let tag = mac.finalize().into_bytes();
            out.copy_from_slice(&tag);
            Ok(out)
        }
        n => Err(format!("unsupported CMAC key length {n}")),
    }
}

pub fn derive_context(message: &[u8]) -> (Vec<u8>, Vec<u8>) {
    let mut enc = Vec::with_capacity(message.len() + 32);
    enc.extend_from_slice(b"ENCRYPTION\0");
    enc.extend_from_slice(message);
    enc.extend_from_slice(&128u32.to_be_bytes());

    let mut mac = Vec::with_capacity(message.len() + 32);
    mac.extend_from_slice(b"AUTHENTICATION\0");
    mac.extend_from_slice(message);
    mac.extend_from_slice(&512u32.to_be_bytes());
    (enc, mac)
}

pub fn derive_keys(enc_context: &[u8], mac_context: &[u8], session_key: &[u8]) -> Result<(Vec<u8>, Vec<u8>), String> {
    let derive = |context: &[u8], counter: u8| -> Result<[u8; 16], String> {
        let mut data = Vec::with_capacity(1 + context.len());
        data.push(counter);
        data.extend_from_slice(context);
        cmac16(session_key, &data)
    };
    let enc_key = derive(enc_context, 1)?.to_vec();
    let mut mac_key_server = Vec::with_capacity(32);
    mac_key_server.extend_from_slice(&derive(mac_context, 1)?);
    mac_key_server.extend_from_slice(&derive(mac_context, 2)?);
    Ok((enc_key, mac_key_server))
}

fn pss_sign_sha1(key: &RsaPrivateKey, message: &[u8]) -> Result<Vec<u8>, String> {
    let signing_key = BlindedSigningKey::<Sha1>::new(key.clone());
    let mut rng = rand::thread_rng();
    let sig: PssSignature = signing_key.sign_with_rng(&mut rng, message);
    Ok(sig.to_vec())
}

pub fn pss_verify_sha1(public_key: &RsaPublicKey, message: &[u8], signature: &[u8]) -> bool {
    let verifying_key = PssVerifyingKey::<Sha1>::new(public_key.clone());
    match PssSignature::try_from(signature) {
        Ok(sig) => verifying_key.verify(message, &sig).is_ok(),
        Err(_) => false,
    }
}

fn oaep_decrypt_sha1(key: &RsaPrivateKey, ciphertext: &[u8]) -> Result<Vec<u8>, String> {
    key.decrypt(Oaep::new::<Sha1>(), ciphertext)
        .map_err(|e| format!("RSA-OAEP decrypt of session key failed: {e}"))
}

fn hmac_sha256_verify(key: &[u8], parts: &[&[u8]], signature: &[u8]) -> bool {
    let Ok(mut mac) = <Hmac<Sha256> as Mac>::new_from_slice(key) else {
        return false;
    };
    for part in parts {
        mac.update(part);
    }
    mac.verify_slice(signature).is_ok()
}

// ---------------------------------------------------------------------------
// CDM session (one Widevine L3 device)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct ContentKey {
    pub kid: String,
    pub key: String,
    pub key_type: String,
}

struct LicenseContext {
    request_id: Vec<u8>,
    enc_context: Vec<u8>,
    mac_context: Vec<u8>,
}

pub struct DrmSession {
    pub wvd: Wvd,
    key: RsaPrivateKey,
    session_number: u64,
    contexts: Vec<LicenseContext>,
    pub keys: Vec<ContentKey>,
    pub last_error: String,
}

impl DrmSession {
    pub fn new(wvd: Wvd) -> Result<DrmSession, String> {
        let key = parse_private_key(&wvd.private_key_der)?;
        Ok(DrmSession {
            wvd,
            key,
            session_number: 1,
            contexts: Vec::new(),
            keys: Vec::new(),
            last_error: String::new(),
        })
    }

    pub fn from_wvd_path(path: &str) -> Result<DrmSession, String> {
        let wvd = Wvd::load(path)?;
        DrmSession::new(wvd)
    }

    pub fn device_info_json(&self) -> String {
        let rsa_bits = self.key.n().bits();
        format!(
            "{{\"deviceType\":{},\"securityLevel\":{},\"rsaBits\":{},\"clientIdBytes\":{}}}",
            self.wvd.device_type,
            self.wvd.security_level,
            rsa_bits,
            self.wvd.client_id.len()
        )
    }

    /// Build a signed Widevine LicenseRequest (SignedMessage) for the given PSSH.
    pub fn challenge(&mut self, pssh_bytes: &[u8], license_type: &str) -> Result<Vec<u8>, String> {
        let pssh = Pssh::parse(pssh_bytes)?;
        let license_type_value: u64 = match license_type.to_ascii_uppercase().as_str() {
            "STREAMING" | "1" | "" => 1,
            "OFFLINE" | "2" => 2,
            "AUTOMATIC" | "3" => 3,
            other => return Err(format!("unknown license type {other}")),
        };

        let request_id: Vec<u8> = if self.wvd.device_type == 2 {
            // ANDROID: random(4) || zeros(4) || session_number (LE u64), as ASCII hex
            let mut rng = OsRng;
            let mut raw = [0u8; 16];
            rng.fill_bytes(&mut raw[0..4]);
            raw[4..8].copy_from_slice(&[0, 0, 0, 0]);
            raw[8..16].copy_from_slice(&self.session_number.to_le_bytes());
            self.session_number = self.session_number.wrapping_add(1);
            format!("{:X}", u128::from_be_bytes(raw)).into_bytes()
        } else {
            let mut rng = OsRng;
            let mut raw = [0u8; 16];
            rng.fill_bytes(&mut raw);
            raw.to_vec()
        };

        // LicenseRequest.ContentIdentification.WidevinePsshData
        let mut wv_pssh = pb::Writer::new();
        wv_pssh.bytes(1, &pssh.init_data);
        wv_pssh.varint(2, license_type_value);
        wv_pssh.bytes(3, &request_id);
        let wv_pssh_bytes = wv_pssh.into_vec();

        let mut content_id = pb::Writer::new();
        content_id.bytes(1, &wv_pssh_bytes);
        let content_id_bytes = content_id.into_vec();

        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0);
        let nonce: u64 = {
            let mut rng = OsRng;
            (rng.next_u32() as u64 % 2_000_000_000) + 1
        };

        let mut request = pb::Writer::new();
        request.bytes(1, &self.wvd.client_id);
        request.bytes(2, &content_id_bytes);
        request.varint(3, 1); // NEW
        request.varint(4, now);
        request.varint(6, 21); // VERSION_2_1
        request.varint(7, nonce);
        let request_bytes = request.into_vec();

        let (enc_context, mac_context) = derive_context(&request_bytes);
        let signature = pss_sign_sha1(&self.key, &request_bytes)?;

        let mut signed = pb::Writer::new();
        signed.varint(1, 1); // LICENSE_REQUEST
        signed.bytes(2, &request_bytes);
        signed.bytes(3, &signature);
        let challenge = signed.into_vec();

        self.contexts.push(LicenseContext {
            request_id,
            enc_context,
            mac_context,
        });
        Ok(challenge)
    }

    /// Parse a LICENSE SignedMessage from the license server and decrypt the
    /// content keys.
    pub fn parse_license(&mut self, license_message: &[u8]) -> Result<Vec<ContentKey>, String> {
        // SignedMessage
        let mut msg_type = 0u64;
        let mut msg_bytes: Option<&[u8]> = None;
        let mut signature: &[u8] = &[];
        let mut session_key_enc: &[u8] = &[];
        let mut oemcrypto_core: &[u8] = &[];
        let mut reader = pb::Reader::new(license_message);
        while let Some((field, value)) = reader.next()? {
            match field {
                1 => msg_type = pb::as_varint(value)?,
                2 => msg_bytes = Some(pb::as_bytes(value)?),
                3 => signature = pb::as_bytes(value)?,
                4 => session_key_enc = pb::as_bytes(value)?,
                9 => oemcrypto_core = pb::as_bytes(value)?,
                _ => {}
            }
        }
        if msg_type != 2 {
            return Err(format!("expected LICENSE SignedMessage type 2, got {msg_type}"));
        }
        let msg = msg_bytes.ok_or_else(|| "SignedMessage has no msg".to_string())?;
        if session_key_enc.is_empty() {
            return Err("license response has no session_key".into());
        }

        // License: id (field 1), repeated key (field 3)
        let mut request_id: &[u8] = &[];
        let mut key_containers: Vec<&[u8]> = Vec::new();
        let mut license_reader = pb::Reader::new(msg);
        while let Some((field, value)) = license_reader.next()? {
            match field {
                1 => {
                    let id_bytes = pb::as_bytes(value)?;
                    let mut id_reader = pb::Reader::new(id_bytes);
                    while let Some((id_field, id_value)) = id_reader.next()? {
                        if id_field == 1 {
                            request_id = pb::as_bytes(id_value)?;
                        }
                    }
                }
                3 => key_containers.push(pb::as_bytes(value)?),
                _ => {}
            }
        }

        let ctx_index = self
            .contexts
            .iter()
            .position(|c| c.request_id == request_id)
            .ok_or_else(|| "license request_id does not match any challenge from this session".to_string())?;
        let enc_context = self.contexts[ctx_index].enc_context.clone();
        let mac_context = self.contexts[ctx_index].mac_context.clone();

        let session_key = oaep_decrypt_sha1(&self.key, session_key_enc)?;
        let (enc_key, mac_key_server) = derive_keys(&enc_context, &mac_context, &session_key)?;

        if !hmac_sha256_verify(&mac_key_server, &[oemcrypto_core, msg], signature) {
            return Err("license signature mismatch (HMAC-SHA256)".into());
        }

        let mut keys: Vec<ContentKey> = Vec::new();
        for container in key_containers {
            let mut kid_bytes: &[u8] = &[];
            let mut iv_bytes: &[u8] = &[];
            let mut key_bytes: &[u8] = &[];
            let mut key_type: u64 = 1;
            let mut c_reader = pb::Reader::new(container);
            while let Some((field, value)) = c_reader.next()? {
                match field {
                    1 => kid_bytes = pb::as_bytes(value)?,
                    2 => iv_bytes = pb::as_bytes(value)?,
                    3 => key_bytes = pb::as_bytes(value)?,
                    4 => key_type = pb::as_varint(value)?,
                    _ => {}
                }
            }
            let type_name = match key_type {
                1 => "SIGNING",
                2 => "CONTENT",
                3 => "KEY_CONTROL",
                4 => "OPERATOR_SESSION",
                5 => "ENTITLEMENT",
                6 => "OEM_CONTENT",
                _ => "UNKNOWN",
            };
            if key_bytes.is_empty() {
                continue;
            }
            if type_name != "CONTENT" && type_name != "ENTITLEMENT" && type_name != "OEM_CONTENT" {
                // Signing/control keys are not directly used for media decryption.
                continue;
            }
            let decrypted = aes_cbc_decrypt(&enc_key, iv_bytes, key_bytes)?;
            let mut kid = kid_bytes.to_vec();
            if kid.is_empty() {
                kid = vec![0u8; 16];
            } else if kid.len() < 16 {
                kid.resize(16, 0);
            } else if kid.len() > 16 {
                kid.truncate(16);
            }
            keys.push(ContentKey {
                kid: hex_encode(&kid),
                key: hex_encode(&decrypted),
                key_type: type_name.to_string(),
            });
        }
        if keys.is_empty() {
            return Err("license contained no content keys".into());
        }
        self.contexts.remove(ctx_index);
        self.keys = keys.clone();
        Ok(keys)
    }

    pub fn keys_json(&self) -> String {
        let mut out = String::from("{\"keys\":[");
        for (i, k) in self.keys.iter().enumerate() {
            if i > 0 {
                out.push(',');
            }
            out.push_str(&format!(
                "{{\"kid\":\"{}\",\"key\":\"{}\",\"type\":\"{}\"}}",
                escape(&k.kid),
                escape(&k.key),
                escape(&k.key_type)
            ));
        }
        out.push_str("]}");
        out
    }

    pub fn keys_json_or_error(&self, error: &str) -> String {
        format!("{{\"error\":\"{}\"}}", escape(error))
    }
}

// ---------------------------------------------------------------------------
// CENC decryption via FFmpeg (needs the content key extracted above)
// ---------------------------------------------------------------------------

fn validate_hex(value: &str, what: &str) -> Result<String, String> {
    let v = value.trim().trim_start_matches("0x").to_ascii_lowercase();
    if v.is_empty() || v.chars().any(|c| !c.is_ascii_hexdigit()) {
        return Err(format!("{what} must be hex, got {value:?}"));
    }
    Ok(v)
}

/// Run ffmpeg and verify the output file. Inside a Dart/Flutter process the VM
/// may reap the child before wait() (ECHILD), so success is determined from
/// the output file + stderr instead of only the exit status.
fn run_ffmpeg_output(args: &[String], output: &str) -> Result<(), String> {
    let mut child = Command::new("ffmpeg")
        .args(["-v", "error", "-y"])
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("spawn ffmpeg: {e}"))?;
    let mut stderr_buf = Vec::new();
    if let Some(mut stderr_pipe) = child.stderr.take() {
        let _ = std::io::Read::read_to_end(&mut stderr_pipe, &mut stderr_buf);
    }
    let wait_ok = child.wait().map(|s| s.success()).unwrap_or(true);
    let output_ok = std::fs::metadata(output).map(|m| m.len() > 0).unwrap_or(false);
    if !wait_ok || !output_ok || !stderr_buf.is_empty() {
        return Err(format!(
            "ffmpeg failed: {}",
            String::from_utf8_lossy(&stderr_buf).trim()
        ));
    }
    Ok(())
}

/// Like `run_ffmpeg_output`, but tolerates non-fatal decoder/probe messages on
/// stderr (FFmpeg's HLS sample-AES path probes encrypted TS audio before
/// decrypting, which can emit AAC warnings while still producing valid output).
fn run_ffmpeg_output_lenient(args: &[String], output: &str) -> Result<(), String> {
    let mut child = Command::new("ffmpeg")
        .args(["-v", "error", "-y"])
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("spawn ffmpeg: {e}"))?;
    let mut stderr_buf = Vec::new();
    if let Some(mut stderr_pipe) = child.stderr.take() {
        let _ = std::io::Read::read_to_end(&mut stderr_pipe, &mut stderr_buf);
    }
    let wait_ok = child.wait().map(|s| s.success()).unwrap_or(true);
    let output_ok = std::fs::metadata(output).map(|m| m.len() > 0).unwrap_or(false);
    if !wait_ok || !output_ok {
        return Err(format!(
            "ffmpeg failed: {}",
            String::from_utf8_lossy(&stderr_buf).trim()
        ));
    }
    Ok(())
}

fn decrypt_with_option(input: &str, output: &str, flag: &str, value: &str) -> Result<(), String> {
    let codecs = input_drm_codecs_for_mux(input, None);
    let mut args: Vec<String> = vec![
        flag.to_string(),
        value.to_string(),
        "-i".into(),
        input.into(),
        "-map".into(),
        "0".into(),
        "-c".into(),
        "copy".into(),
    ];
    args.extend(drm_ffmpeg_args(&codecs));
    args.extend([
        "-movflags".into(),
        "+faststart".into(),
        "-f".into(),
        "mp4".into(),
        output.into(),
    ]);
    run_ffmpeg_output(&args, output)
}

/// AES-128-CBC decrypt with PKCS#7 unpadding (HLS `METHOD=AES-128` segments).
pub fn aes128_decrypt_pkcs7(key_hex: &str, iv_hex: &str, data: &[u8]) -> Result<Vec<u8>, String> {
    let key = hex_decode(&validate_hex(key_hex, "AES-128 key")?)?;
    let iv = hex_decode(&validate_hex(iv_hex, "AES-128 IV")?)?;
    aes_cbc_decrypt(&key, &iv, data)
}

/// Hand an HLS playlist URL to FFmpeg's native HLS demuxer (used for MPEG-TS
/// SAMPLE-AES: FFmpeg's `hls_sample_encryption` decrypts H.264 NAL units and
/// AAC/AC-3 frames while fetching keys, with our headers/user-agent attached).
pub fn fetch_hls_with_ffmpeg(url: &str, output: &str, headers_text: &str) -> Result<(), String> {
    let mut user_agent: Option<String> = None;
    let mut header_lines: Vec<String> = Vec::new();
    for line in headers_text.lines() {
        let line = line.trim();
        if line.is_empty() {
            continue;
        }
        if let Some((name, value)) = line.split_once(':') {
            if name.trim().eq_ignore_ascii_case("user-agent") {
                user_agent = Some(value.trim().to_string());
                continue;
            }
        }
        header_lines.push(format!("{line}\r\n"));
    }
    let mut args: Vec<String> = vec![
        "-allowed_extensions".into(),
        "ALL".into(),
        "-protocol_whitelist".into(),
        "file,http,https,tcp,tls,crypto,data".into(),
    ];
    if let Some(ua) = user_agent {
        args.push("-user_agent".into());
        args.push(ua);
    }
    if !header_lines.is_empty() {
        args.push("-headers".into());
        args.push(header_lines.join(""));
    }
    args.push("-i".into());
    args.push(url.to_string());
    args.extend([
        "-map".into(),
        "0:v:0?".into(),
        "-map".into(),
        "0:a:0?".into(),
        "-c".into(),
        "copy".into(),
        "-movflags".into(),
        "+faststart".into(),
        "-f".into(),
        "mp4".into(),
        output.into(),
    ]);
    run_ffmpeg_output_lenient(&args, output)
}

/// Remux a single TS/fMP4 HLS assembly into an MP4 without re-encoding.
pub fn remux_single(input: &str, output: &str) -> Result<(), String> {
    let codecs = input_drm_codecs_for_mux(input, None);
    let mut args: Vec<String> = vec![
        "-i".into(),
        input.into(),
        "-map".into(),
        "0:v:0?".into(),
        "-map".into(),
        "0:a:0?".into(),
        "-c".into(),
        "copy".into(),
    ];
    args.extend(drm_ffmpeg_args(&codecs));
    args.extend([
        "-movflags".into(),
        "+faststart".into(),
        "-f".into(),
        "mp4".into(),
        output.into(),
    ]);
    run_ffmpeg_output(&args, output)
}

pub fn decrypt_mp4_with_key(input: &str, output: &str, key_hex: &str) -> Result<(), String> {
    let key = validate_hex(key_hex, "decryption key")?;
    decrypt_with_option(input, output, "-decryption_key", &key)
}

/// Decrypt with multiple keys (key rotation / separate audio+video keys).
/// Uses FFmpeg's KID->key dictionary (`-decryption_keys kid=key:kid2=key2`),
/// falling back to trying each key individually if the dictionary is rejected.
pub fn decrypt_mp4_with_keys(input: &str, output: &str, keys: &[(String, String)]) -> Result<(), String> {
    if keys.is_empty() {
        return Err("no content keys provided".into());
    }
    let mut pairs: Vec<String> = Vec::new();
    for (kid, key) in keys {
        let key = validate_hex(key, "decryption key")?;
        if let Ok(kid) = validate_hex(kid, "key id") {
            if !kid.is_empty() {
                pairs.push(format!("{kid}={key}"));
                continue;
            }
        }
        // Missing KID: fall back to single-key attempt below.
        pairs.push(format!("00000000000000000000000000000000={key}"));
    }
    let dict = pairs.join(":");
    match decrypt_with_option(input, output, "-decryption_keys", &dict) {
        Ok(()) => Ok(()),
        Err(first_err) => {
            if keys.len() == 1 {
                return Err(first_err);
            }
            let mut last_err = first_err;
            for (_, key) in keys {
                let key = validate_hex(key, "decryption key")?;
                match decrypt_with_option(input, output, "-decryption_key", &key) {
                    Ok(()) => return Ok(()),
                    Err(e) => last_err = e,
                }
            }
            Err(last_err)
        }
    }
}

/// Decrypt an MP4/fMP4 with keys parsed from an external key map text
/// (`kid:key` / `assetId:key` lines). Used for PlayReady/FairPlay external-key
/// mode; returns a clear error when no keys are supplied (license-server-only
/// flows are not implemented).
pub fn decrypt_mp4_with_external_key_map(
    input: &str,
    output: &str,
    key_map_text: &str,
) -> Result<(), String> {
    let map = ExternalKeyMap::parse_text(key_map_text)?;
    if map.is_empty() {
        return Err(
            "no external content keys provided (PlayReady/FairPlay license server exchange / sealed CDM not supported)"
                .into(),
        );
    }
    let pairs = map.all_pairs();
    decrypt_mp4_with_keys(input, output, &pairs)
}

/// Mux a decrypted video file and a decrypted audio file without re-encoding.
pub fn mux_video_audio(video: &str, audio: &str, output: &str) -> Result<(), String> {
    let codecs = input_drm_codecs_for_mux(video, Some(audio));
    let mut args: Vec<String> = vec![
        "-i".into(),
        video.into(),
        "-i".into(),
        audio.into(),
        "-map".into(),
        "0:v:0".into(),
        "-map".into(),
        "1:a:0".into(),
        "-c".into(),
        "copy".into(),
        "-shortest".into(),
    ];
    args.extend(drm_ffmpeg_args(&codecs));
    args.extend([
        "-movflags".into(),
        "+faststart".into(),
        "-f".into(),
        "mp4".into(),
        output.into(),
    ]);
    run_ffmpeg_output(&args, output)
}


// ---------------------------------------------------------------------------
// CENC encrypted MP4-wrapped subtitle samples (wvtt / stpp)
// ---------------------------------------------------------------------------
//
// Parses fragmented MP4 subtitle tracks (moov/trak/stsd + sinf/frma/schm/tenc,
// moof/traf/tfhd/tfdt/trun, senc and saiz/saio or PIFF uuid sample-encryption
// boxes), decrypts samples with cenc/cens (AES-CTR), cbcs (AES-CBC pattern) or
// cbc1 (AES-CBC), and renders WebVTT (`wvtt` vttc/vtte) or raw TTML (`stpp`).

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CencSubsample {
    pub clear_bytes: u32,
    pub encrypted_bytes: u32,
}

#[derive(Debug, Clone)]
pub struct CencSubtitleSample {
    pub start_ms: f64,
    pub end_ms: f64,
    pub payload: Vec<u8>,
    pub encrypted: bool,
}

#[derive(Debug, Clone)]
pub struct CencSubtitleTrack {
    pub kind: String,
    pub encrypted: bool,
    pub scheme: Option<String>,
    pub track_kid: Option<String>,
    pub samples: Vec<CencSubtitleSample>,
}

#[derive(Debug, Clone)]
pub struct Fmp4SubtitleResult {
    pub kind: String,
    pub encrypted: bool,
    pub scheme: Option<String>,
    pub track_kid: Option<String>,
    pub raw_samples: Vec<Vec<u8>>,
    pub ttml: Option<String>,
    pub vtt: Option<String>,
}

enum AesAny {
    K128(Aes128),
    K192(Aes192),
    K256(Aes256),
}

impl AesAny {
    fn new(key: &[u8]) -> Result<AesAny, String> {
        match key.len() {
            16 => Ok(AesAny::K128(Aes128::new(GenericArray::from_slice(key)))),
            24 => Ok(AesAny::K192(Aes192::new(GenericArray::from_slice(key)))),
            32 => Ok(AesAny::K256(Aes256::new(GenericArray::from_slice(key)))),
            n => Err(format!("AES key must be 16/24/32 bytes, got {n}")),
        }
    }

    fn encrypt_block(&self, block: &mut [u8; 16]) {
        let mut ga = GenericArray::clone_from_slice(block);
        match self {
            AesAny::K128(c) => c.encrypt_block(&mut ga),
            AesAny::K192(c) => c.encrypt_block(&mut ga),
            AesAny::K256(c) => c.encrypt_block(&mut ga),
        }
        block.copy_from_slice(&ga);
    }

    fn decrypt_block(&self, block: &mut [u8; 16]) {
        let mut ga = GenericArray::clone_from_slice(block);
        match self {
            AesAny::K128(c) => c.decrypt_block(&mut ga),
            AesAny::K192(c) => c.decrypt_block(&mut ga),
            AesAny::K256(c) => c.decrypt_block(&mut ga),
        }
        block.copy_from_slice(&ga);
    }
}

fn normalize_iv(iv: &[u8]) -> [u8; 16] {
    let mut block = [0u8; 16];
    let n = iv.len().min(16);
    block[..n].copy_from_slice(&iv[..n]);
    block
}

fn increment_counter(counter: &mut [u8; 16]) {
    for i in (0..16).rev() {
        counter[i] = counter[i].wrapping_add(1);
        if counter[i] != 0 {
            break;
        }
    }
}

struct CtrStream {
    aes: AesAny,
    counter: [u8; 16],
    keystream: [u8; 16],
    pos: usize,
}

impl CtrStream {
    fn new(key: &[u8], iv: &[u8]) -> Result<CtrStream, String> {
        Ok(CtrStream {
            aes: AesAny::new(key)?,
            counter: normalize_iv(iv),
            keystream: [0u8; 16],
            pos: 16,
        })
    }

    fn next_block(&mut self) {
        self.keystream = self.counter;
        self.aes.encrypt_block(&mut self.keystream);
        increment_counter(&mut self.counter);
        self.pos = 0;
    }

    fn xor_slice(&mut self, target: &mut [u8]) {
        let mut written = 0usize;
        while written < target.len() {
            if self.pos >= 16 {
                self.next_block();
            }
            let n = (16 - self.pos).min(target.len() - written);
            for i in 0..n {
                target[written + i] ^= self.keystream[self.pos + i];
            }
            self.pos += n;
            written += n;
        }
    }
}

/// AES-CTR XOR with CENC IV handling (8-byte IV is the high 64 bits of the
/// 128-bit initial counter block, padded with 8 zero bytes).
pub fn cenc_aes_ctr_decrypt(key: &[u8], iv: &[u8], data: &[u8]) -> Result<Vec<u8>, String> {
    let mut out = data.to_vec();
    let mut stream = CtrStream::new(key, iv)?;
    stream.xor_slice(&mut out);
    Ok(out)
}

fn cbc_decrypt_region(
    aes: &AesAny,
    iv: &[u8],
    region: &mut [u8],
    crypt_blocks: u8,
    skip_blocks: u8,
) {
    let mut prev = normalize_iv(iv);
    let full_blocks = region.len() / 16;
    let use_pattern = crypt_blocks > 0;
    let cycle = crypt_blocks as usize + skip_blocks as usize;
    for b in 0..full_blocks {
        let encrypted = !use_pattern || (b % cycle) < crypt_blocks as usize;
        if !encrypted {
            continue;
        }
        let off = b * 16;
        let mut cipher_block = [0u8; 16];
        cipher_block.copy_from_slice(&region[off..off + 16]);
        let mut dec = cipher_block;
        aes.decrypt_block(&mut dec);
        for i in 0..16 {
            region[off + i] = dec[i] ^ prev[i];
        }
        prev = cipher_block;
    }
}

fn strip_pkcs7(data: &[u8]) -> &[u8] {
    if data.is_empty() {
        return data;
    }
    let pad = *data.last().unwrap() as usize;
    if pad == 0 || pad > 16 || pad > data.len() {
        return data;
    }
    if data[data.len() - pad..].iter().all(|&b| b as usize == pad) {
        &data[..data.len() - pad]
    } else {
        data
    }
}

/// Decrypt a cbcs/cbc1 CBC region (pattern `crypt_blocks` encrypted blocks
/// followed by `skip_blocks` clear blocks; 0/0 means all full blocks).
pub fn cenc_aes_cbc_decrypt(
    key: &[u8],
    iv: &[u8],
    data: &[u8],
    crypt_blocks: u8,
    skip_blocks: u8,
) -> Result<Vec<u8>, String> {
    let aes = AesAny::new(key)?;
    let mut out = data.to_vec();
    cbc_decrypt_region(&aes, iv, &mut out, crypt_blocks, skip_blocks);
    Ok(out)
}

/// Decrypt one CENC/CENS/CBCS/CBC1 sample given its per-sample or constant IV
/// and optional subsample map (empty = whole sample encrypted).
pub fn cenc_decrypt_sample(
    key: &[u8],
    iv: &[u8],
    data: &[u8],
    scheme: &str,
    subsamples: &[CencSubsample],
    crypt_blocks: u8,
    skip_blocks: u8,
) -> Result<Vec<u8>, String> {
    let scheme = scheme.to_ascii_lowercase();
    let ranges: Vec<(usize, usize)> = if subsamples.is_empty() {
        vec![(0usize, data.len())]
    } else {
        subsamples
            .iter()
            .map(|s| (s.clear_bytes as usize, s.encrypted_bytes as usize))
            .collect()
    };
    if scheme == "cenc" || scheme == "cens" {
        let mut out = data.to_vec();
        let mut stream: Option<CtrStream> = None;
        let mut cursor = 0usize;
        for (clear, enc) in ranges {
            if cursor + clear + enc > out.len() {
                return Err("CENC subsample range exceeds sample length".into());
            }
            cursor += clear;
            if enc > 0 {
                if stream.is_none() {
                    stream = Some(CtrStream::new(key, iv)?);
                }
                let stream_ref = stream.as_mut().unwrap();
                if scheme == "cens" && crypt_blocks > 0 {
                    let mut remaining = enc;
                    let mut block_idx = 0usize;
                    let cycle = crypt_blocks as usize + skip_blocks as usize;
                    while remaining > 0 {
                        let take = remaining.min(16);
                        let crypted = (block_idx % cycle) < crypt_blocks as usize;
                        if crypted {
                            stream_ref.xor_slice(&mut out[cursor..cursor + take]);
                        }
                        cursor += take;
                        remaining -= take;
                        block_idx += 1;
                    }
                } else {
                    stream_ref.xor_slice(&mut out[cursor..cursor + enc]);
                    cursor += enc;
                }
            }
        }
        return Ok(out);
    }
    if scheme == "cbcs" {
        let aes = AesAny::new(key)?;
        let mut out = data.to_vec();
        let mut cursor = 0usize;
        for (clear, enc) in ranges {
            if cursor + clear + enc > out.len() {
                return Err("CBCS subsample range exceeds sample length".into());
            }
            cursor += clear;
            if enc > 0 {
                cbc_decrypt_region(
                    &aes,
                    iv,
                    &mut out[cursor..cursor + enc],
                    crypt_blocks,
                    skip_blocks,
                );
                cursor += enc;
            }
        }
        return Ok(out);
    }
    if scheme == "cbc1" {
        let aes = AesAny::new(key)?;
        let mut result = Vec::with_capacity(data.len());
        let mut cursor = 0usize;
        for (clear, enc) in ranges {
            if cursor + clear + enc > data.len() {
                return Err("CBC1 subsample range exceeds sample length".into());
            }
            result.extend_from_slice(&data[cursor..cursor + clear]);
            cursor += clear;
            if enc > 0 {
                let mut region = data[cursor..cursor + enc].to_vec();
                cbc_decrypt_region(&aes, iv, &mut region, 0, 0);
                result.extend_from_slice(strip_pkcs7(&region));
                cursor += enc;
            }
        }
        if cursor < data.len() {
            result.extend_from_slice(&data[cursor..]);
        }
        return Ok(result);
    }
    Err(format!("unsupported CENC scheme {scheme:?}"))
}

#[derive(Debug, Clone)]
struct BoxRef {
    typ: String,
    start: usize,
    body: usize,
    end: usize,
    uuid: Option<[u8; 16]>,
}

fn fourcc(data: &[u8], off: usize) -> String {
    if off + 4 > data.len() {
        return String::new();
    }
    String::from_utf8_lossy(&data[off..off + 4]).to_string()
}

fn parse_boxes(data: &[u8], start: usize, end: usize) -> Vec<BoxRef> {
    let mut out = Vec::new();
    let mut off = start;
    while off + 8 <= end && off + 8 <= data.len() {
        let size32 = u32::from_be_bytes(data[off..off + 4].try_into().unwrap()) as usize;
        let typ = fourcc(data, off + 4);
        let (size, header) = if size32 == 1 {
            if off + 16 > end || off + 16 > data.len() {
                break;
            }
            (
                u64::from_be_bytes(data[off + 8..off + 16].try_into().unwrap()) as usize,
                16usize,
            )
        } else if size32 == 0 {
            (end - off, 8usize)
        } else {
            (size32, 8usize)
        };
        if size < header || off + size > end || off + size > data.len() {
            break;
        }
        let mut body = off + header;
        let mut uuid = None;
        if typ == "uuid" {
            if body + 16 > off + size {
                break;
            }
            let mut u = [0u8; 16];
            u.copy_from_slice(&data[body..body + 16]);
            uuid = Some(u);
            body += 16;
        }
        out.push(BoxRef {
            typ,
            start: off,
            body,
            end: off + size,
            uuid,
        });
        off += size;
    }
    out
}

fn first_box<'a>(boxes: &'a [BoxRef], typ: &str) -> Option<&'a BoxRef> {
    boxes.iter().find(|b| b.typ == typ)
}

fn read_u16(data: &[u8], off: usize) -> Option<u16> {
    data.get(off..off + 2)
        .map(|b| u16::from_be_bytes(b.try_into().unwrap()))
}

fn read_u32(data: &[u8], off: usize) -> Option<u32> {
    data.get(off..off + 4)
        .map(|b| u32::from_be_bytes(b.try_into().unwrap()))
}

fn read_u64(data: &[u8], off: usize) -> Option<u64> {
    data.get(off..off + 8)
        .map(|b| u64::from_be_bytes(b.try_into().unwrap()))
}

fn read_i32(data: &[u8], off: usize) -> Option<i32> {
    data.get(off..off + 4)
        .map(|b| i32::from_be_bytes(b.try_into().unwrap()))
}

#[derive(Debug, Clone)]
struct TrackEncryption {
    scheme: String,
    is_protected: bool,
    per_sample_iv_size: u8,
    kid: Vec<u8>,
    constant_iv: Option<Vec<u8>>,
    crypt_blocks: u8,
    skip_blocks: u8,
}

impl TrackEncryption {
    fn kid_hex(&self) -> String {
        hex_encode(&self.kid)
    }
}

fn parse_tenc(data: &[u8], b: &BoxRef, scheme: Option<&str>) -> Option<TrackEncryption> {
    if b.body + 24 > b.end {
        return None;
    }
    let mut p = b.body + 4;
    p += 1; // reserved
    let pattern = data.get(p).copied()?;
    p += 1;
    let is_protected = *data.get(p)? != 0;
    p += 1;
    let per_sample_iv_size = *data.get(p)?;
    p += 1;
    let kid = data.get(p..p + 16)?.to_vec();
    p += 16;
    let mut constant_iv = None;
    if is_protected && per_sample_iv_size == 0 && p < b.end {
        let n = *data.get(p)? as usize;
        p += 1;
        if n > 0 && p + n <= b.end {
            constant_iv = Some(data[p..p + n].to_vec());
        }
    }
    Some(TrackEncryption {
        scheme: scheme.unwrap_or("cenc").to_string(),
        is_protected,
        per_sample_iv_size,
        kid,
        constant_iv,
        crypt_blocks: (pattern >> 4) & 0x0f,
        skip_blocks: pattern & 0x0f,
    })
}

fn parse_sinf_box_data(
    data: &[u8],
    child: &BoxRef,
) -> (Option<String>, Option<String>, Option<TrackEncryption>) {
    let mut kind: Option<String> = None;
    let mut scheme: Option<String> = None;
    let mut enc: Option<TrackEncryption> = None;
    let boxes = parse_boxes(data, child.body, child.end);
    for sbx in &boxes {
        match sbx.typ.as_str() {
            "frma" if sbx.body + 4 <= sbx.end => {
                kind = Some(fourcc(data, sbx.body));
            }
            "schm" if sbx.body + 8 <= sbx.end => {
                scheme = Some(fourcc(data, sbx.body + 4).trim().to_ascii_lowercase());
            }
            _ => {}
        }
    }
    for sbx in &boxes {
        if sbx.typ == "schi" {
            for c in parse_boxes(data, sbx.body, sbx.end) {
                if c.typ == "tenc" || c.typ == "tenv" {
                    enc = parse_tenc(data, &c, scheme.as_deref());
                }
            }
        }
    }
    if let (Some(e), Some(sc)) = (enc.as_mut(), scheme.as_deref()) {
        e.scheme = sc.to_string();
    }
    (kind, scheme, enc)
}

struct TrackInfo {
    track_id: u32,
    timescale: u32,
    kind: String,
    encryption: Option<TrackEncryption>,
}

fn parse_moov_track(data: &[u8], moov: &BoxRef) -> Option<TrackInfo> {
    for trak in parse_boxes(data, moov.body, moov.end) {
        if trak.typ != "trak" {
            continue;
        }
        let mut track_id: Option<u32> = None;
        let mut timescale = 1000u32;
        let mut kind: Option<String> = None;
        let mut encryption: Option<TrackEncryption> = None;
        for b in parse_boxes(data, trak.body, trak.end) {
            if b.typ == "tkhd" && b.body + 20 <= b.end {
                let version = data[b.body];
                let off = b.body + if version == 1 { 20 } else { 12 };
                track_id = read_u32(data, off);
            } else if b.typ == "mdia" {
                for m in parse_boxes(data, b.body, b.end) {
                    if m.typ == "mdhd" && m.body + 20 <= m.end {
                        let version = data[m.body];
                        let off = m.body + if version == 1 { 20 } else { 12 };
                        if let Some(ts) = read_u32(data, off) {
                            if ts > 0 {
                                timescale = ts;
                            }
                        }
                    } else if m.typ == "minf" {
                        for mi in parse_boxes(data, m.body, m.end) {
                            if mi.typ != "stbl" {
                                continue;
                            }
                            for sb in parse_boxes(data, mi.body, mi.end) {
                                if sb.typ != "stsd" || sb.body + 8 > sb.end {
                                    continue;
                                }
                                let entry_count =
                                    read_u32(data, sb.body + 4).unwrap_or(0) as usize;
                                let mut off = sb.body + 8;
                                for _ in 0..entry_count {
                                    let entries = parse_boxes(data, off, sb.end);
                                    if entries.is_empty() {
                                        break;
                                    }
                                    let entry = &entries[0];
                                    off = entry.end;
                                    let mut sinf_kind: Option<String> = None;
                                    let mut sinf_enc: Option<TrackEncryption> = None;
                                    let mut sinf_scheme: Option<String> = None;
                                    if entry.body + 8 <= entry.end {
                                        for child in parse_boxes(data, entry.body + 8, entry.end)
                                        {
                                            if child.typ == "sinf" {
                                                let (k, sc, en) = parse_sinf_box_data(data, &child);
                                                if k.is_some() { sinf_kind = k; }
                                                if sc.is_some() { sinf_scheme = sc; }
                                                if en.is_some() { sinf_enc = en; }
                                            }
                                        }
                                        if sinf_enc.is_none() {
                                            // stpp/wvtt sample entries may have
                                            // null-terminated strings before
                                            // child boxes; locate `sinf` by header.
                                            let mut i = entry.body + 12;
                                            while i + 4 <= entry.end {
                                                if &data[i..i + 4] == b"sinf" {
                                                    let box_start = i - 4;
                                                    let sz = read_u32(data, box_start)
                                                        .unwrap_or(0) as usize;
                                                    if sz >= 16 && box_start + sz <= entry.end {
                                                        let child = BoxRef {
                                                            typ: "sinf".to_string(),
                                                            start: box_start,
                                                            body: box_start + 8,
                                                            end: box_start + sz,
                                                            uuid: None,
                                                        };
                                                        let (k, sc, en) =
                                                            parse_sinf_box_data(data, &child);
                                                        if k.is_some() { sinf_kind = k; }
                                                        if sc.is_some() { sinf_scheme = sc; }
                                                        if en.is_some() { sinf_enc = en; }
                                                        if sinf_enc.is_some() {
                                                            break;
                                                        }
                                                    }
                                                }
                                                i += 1;
                                            }
                                        }
                                    }
                                    let candidate = if entry.typ == "wvtt" || entry.typ == "stpp" {
                                        Some(entry.typ.clone())
                                    } else {
                                        sinf_kind
                                    };
                                    if let Some(k) = candidate {
                                        if k == "wvtt" || k == "stpp" {
                                            if kind.is_none() {
                                                kind = Some(k);
                                                encryption = sinf_enc;
                                                if let (Some(e), Some(s)) =
                                                    (encryption.as_mut(), sinf_scheme.as_deref())
                                                {
                                                    e.scheme = s.to_string();
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        if let (Some(k), Some(id)) = (kind, track_id) {
            return Some(TrackInfo {
                track_id: id,
                timescale: if timescale == 0 { 1000 } else { timescale },
                kind: k,
                encryption,
            });
        }
    }
    None
}

#[derive(Debug, Clone, Default)]
struct SampleAux {
    iv: Option<Vec<u8>>,
    subsamples: Option<Vec<CencSubsample>>,
    override_kid: Option<String>,
}

fn parse_senc(
    data: &[u8],
    b: &BoxRef,
    tenc: Option<&TrackEncryption>,
    expected_count: usize,
) -> Vec<SampleAux> {
    if b.body + 4 > b.end {
        return Vec::new();
    }
    let flags = read_u32(data, b.body).unwrap_or(0) & 0xffffff;
    let mut p = b.body + 4;
    let mut iv_size = tenc.map(|t| t.per_sample_iv_size).unwrap_or(0) as usize;
    let mut override_kid: Option<String> = None;
    if flags & 0x1 != 0 {
        if p + 20 > b.end {
            return Vec::new();
        }
        p += 3;
        iv_size = data[p] as usize;
        p += 1;
        override_kid = Some(hex_encode(&data[p..p + 16]));
        p += 16;
    }
    let sample_count = match read_u32(data, p) {
        Some(v) => v as usize,
        None => return Vec::new(),
    };
    p += 4;
    let use_subsamples = flags & 0x2 != 0;
    if iv_size == 0 && tenc.and_then(|t| t.constant_iv.as_ref()).is_none() && sample_count > 0 {
        if !use_subsamples {
            let remaining = b.end.saturating_sub(p);
            if remaining >= sample_count * 8 {
                let inferred = remaining / sample_count;
                if inferred == 8 || inferred == 16 {
                    iv_size = inferred;
                }
            }
        }
        if iv_size == 0 {
            iv_size = 8;
        }
    }
    let mut out = Vec::new();
    for _ in 0..sample_count {
        let mut iv = None;
        if iv_size > 0 {
            if p + iv_size > b.end {
                break;
            }
            iv = Some(data[p..p + iv_size].to_vec());
            p += iv_size;
        }
        let mut subs = None;
        if use_subsamples {
            let n = match read_u16(data, p) {
                Some(v) => v as usize,
                None => break,
            };
            p += 2;
            let mut list = Vec::with_capacity(n);
            let mut ok = true;
            for _ in 0..n {
                if p + 6 > b.end {
                    ok = false;
                    break;
                }
                let clear = read_u16(data, p).unwrap_or(0) as u32;
                let enc = read_u32(data, p + 2).unwrap_or(0);
                p += 6;
                list.push(CencSubsample {
                    clear_bytes: clear,
                    encrypted_bytes: enc,
                });
            }
            if !ok {
                break;
            }
            subs = Some(list);
        }
        out.push(SampleAux {
            iv,
            subsamples: subs,
            override_kid: override_kid.clone(),
        });
    }
    if expected_count > 0 && out.len() > expected_count {
        out.truncate(expected_count);
    }
    out
}

fn parse_saiz(data: &[u8], b: &BoxRef) -> Option<Vec<usize>> {
    if b.body + 9 > b.end {
        return None;
    }
    let version = data[b.body];
    let mut p = b.body + 4;
    if version > 0 {
        if p + 8 > b.end {
            return None;
        }
        p += 8;
    }
    let default_size = *data.get(p)? as usize;
    p += 1;
    let count = read_u32(data, p)? as usize;
    p += 4;
    if default_size != 0 {
        return Some(vec![default_size; count]);
    }
    if p + count > b.end {
        return None;
    }
    Some(data[p..p + count].iter().map(|&x| x as usize).collect())
}

fn parse_saio(data: &[u8], b: &BoxRef) -> Option<Vec<u64>> {
    if b.body + 8 > b.end {
        return None;
    }
    let version = data[b.body];
    let mut p = b.body + 4;
    if version > 0 {
        if p + 8 > b.end {
            return None;
        }
        p += 8;
    }
    let count = read_u32(data, p)? as usize;
    p += 4;
    let mut offsets = Vec::with_capacity(count);
    for _ in 0..count {
        if version == 0 {
            let v = read_u32(data, p)? as u64;
            p += 4;
            offsets.push(v);
        } else {
            let v = read_u64(data, p)?;
            p += 8;
            offsets.push(v);
        }
    }
    Some(offsets)
}

fn parse_aux_records(
    data: &[u8],
    base: usize,
    sizes: &[usize],
    iv_size: usize,
) -> Vec<SampleAux> {
    let mut out = Vec::new();
    let mut p = base;
    for &size in sizes {
        if size == 0 {
            out.push(SampleAux::default());
            continue;
        }
        if p + size > data.len() {
            break;
        }
        let rec = &data[p..p + size];
        p += size;
        let mut rp = 0usize;
        let mut iv = None;
        if iv_size > 0 && rp + iv_size <= rec.len() {
            iv = Some(rec[rp..rp + iv_size].to_vec());
            rp += iv_size;
        }
        let mut subs = None;
        if rp + 2 <= rec.len() {
            let n = read_u16(rec, rp).unwrap_or(0) as usize;
            if rp + 2 + n * 6 == rec.len() {
                rp += 2;
                let mut list = Vec::with_capacity(n);
                for _ in 0..n {
                    let clear = read_u16(rec, rp).unwrap_or(0) as u32;
                    let enc = read_u32(rec, rp + 2).unwrap_or(0);
                    rp += 6;
                    list.push(CencSubsample {
                        clear_bytes: clear,
                        encrypted_bytes: enc,
                    });
                }
                subs = Some(list);
            }
        }
        out.push(SampleAux {
            iv,
            subsamples: subs,
            override_kid: None,
        });
    }
    out
}

fn resolve_content_key<'a>(
    keys: &'a [(String, String)],
    kid_hex: &str,
) -> Result<Vec<u8>, String> {
    let want = {
        let mut t = kid_hex.trim().trim_start_matches("0x").to_ascii_lowercase();
        if !t.is_empty() && t.len() < 32 {
            t = format!("{:0>32}", t);
        }
        t
    };
    if !want.is_empty() {
        for (kid, key) in keys {
            let mut have = kid.trim().trim_start_matches("0x").replace('-', "").to_ascii_lowercase();
            if !have.is_empty() && have.len() < 32 {
                have = format!("{:0>32}", have);
            }
            if have == want {
                return hex_decode(key);
            }
        }
    }
    if keys.len() == 1 {
        return hex_decode(&keys[0].1);
    }
    if want.is_empty() {
        if let Some((_, key)) = keys.first() {
            return hex_decode(key);
        }
    }
    Err(format!(
        "no content key for subtitle track KID {}",
        if want.is_empty() { "(unknown)" } else { &want }
    ))
}

/// Parse an fMP4 subtitle track and decrypt all encrypted samples. Returns
/// `Ok(None)` when no `wvtt`/`stpp` track is present.
pub fn parse_cenc_subtitle_fmp4(
    data: &[u8],
    keys: &[(String, String)],
) -> Result<Option<CencSubtitleTrack>, String> {
    let top = parse_boxes(data, 0, data.len());
    let moov = match first_box(&top, "moov") {
        Some(m) => m,
        None => return Ok(None),
    };
    let track = match parse_moov_track(data, moov) {
        Some(t) => t,
        None => return Ok(None),
    };
    let track_enc = track.encryption.clone();
    let scheme = track_enc
        .as_ref()
        .map(|e| e.scheme.clone())
        .unwrap_or_else(|| "cenc".to_string());
    let mut samples: Vec<CencSubtitleSample> = Vec::new();
    let mut any_encrypted = track_enc.as_ref().map(|e| e.is_protected).unwrap_or(false);

    for (bi, moof) in top.iter().enumerate() {
        if moof.typ != "moof" {
            continue;
        }
        let mut mdat: Option<&BoxRef> = None;
        for cand in top.iter().skip(bi + 1) {
            if cand.typ == "mdat" {
                mdat = Some(cand);
                break;
            }
            if cand.typ == "moof" {
                break;
            }
        }
        for traf in parse_boxes(data, moof.body, moof.end) {
            if traf.typ != "traf" {
                continue;
            }
            let children = parse_boxes(data, traf.body, traf.end);
            let mut tf_track: Option<u32> = None;
            let mut base_data_offset: Option<u64> = None;
            let mut default_duration: u32 = 0;
            let mut default_size: u32 = 0;
            let mut base_time: Option<u64> = None;
            let mut truns: Vec<&BoxRef> = Vec::new();
            let mut senc_box: Option<&BoxRef> = None;
            let mut saiz_box: Option<&BoxRef> = None;
            let mut saio_box: Option<&BoxRef> = None;
            for b in &children {
                match b.typ.as_str() {
                    "tfhd" if b.body + 8 <= b.end => {
                        let flags = read_u32(data, b.body).unwrap_or(0) & 0xffffff;
                        let mut p = b.body + 4;
                        tf_track = read_u32(data, p);
                        p += 4;
                        if flags & 0x01 != 0 && p + 8 <= b.end {
                            base_data_offset = read_u64(data, p);
                            p += 8;
                        }
                        if flags & 0x02 != 0 {
                            p += 4;
                        }
                        if flags & 0x08 != 0 && p + 4 <= b.end {
                            default_duration = read_u32(data, p).unwrap_or(0);
                            p += 4;
                        }
                        if flags & 0x10 != 0 && p + 4 <= b.end {
                            default_size = read_u32(data, p).unwrap_or(0);
                        }
                    }
                    "tfdt" if b.body + 8 <= b.end => {
                        let version = data[b.body];
                        base_time = if version == 1 && b.body + 12 <= b.end {
                            read_u64(data, b.body + 4)
                        } else {
                            read_u32(data, b.body + 4).map(|v| v as u64)
                        };
                    }
                    "trun" => truns.push(b),
                    "senc" => senc_box = Some(b),
                    "uuid" => {
                        let piff = [
                            0xa2u8, 0x39, 0x4f, 0x52, 0x5a, 0x9b, 0x4f, 0x14, 0xa2, 0x44, 0x6c,
                            0x42, 0x7c, 0x64, 0x8d, 0xf4,
                        ];
                        if b.uuid == Some(piff) && senc_box.is_none() {
                            senc_box = Some(b);
                        }
                    }
                    "saiz" => saiz_box = Some(b),
                    "saio" => saio_box = Some(b),
                    _ => {}
                }
            }
            if tf_track != Some(track.track_id) {
                continue;
            }
            let mut current_time: i128 = base_time.unwrap_or(0) as i128;
            let mut next_data_offset = mdat.map(|m| m.body).unwrap_or(moof.end) as i64;
            let mut raw_samples: Vec<(usize, usize, f64, f64)> = Vec::new();
            for trun in truns {
                if trun.body + 8 > trun.end {
                    continue;
                }
                let flags = read_u32(data, trun.body).unwrap_or(0) & 0xffffff;
                let mut p = trun.body + 4;
                let count = read_u32(data, p).unwrap_or(0) as usize;
                p += 4;
                let mut data_offset: Option<i64> = None;
                if flags & 0x001 != 0 && p + 4 <= trun.end {
                    data_offset = read_i32(data, p).map(|v| v as i64);
                    p += 4;
                }
                if flags & 0x004 != 0 && p + 4 <= trun.end {
                    p += 4;
                }
                let mut pos = if let Some(off) = data_offset {
                    (base_data_offset.unwrap_or(moof.start as u64) as i64) + off
                } else {
                    next_data_offset
                };
                for _ in 0..count {
                    let dur = if flags & 0x100 != 0 && p + 4 <= trun.end {
                        let v = read_u32(data, p).unwrap_or(0);
                        p += 4;
                        v
                    } else {
                        default_duration
                    };
                    let size = if flags & 0x200 != 0 && p + 4 <= trun.end {
                        let v = read_u32(data, p).unwrap_or(0);
                        p += 4;
                        v
                    } else {
                        default_size
                    } as usize;
                    if flags & 0x400 != 0 && p + 4 <= trun.end {
                        p += 4;
                    }
                    if flags & 0x800 != 0 && p + 4 <= trun.end {
                        p += 4;
                    }
                    let start_ms = current_time as f64 * 1000.0 / track.timescale as f64;
                    let end_ms = (current_time + dur as i128) as f64 * 1000.0
                        / track.timescale as f64;
                    raw_samples.push((pos.max(0) as usize, size, start_ms, end_ms));
                    pos += size as i64;
                    current_time += dur as i128;
                    next_data_offset = pos;
                }
            }
            if raw_samples.is_empty() {
                continue;
            }
            let mut aux_list: Option<Vec<SampleAux>> = None;
            if let Some(sb) = senc_box {
                aux_list = Some(parse_senc(
                    data,
                    sb,
                    track_enc.as_ref(),
                    raw_samples.len(),
                ));
            }
            if aux_list.as_ref().map(|v| v.is_empty()).unwrap_or(true) {
                if let (Some(saiz_b), Some(saio_b)) = (saiz_box, saio_box) {
                    if let (Some(sizes), Some(offsets)) =
                        (parse_saiz(data, saiz_b), parse_saio(data, saio_b))
                    {
                        if !offsets.is_empty() {
                            let iv_size = track_enc
                                .as_ref()
                                .map(|e| e.per_sample_iv_size as usize)
                                .unwrap_or(0);
                            let total: usize = sizes.iter().sum();
                            let candidates =
                                [moof.start as u64 + offsets[0], offsets[0]];
                            for base in candidates {
                                let base = base as usize;
                                if base + total <= data.len() {
                                    let parsed = parse_aux_records(data, base, &sizes, iv_size);
                                    if !parsed.is_empty() {
                                        aux_list = Some(parsed);
                                        break;
                                    }
                                }
                            }
                        }
                    }
                }
            }
            let aux_vec = aux_list.unwrap_or_default();
            for (i, (pos, size, start_ms, end_ms)) in raw_samples.into_iter().enumerate() {
                let mut payload = if size > 0 && pos + size <= data.len() {
                    data[pos..pos + size].to_vec()
                } else {
                    Vec::new()
                };
                let enc_info = track_enc.as_ref();
                let is_protected = enc_info.map(|e| e.is_protected).unwrap_or(false);
                let mut sample_encrypted = false;
                if is_protected && !payload.is_empty() {
                    let info = enc_info.unwrap();
                    any_encrypted = true;
                    sample_encrypted = true;
                    let aux = aux_vec.get(i);
                    let iv = aux
                        .and_then(|a| a.iv.clone())
                        .or_else(|| info.constant_iv.clone())
                        .ok_or_else(|| {
                            format!("encrypted subtitle sample {i} has no IV")
                        })?;
                    let kid = aux
                        .and_then(|a| a.override_kid.clone())
                        .unwrap_or_else(|| info.kid_hex());
                    let key = resolve_content_key(keys, &kid)?;
                    let subs = aux
                        .and_then(|a| a.subsamples.clone())
                        .unwrap_or_default();
                    payload = cenc_decrypt_sample(
                        &key,
                        &iv,
                        &payload,
                        &info.scheme,
                        &subs,
                        info.crypt_blocks,
                        info.skip_blocks,
                    )
                    .map_err(|e| format!("CENC subtitle sample {i} decrypt failed: {e}"))?;
                }
                samples.push(CencSubtitleSample {
                    start_ms,
                    end_ms,
                    payload,
                    encrypted: sample_encrypted,
                });
            }
        }
    }
    if samples.is_empty() {
        return Ok(None);
    }
    Ok(Some(CencSubtitleTrack {
        kind: track.kind,
        encrypted: any_encrypted,
        scheme: Some(scheme),
        track_kid: track_enc.as_ref().map(|e| e.kid_hex()),
        samples,
    }))
}

fn parse_sample_boxes(data: &[u8]) -> Vec<BoxRef> {
    parse_boxes(data, 0, data.len())
}

fn vtt_timestamp(ms: f64) -> String {
    let total = ms.round().max(0.0) as u64;
    let h = total / 3_600_000;
    let m = (total % 3_600_000) / 60_000;
    let s = (total % 60_000) / 1000;
    let milli = total % 1000;
    format!("{h:02}:{m:02}:{s:02}.{milli:03}")
}

/// Render a parsed/decrypted subtitle track into WebVTT (`wvtt` cues) and/or
/// raw TTML XML (`stpp` samples).
pub fn render_fmp4_subtitle(track: &CencSubtitleTrack) -> Fmp4SubtitleResult {
    let raw_samples: Vec<Vec<u8>> = track.samples.iter().map(|s| s.payload.clone()).collect();
    let mut vtt = None;
    let mut ttml = None;
    if track.kind == "wvtt" {
        let mut cues = Vec::new();
        for s in &track.samples {
            for b in parse_sample_boxes(&s.payload) {
                if b.typ != "vttc" {
                    continue;
                }
                let mut cue_id: Option<String> = None;
                let mut settings: Option<String> = None;
                let mut text: Option<String> = None;
                for c in parse_boxes(&s.payload, b.body, b.end) {
                    let raw = String::from_utf8_lossy(&s.payload[c.body..c.end])
                        .replace('\0', "");
                    match c.typ.as_str() {
                        "payl" => text = Some(raw),
                        "sttg" => settings = Some(raw),
                        "iden" => cue_id = Some(raw),
                        _ => {}
                    }
                }
                if let Some(payload) = text {
                    let header = format!(
                        "{} --> {}{}",
                        vtt_timestamp(s.start_ms),
                        vtt_timestamp(s.end_ms),
                        settings
                            .as_deref()
                            .map(|x| x.trim())
                            .filter(|x| !x.is_empty())
                            .map(|x| format!(" {x}"))
                            .unwrap_or_default()
                    );
                    let id = cue_id
                        .as_deref()
                        .map(|x| x.trim())
                        .filter(|x| !x.is_empty())
                        .map(|x| format!("{x}\n"))
                        .unwrap_or_default();
                    cues.push(format!("{id}{header}\n{}", payload.trim()));
                }
            }
        }
        if !cues.is_empty() {
            vtt = Some(format!("WEBVTT\n\n{}\n", cues.join("\n\n")));
        }
    } else if track.kind == "stpp" {
        let mut parts = Vec::new();
        for s in &track.samples {
            let txt = String::from_utf8_lossy(&s.payload)
                .replace('\u{feff}', "")
                .replace('\0', "");
            let trimmed = txt.trim();
            if !trimmed.is_empty() {
                parts.push(trimmed.to_string());
            }
        }
        if !parts.is_empty() {
            ttml = Some(parts.join("\n"));
        }
    }
    Fmp4SubtitleResult {
        kind: track.kind.clone(),
        encrypted: track.encrypted,
        scheme: track.scheme.clone(),
        track_kid: track.track_kid.clone(),
        raw_samples,
        ttml,
        vtt,
    }
}

/// Parse, decrypt and render an fMP4 `wvtt`/`stpp` subtitle track. Returns
/// `Ok(None)` if no such track exists.
pub fn decrypt_cenc_subtitle_fmp4(
    data: &[u8],
    keys: &[(String, String)],
) -> Result<Option<Fmp4SubtitleResult>, String> {
    let track = match parse_cenc_subtitle_fmp4(data, keys)? {
        Some(t) => t,
        None => return Ok(None),
    };
    Ok(Some(render_fmp4_subtitle(&track)))
}

/// Decrypt an encrypted/clear fMP4 subtitle file and write a valid output:
/// `wvtt` -> WebVTT cues, `stpp` -> raw XML TTML (unless the output path ends
/// in `.vtt`, in which case the TTML text is written as-is). Returns the kind
/// (`wvtt` or `stpp`).
pub fn decrypt_cenc_subtitle_to_file(
    input: &str,
    output: &str,
    keys: &[(String, String)],
) -> Result<String, String> {
    let data = std::fs::read(input).map_err(|e| format!("read {input}: {e}"))?;
    let result = decrypt_cenc_subtitle_fmp4(&data, keys)?
        .ok_or_else(|| "no wvtt/stpp subtitle track found".to_string())?;
    let out_text = if result.kind == "wvtt" {
        result
            .vtt
            .ok_or_else(|| "wvtt track produced no cues".to_string())?
    } else {
        result
            .ttml
            .ok_or_else(|| "stpp track produced no samples".to_string())?
    };
    std::fs::write(output, out_text).map_err(|e| format!("write {output}: {e}"))?;
    Ok(result.kind)
}

/// Convenience helper returning the rendered subtitle text (WebVTT for wvtt,
/// raw TTML for stpp).
pub fn extract_subtitle_text_from_fmp4(
    data: &[u8],
    keys: &[(String, String)],
) -> Result<Option<String>, String> {
    Ok(decrypt_cenc_subtitle_fmp4(data, keys)?.and_then(|r| {
        if r.kind == "wvtt" {
            r.vtt
        } else {
            r.ttml
        }
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use rsa::pkcs1::EncodeRsaPrivateKey;
    use std::process::Stdio;

    fn make_wvd(key: &RsaPrivateKey, device_type: u8) -> Vec<u8> {
        let der = key.to_pkcs1_der().expect("pkcs1 der").as_bytes().to_vec();
        let mut cid = pb::Writer::new();
        cid.varint(1, 1); // type = DRM_DEVICE_CERTIFICATE
        cid.bytes(2, b"test-client-token");
        Wvd {
            device_type,
            security_level: 3,
            private_key_der: der,
            client_id: cid.into_vec(),
        }
        .dumps()
    }

    fn make_pssh(init_data: &[u8]) -> Vec<u8> {
        build_pssh_box(&WIDEVINE_SYSTEM_ID, &[], init_data)
    }

    fn make_widevine_init_data(kid: &[u8]) -> Vec<u8> {
        let mut w = pb::Writer::new();
        w.bytes(2, kid);
        w.varint(9, 0x63656e63); // protection_scheme cenc
        w.into_vec()
    }

    /// Simulate the license server side of the protocol, mirroring pywidevine.
    fn build_mock_license(
        public_key: &RsaPublicKey,
        challenge: &[u8],
        content_key: &[u8; 16],
        kid: &[u8; 16],
    ) -> Vec<u8> {
        // Parse SignedMessage challenge.
        let mut request_bytes: &[u8] = &[];
        let mut reader = pb::Reader::new(challenge);
        while let Some((field, value)) = reader.next().unwrap() {
            if field == 2 {
                request_bytes = pb::as_bytes(value).unwrap();
            }
        }
        // request_id is in LicenseRequest.content_id.widevine_pssh_data.request_id
        let mut request_id: Vec<u8> = Vec::new();
        let mut rr = pb::Reader::new(request_bytes);
        while let Some((field, value)) = rr.next().unwrap() {
            if field == 2 {
                let content = pb::as_bytes(value).unwrap();
                let mut cr = pb::Reader::new(content);
                while let Some((cf, cv)) = cr.next().unwrap() {
                    if cf == 1 {
                        let pssh_data = pb::as_bytes(cv).unwrap();
                        let mut pr = pb::Reader::new(pssh_data);
                        while let Some((pf, pv)) = pr.next().unwrap() {
                            if pf == 3 {
                                request_id = pb::as_bytes(pv).unwrap().to_vec();
                            }
                        }
                    }
                }
            }
        }
        assert!(!request_id.is_empty());

        // Session key + derived keys (16-byte AES-128 session key).
        let session_key: [u8; 16] = [7u8; 16];
        let (enc_context, mac_context) = derive_context(request_bytes);
        let (enc_key, mac_key_server) = derive_keys(&enc_context, &mac_context, &session_key).unwrap();

        // KeyContainer: encrypted content key
        let iv: [u8; 16] = [5u8; 16];
        let encrypted_content_key = aes_cbc_encrypt(&enc_key, &iv, content_key).unwrap();
        let mut container = pb::Writer::new();
        container.bytes(1, kid);
        container.bytes(2, &iv);
        container.bytes(3, &encrypted_content_key);
        container.varint(4, 2); // CONTENT
        let container_bytes = container.into_vec();

        // License
        let mut id = pb::Writer::new();
        id.bytes(1, &request_id);
        let id_bytes = id.into_vec();
        let mut license = pb::Writer::new();
        license.bytes(1, &id_bytes);
        license.bytes(3, &container_bytes);
        let license_bytes = license.into_vec();

        // HMAC-SHA256 signature
        let mut mac = <Hmac<Sha256> as Mac>::new_from_slice(&mac_key_server).unwrap();
        mac.update(&license_bytes);
        let signature = mac.finalize().into_bytes();

        // RSA-OAEP wrap the session key for the device
        let mut rng = OsRng;
        let encrypted_session_key = public_key
            .encrypt(&mut rng, Oaep::new::<Sha1>(), &session_key)
            .unwrap();

        let mut signed = pb::Writer::new();
        signed.varint(1, 2); // LICENSE
        signed.bytes(2, &license_bytes);
        signed.bytes(3, &signature);
        signed.bytes(4, &encrypted_session_key);
        signed.into_vec()
    }

    #[test]
    fn wvd_roundtrip_and_pssh_parsing() {
        let key = RsaPrivateKey::new(&mut OsRng, 2048).unwrap();
        let wvd_bytes = make_wvd(&key, 2);
        let wvd = Wvd::parse(&wvd_bytes).unwrap();
        assert_eq!(wvd.device_type, 2);
        assert_eq!(wvd.security_level, 3);
        assert_eq!(Wvd::parse(&wvd.dumps()).unwrap().client_id, wvd.client_id);

        let kid = [0x11u8; 16];
        let init = make_widevine_init_data(&kid);
        let boxed = make_pssh(&init);
        let pssh = Pssh::parse(&boxed).unwrap();
        assert!(pssh.is_widevine());
        assert_eq!(pssh.init_data, init);
        assert_eq!(pssh.key_ids, vec![kid.to_vec()]);

        // Raw WidevineCencHeader without a box
        let raw = Pssh::parse(&init).unwrap();
        assert_eq!(raw.init_data, init);
        assert_eq!(raw.key_ids, vec![kid.to_vec()]);
    }

    #[test]
    fn challenge_is_signed_and_contains_pssh_and_client_id() {
        let key = RsaPrivateKey::new(&mut OsRng, 2048).unwrap();
        let pubkey = RsaPublicKey::from(&key);
        let wvd = Wvd::parse(&make_wvd(&key, 1)).unwrap();
        let client_id = wvd.client_id.clone();
        let mut session = DrmSession::new(wvd).unwrap();

        let kid = [0x22u8; 16];
        let init = make_widevine_init_data(&kid);
        let pssh = make_pssh(&init);
        let challenge = session.challenge(&pssh, "STREAMING").unwrap();

        // Parse SignedMessage
        let mut msg_type = 0u64;
        let mut msg: &[u8] = &[];
        let mut sig: &[u8] = &[];
        let mut r = pb::Reader::new(&challenge);
        while let Some((f, v)) = r.next().unwrap() {
            match f {
                1 => msg_type = pb::as_varint(v).unwrap(),
                2 => msg = pb::as_bytes(v).unwrap(),
                3 => sig = pb::as_bytes(v).unwrap(),
                _ => {}
            }
        }
        assert_eq!(msg_type, 1);
        assert!(pss_verify_sha1(&pubkey, msg, sig), "PSS signature must verify");
        assert!(!pss_verify_sha1(&pubkey, b"other", sig));

        // Inspect LicenseRequest fields.
        let mut cid: &[u8] = &[];
        let mut content: &[u8] = &[];
        let mut has_pssh_data = false;
        let mut license_type = 0u64;
        let mut rr = pb::Reader::new(msg);
        while let Some((f, v)) = rr.next().unwrap() {
            match f {
                1 => cid = pb::as_bytes(v).unwrap(),
                2 => content = pb::as_bytes(v).unwrap(),
                6 => assert_eq!(pb::as_varint(v).unwrap(), 21),
                _ => {}
            }
        }
        assert_eq!(cid, client_id.as_slice());
        let mut cr = pb::Reader::new(content);
        while let Some((f, v)) = cr.next().unwrap() {
            if f == 1 {
                let mut pr = pb::Reader::new(pb::as_bytes(v).unwrap());
                while let Some((pf, pv)) = pr.next().unwrap() {
                    match pf {
                        1 => {
                            assert_eq!(pb::as_bytes(pv).unwrap(), init.as_slice());
                            has_pssh_data = true;
                        }
                        2 => license_type = pb::as_varint(pv).unwrap(),
                        _ => {}
                    }
                }
            }
        }
        assert!(has_pssh_data);
        assert_eq!(license_type, 1);
    }

    #[test]
    fn license_response_yields_content_key_and_rejects_tampering() {
        let key = RsaPrivateKey::new(&mut OsRng, 2048).unwrap();
        let pubkey = RsaPublicKey::from(&key);
        let wvd = Wvd::parse(&make_wvd(&key, 1)).unwrap();
        let mut session = DrmSession::new(wvd).unwrap();

        let kid = [0x33u8; 16];
        let content_key = [0x44u8; 16];
        let init = make_widevine_init_data(&kid);
        let pssh = make_pssh(&init);
        let challenge = session.challenge(&pssh, "STREAMING").unwrap();

        let license = build_mock_license(&pubkey, &challenge, &content_key, &kid);
        let keys = session.parse_license(&license).unwrap();
        assert_eq!(keys.len(), 1);
        assert_eq!(keys[0].kid, hex_encode(&kid));
        assert_eq!(keys[0].key, hex_encode(&content_key));
        assert_eq!(keys[0].key_type, "CONTENT");
        assert!(session.keys_json().contains(&hex_encode(&content_key)));

        // A second challenge -> tamper with the signature byte -> must fail.
        let pssh2 = make_pssh(&init);
        let challenge2 = session.challenge(&pssh2, "STREAMING").unwrap();
        let mut license2 = build_mock_license(&pubkey, &challenge2, &content_key, &kid);
        let last = license2.len() - 1;
        license2[last] ^= 0xff;
        assert!(session.parse_license(&license2).is_err());
    }

    #[test]
    fn cenc_mp4_encrypted_with_ffmpeg_decrypts_with_extracted_key() {
        let have = Command::new("ffmpeg")
            .arg("-version")
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .map(|s| s.success())
            .unwrap_or(false);
        if !have {
            eprintln!("ffmpeg missing; skipping");
            return;
        }
        let dir = std::env::temp_dir();
        let enc_path = dir.join("rb_cenc_encrypted.mp4");
        let dec_path = dir.join("rb_cenc_decrypted.mp4");
        let _ = std::fs::remove_file(&enc_path);
        let _ = std::fs::remove_file(&dec_path);
        let key_hex = "00112233445566778899aabbccddeeff";
        let kid_hex = "aabbccddeeff00112233445566778899";
        let status = Command::new("ffmpeg")
            .args([
                "-v",
                "error",
                "-y",
                "-f",
                "lavfi",
                "-i",
                "testsrc2=size=160x90:rate=15:duration=2",
                "-c:v",
                "libx264",
                "-pix_fmt",
                "yuv420p",
                "-encryption_scheme",
                "cenc-aes-ctr",
                "-encryption_key",
                key_hex,
                "-encryption_kid",
                kid_hex,
                enc_path.to_str().unwrap(),
            ])
            .stdin(Stdio::null())
            .status()
            .expect("spawn ffmpeg encrypt");
        assert!(status.success(), "ffmpeg CENC encryption failed");

        let pssh = extract_pssh_from_mp4_file(enc_path.to_str().unwrap()).unwrap_or_default();
        let _ = pssh; // encrypted-by-ffmpeg files may not carry pssh; parsing still valid

        decrypt_mp4_with_key(
            enc_path.to_str().unwrap(),
            dec_path.to_str().unwrap(),
            key_hex,
        )
        .expect("decrypt with extracted key");
        let meta = std::fs::metadata(&dec_path).unwrap();
        assert!(meta.len() > 1000, "decrypted output too small");

        // Decode one frame from the decrypted file to prove it is valid video.
        let out = Command::new("ffmpeg")
            .args([
                "-v",
                "error",
                "-i",
                dec_path.to_str().unwrap(),
                "-frames:v",
                "1",
                "-f",
                "rawvideo",
                "-pix_fmt",
                "rgb24",
                "-",
            ])
            .stdin(Stdio::null())
            .output()
            .expect("decode decrypted");
        assert!(out.status.success(), "stderr={}", String::from_utf8_lossy(&out.stderr));
        assert!(out.stdout.iter().any(|&b| b != 0), "decoded frame is blank");

        let _ = std::fs::remove_file(&enc_path);
        let _ = std::fs::remove_file(&dec_path);
    }

    #[test]
    fn multi_key_decrypt_and_audio_video_mux() {
        let have = Command::new("ffmpeg")
            .arg("-version")
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .map(|s| s.success())
            .unwrap_or(false);
        if !have {
            eprintln!("ffmpeg missing; skipping");
            return;
        }
        let dir = std::env::temp_dir();
        let enc_v = dir.join("rb_mk_enc_v.mp4");
        let enc_a = dir.join("rb_mk_enc_a.mp4");
        let dec_v = dir.join("rb_mk_dec_v.mp4");
        let dec_a = dir.join("rb_mk_dec_a.mp4");
        let muxed = dir.join("rb_mk_muxed.mp4");
        for p in [&enc_v, &enc_a, &dec_v, &dec_a, &muxed] {
            let _ = std::fs::remove_file(p);
        }
        let key1 = "00112233445566778899aabbccddeeff";
        let kid1 = "aabbccddeeff00112233445566778899";
        let key2 = "ffeeddccbbaa99887766554433221100";
        let kid2 = "11223344556677889900aabbccddeeff";

        let st = Command::new("ffmpeg")
            .args([
                "-v", "error", "-y", "-f", "lavfi", "-i",
                "testsrc2=size=160x90:rate=15:duration=2", "-c:v", "libx264", "-pix_fmt",
                "yuv420p", "-encryption_scheme", "cenc-aes-ctr", "-encryption_key", key1,
                "-encryption_kid", kid1, enc_v.to_str().unwrap(),
            ])
            .stdin(Stdio::null())
            .status()
            .expect("spawn video encrypt");
        assert!(st.success(), "video encrypt failed");

        let st = Command::new("ffmpeg")
            .args([
                "-v", "error", "-y", "-f", "lavfi", "-i", "sine=frequency=440:duration=2",
                "-c:a", "aac", "-b:a", "96k", "-encryption_scheme", "cenc-aes-ctr",
                "-encryption_key", key2, "-encryption_kid", kid2, enc_a.to_str().unwrap(),
            ])
            .stdin(Stdio::null())
            .status()
            .expect("spawn audio encrypt");
        assert!(st.success(), "audio encrypt failed");

        // Pass both keys (reversed order) as KID->key pairs.
        let keys = vec![
            (kid2.to_string(), key2.to_string()),
            (kid1.to_string(), key1.to_string()),
        ];
        decrypt_mp4_with_keys(enc_v.to_str().unwrap(), dec_v.to_str().unwrap(), &keys)
            .expect("decrypt video with key dictionary");
        decrypt_mp4_with_keys(enc_a.to_str().unwrap(), dec_a.to_str().unwrap(), &keys)
            .expect("decrypt audio with key dictionary");
        mux_video_audio(
            dec_v.to_str().unwrap(),
            dec_a.to_str().unwrap(),
            muxed.to_str().unwrap(),
        )
        .expect("mux video+audio");

        let probe = Command::new("ffprobe")
            .args([
                "-v", "error", "-show_entries", "stream=codec_type", "-of", "csv=p=0",
                muxed.to_str().unwrap(),
            ])
            .stdin(Stdio::null())
            .output()
            .expect("ffprobe");
        assert!(probe.status.success());
        let streams = String::from_utf8_lossy(&probe.stdout);
        assert!(streams.contains("video"), "streams={streams}");
        assert!(streams.contains("audio"), "streams={streams}");

        for p in [&enc_v, &enc_a, &dec_v, &dec_a, &muxed] {
            let _ = std::fs::remove_file(p);
        }
    }

    #[test]
    fn aes128_cbc_pkcs7_roundtrip_for_hls_segments() {
        let key = [1u8; 16];
        let iv = [2u8; 16];
        let key_hex = hex_encode(&key);
        let iv_hex = hex_encode(&iv);
        let plaintext = b"hello widevine hls sample aes pkcs7 padding test";
        let enc = aes_cbc_encrypt(&key, &iv, plaintext).unwrap();
        let dec = aes128_decrypt_pkcs7(&key_hex, &iv_hex, &enc).unwrap();
        assert_eq!(dec, plaintext);
        // Multiple of block size (padding adds a full block).
        let block = [7u8; 32];
        let enc2 = aes_cbc_encrypt(&key, &iv, &block).unwrap();
        assert_eq!(aes128_decrypt_pkcs7(&key_hex, &iv_hex, &enc2).unwrap(), block);
        assert!(aes128_decrypt_pkcs7(&key_hex, &iv_hex, &enc[..enc.len() - 1]).is_err());
    }

    // ---- CENC encrypted subtitle sample tests ----------------------------

    fn mp4_box(typ: &str, body: &[u8]) -> Vec<u8> {
        let size = (8 + body.len()) as u32;
        let mut out = Vec::with_capacity(size as usize);
        out.extend_from_slice(&size.to_be_bytes());
        out.extend_from_slice(typ.as_bytes());
        out.extend_from_slice(body);
        out
    }

    fn mp4_full_box(typ: &str, version: u8, flags: u32, body: &[u8]) -> Vec<u8> {
        let mut b = Vec::with_capacity(4 + body.len());
        b.push(version);
        b.push(((flags >> 16) & 0xff) as u8);
        b.push(((flags >> 8) & 0xff) as u8);
        b.push((flags & 0xff) as u8);
        b.extend_from_slice(body);
        mp4_box(typ, &b)
    }

    fn concat_bytes(parts: &[&[u8]]) -> Vec<u8> {
        let mut out = Vec::new();
        for p in parts {
            out.extend_from_slice(p);
        }
        out
    }

    fn tenc_box(
        scheme: &str,
        pattern: u8,
        is_protected: u8,
        iv_size: u8,
        kid: &[u8; 16],
        constant_iv: Option<&[u8]>,
    ) -> Vec<u8> {
        let mut tenc_body = vec![0u8, pattern, is_protected, iv_size];
        tenc_body.extend_from_slice(kid);
        if let Some(iv) = constant_iv {
            tenc_body.push(iv.len() as u8);
            tenc_body.extend_from_slice(iv);
        }
        let tenc = mp4_full_box("tenc", 1, 0, &tenc_body);
        let schi = mp4_box("schi", &tenc);
        let mut schm_body = Vec::new();
        schm_body.extend_from_slice(scheme.as_bytes());
        schm_body.extend_from_slice(&[0, 0, 0, 1]);
        let schm = mp4_full_box("schm", 0, 0, &schm_body);
        let frma = mp4_box("frma", b"wvtt");
        mp4_box("sinf", &concat_bytes(&[&frma, &schm, &schi]))
    }

    fn subtitle_init(kind: &str, tenc: Option<Vec<u8>>, track_id: u32, timescale: u32) -> Vec<u8> {
        let mut tkhd_body = vec![0u8; 8];
        tkhd_body.extend_from_slice(&track_id.to_be_bytes());
        tkhd_body.extend_from_slice(&[0u8; 8]);
        let tkhd = mp4_full_box("tkhd", 0, 7, &tkhd_body);
        let mut mdhd_body = vec![0u8; 8];
        mdhd_body.extend_from_slice(&timescale.to_be_bytes());
        mdhd_body.extend_from_slice(&[0u8; 8]);
        let mdhd = mp4_full_box("mdhd", 0, 0, &mdhd_body);
        let mut entry_body = vec![0u8; 8];
        // XMLSubtitleSampleEntry (stpp) has null-terminated strings before
        // child boxes; include them to exercise sinf location fallback.
        if kind == "stpp" {
            entry_body.extend_from_slice(b"http://www.w3.org/ns/ttml\0\0\0");
        }
        if let Some(t) = tenc {
            entry_body.extend_from_slice(&t);
        }
        // Minimal vttC child for wvtt sample entry.
        if kind == "wvtt" {
            entry_body.extend_from_slice(&mp4_box("vttC", b"WEBVTT"));
        }
        let entry = mp4_box(kind, &entry_body);
        let mut stsd_body = Vec::new();
        stsd_body.extend_from_slice(&1u32.to_be_bytes());
        stsd_body.extend_from_slice(&entry);
        let stsd = mp4_full_box("stsd", 0, 0, &stsd_body);
        let stbl = mp4_box("stbl", &stsd);
        let minf = mp4_box("minf", &stbl);
        let mdia = mp4_box("mdia", &concat_bytes(&[&mdhd, &minf]));
        let trak = mp4_box("trak", &concat_bytes(&[&tkhd, &mdia]));
        let moov = mp4_box("moov", &trak);
        concat_bytes(&[&mp4_box("ftyp", b"mp41\0\0\0\0isom"), &moov])
    }

    fn subtitle_segment(
        track_id: u32,
        base_time: u32,
        duration: u32,
        payload: &[u8],
        senc_body: Option<Vec<u8>>,
        aux_extra: Option<(&str, Vec<u8>)>,
    ) -> Vec<u8> {
        subtitle_segment_flags(track_id, base_time, duration, payload, senc_body, aux_extra, 0)
    }

    fn subtitle_segment_flags(
        track_id: u32,
        base_time: u32,
        duration: u32,
        payload: &[u8],
        senc_body: Option<Vec<u8>>,
        aux_extra: Option<(&str, Vec<u8>)>,
        senc_flags: u32,
    ) -> Vec<u8> {
        // Build moof with a placeholder for trun data_offset, then rebuild with
        // the exact moof length so data_offset points at the mdat body.
        fn build(
            track_id: u32,
            base_time: u32,
            duration: u32,
            payload_len: u32,
            senc_body: &Option<Vec<u8>>,
            aux_extra: &Option<(&str, Vec<u8>)>,
            senc_flags: u32,
            moof_len_hint: usize,
        ) -> Vec<u8> {
            let mut tfhd_body = Vec::new();
            tfhd_body.extend_from_slice(&track_id.to_be_bytes());
            let tfhd = mp4_full_box("tfhd", 0, 0x020000, &tfhd_body);
            let mut tfdt_body = Vec::new();
            tfdt_body.extend_from_slice(&base_time.to_be_bytes());
            let tfdt = mp4_full_box("tfdt", 0, 0, &tfdt_body);
            let data_offset = (moof_len_hint + 8) as i32;
            let mut trun_body = Vec::new();
            trun_body.extend_from_slice(&1u32.to_be_bytes()); // sample_count
            trun_body.extend_from_slice(&data_offset.to_be_bytes());
            trun_body.extend_from_slice(&duration.to_be_bytes());
            trun_body.extend_from_slice(&payload_len.to_be_bytes());
            let trun = mp4_full_box("trun", 0, 0x000301, &trun_body);
            let mut traf_parts: Vec<Vec<u8>> = vec![tfhd, tfdt, trun];
            if let Some(s) = senc_body {
                traf_parts.push(mp4_full_box("senc", 0, senc_flags, s));
            }
            if let Some((typ, data)) = aux_extra {
                traf_parts.push(mp4_box(typ, data));
            }
            let refs: Vec<&[u8]> = traf_parts.iter().map(|v| v.as_slice()).collect();
            let traf = mp4_box("traf", &concat_bytes(&refs));
            let mfhd = mp4_full_box("mfhd", 0, 0, &1u32.to_be_bytes());
            mp4_box("moof", &concat_bytes(&[&mfhd, &traf]))
        }
        let mut moof = build(track_id, base_time, duration, payload.len() as u32, &senc_body, &aux_extra, senc_flags, 0);
        let actual = moof.len();
        // Rebuild until the size stabilizes (fixed point; box length doesn't
        // change with offset value).
        let mut prev = usize::MAX;
        while prev != actual {
            prev = actual;
            moof = build(track_id, base_time, duration, payload.len() as u32, &senc_body, &aux_extra, senc_flags, actual);
            let rebuilt = moof.len();
            if rebuilt == actual {
                break;
            }
        }
        let mdat = mp4_box("mdat", payload);
        concat_bytes(&[&moof, &mdat])
    }

    fn wvtt_payload(text: &str) -> Vec<u8> {
        let sttg = mp4_box("sttg", b"align:center");
        let payl = mp4_box("payl", text.as_bytes());
        let vttc = mp4_box("vttc", &concat_bytes(&[&sttg, &payl]));
        concat_bytes(&[&vttc, &mp4_box("vtte", b"")])
    }

    #[test]
    fn cenc_ctr_and_cbc_known_vectors() {
        // NIST SP 800-38A F.5.1 (AES-128-CTR).
        let key = hex_decode("2b7e151628aed2a6abf7158809cf4f3c").unwrap();
        let ctr_iv = hex_decode("f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff").unwrap();
        let ct = hex_decode("874d6191b620e3261bef6864990db6ce").unwrap();
        let pt = cenc_aes_ctr_decrypt(&key, &ctr_iv, &ct).unwrap();
        assert_eq!(hex_encode(&pt), "6bc1bee22e409f96e93d7e117393172a");
        // 8-byte IV pads with eight zero bytes (CENC 64-bit IV rule).
        let iv8 = hex_decode("f0f1f2f3f4f5f6f7").unwrap();
        let ct8 = cenc_aes_ctr_decrypt(&key, &iv8, b"0123456789abcdef0123456789abcdef").unwrap();
        let padded = cenc_aes_ctr_decrypt(
            &key,
            &hex_decode("f0f1f2f3f4f5f6f70000000000000000").unwrap(),
            b"0123456789abcdef0123456789abcdef",
        )
        .unwrap();
        assert_eq!(ct8, padded);

        // NIST SP 800-38A F.2.1 (AES-128-CBC).
        let iv = hex_decode("000102030405060708090a0b0c0d0e0f").unwrap();
        let cbc_ct = hex_decode("7649abac8119b246cee98e9b12e9197d").unwrap();
        let cbc_pt = cenc_aes_cbc_decrypt(&key, &iv, &cbc_ct, 0, 0).unwrap();
        assert_eq!(hex_encode(&cbc_pt), "6bc1bee22e409f96e93d7e117393172a");

        // cbcs pattern 1:1 (encrypt 1 block, skip 1 block): manually build the
        // expected ciphertext with the underlying AES cipher and verify.
        let aes = AesAny::new(&key).unwrap();
        let mut plain = vec![0u8; 48];
        for (i, b) in plain.iter_mut().enumerate() {
            *b = i as u8;
        }
        let mut cipher = plain.clone();
        let mut prev = [0u8; 16];
        prev.copy_from_slice(&iv);
        for block_idx in [0usize, 2usize] {
            let off = block_idx * 16;
            let mut block = [0u8; 16];
            for i in 0..16 {
                block[i] = plain[off + i] ^ prev[i];
            }
            aes.encrypt_block(&mut block);
            cipher[off..off + 16].copy_from_slice(&block);
            prev = block;
        }
        let dec = cenc_aes_cbc_decrypt(&key, &iv, &cipher, 1, 1).unwrap();
        assert_eq!(dec, plain);
    }

    #[test]
    fn encrypted_wvtt_cenc_full_and_subsample_decryption() {
        let kid = [0x22u8; 16];
        let key = [0x11u8; 16];
        let iv = [0x33u8; 16];
        let payload = wvtt_payload("Hello CENC subtitle");
        let keys = vec![(hex_encode(&kid), hex_encode(&key))];

        // 1) Full-sample AES-CTR (`cenc`) with per-sample 16-byte IV.
        let enc_payload = cenc_aes_ctr_decrypt(&key, &iv, &payload).unwrap();
        let mut senc_body = Vec::new();
        senc_body.extend_from_slice(&1u32.to_be_bytes());
        senc_body.extend_from_slice(&iv);
        let init = subtitle_init(
            "wvtt",
            Some(tenc_box("cenc", 0, 1, 16, &kid, None)),
            1,
            1000,
        );
        let seg = subtitle_segment(1, 1000, 1000, &enc_payload, Some(senc_body), None);
        let full = concat_bytes(&[&init, &seg]);
        let vtt = extract_subtitle_text_from_fmp4(&full, &keys)
            .unwrap()
            .expect("wvtt extraction");
        assert!(vtt.starts_with("WEBVTT"));
        assert!(vtt.contains("00:00:01.000 --> 00:00:02.000"));
        assert!(vtt.contains("Hello CENC subtitle"));

        // 2) Subsample encryption with an 8-byte IV: leave the first 8 bytes
        //    of the sample clear and encrypt the rest.
        let iv8 = &iv[..8];
        let clear = 8usize;
        let mut mixed = payload.clone();
        let enc_tail = cenc_aes_ctr_decrypt(&key, iv8, &payload[clear..]).unwrap();
        mixed[clear..].copy_from_slice(&enc_tail);
        let mut senc_sub = Vec::new();
        senc_sub.extend_from_slice(&1u32.to_be_bytes());
        senc_sub.extend_from_slice(iv8);
        senc_sub.extend_from_slice(&1u16.to_be_bytes());
        senc_sub.extend_from_slice(&(clear as u16).to_be_bytes());
        senc_sub.extend_from_slice(&((payload.len() - clear) as u32).to_be_bytes());
        let init2 = subtitle_init(
            "wvtt",
            Some(tenc_box("cenc", 0, 1, 8, &kid, None)),
            1,
            1000,
        );
        let seg2 = subtitle_segment_flags(1, 0, 1500, &mixed, Some(senc_sub), None, 2);
        let full2 = concat_bytes(&[&init2, &seg2]);
        let vtt2 = extract_subtitle_text_from_fmp4(&full2, &keys)
            .unwrap()
            .expect("wvtt subsample extraction");
        assert!(vtt2.contains("Hello CENC subtitle"));
        assert!(vtt2.contains("00:00:00.000 --> 00:00:01.500"));

        // Missing key reports a clear error.
        assert!(extract_subtitle_text_from_fmp4(&full, &[]).is_err());
    }

    #[test]
    fn encrypted_stpp_cbcs_pattern_constant_iv_and_saiz_saio() {
        let kid = [0x44u8; 16];
        let key = [0x55u8; 16];
        let const_iv = [0x66u8; 16];
        let ttml = "<tt><body><div><p begin=\"00:00:00.500\" end=\"00:00:02.000\">Encrypted TTML cue</p></div></body></tt>";
        let payload = ttml.as_bytes().to_vec();
        assert!(payload.len() > 32);
        // Encrypt cbcs pattern 1:9 (full 16-byte blocks only).
        let aes = AesAny::new(&key).unwrap();
        let mut enc = payload.clone();
        let mut prev = [0u8; 16];
        prev.copy_from_slice(&const_iv);
        let blocks = payload.len() / 16;
        let mut block_idx = 0usize;
        while block_idx < blocks {
            if (block_idx % 10) == 0 {
                let off = block_idx * 16;
                let mut block = [0u8; 16];
                for i in 0..16 {
                    block[i] = payload[off + i] ^ prev[i];
                }
                aes.encrypt_block(&mut block);
                enc[off..off + 16].copy_from_slice(&block);
                prev = block;
            }
            block_idx += 1;
        }
        // Build an init with cbcs + constant IV (iv_size=0, pattern=0x19).
        let init = subtitle_init(
            "stpp",
            Some(tenc_box("cbcs", 0x19, 1, 0, &kid, Some(&const_iv))),
            1,
            1000,
        );
        // Change frma to stpp for fidelity (parser already reads entry type).
        let _seg = subtitle_segment(1, 500, 1500, &enc, None, None);
        // saiz/saio path: aux record (no IV, subsample_count=1, clear=0,
        // encrypted=payload.len()) placed in a `free` box inside traf. We
        // rebuild the segment with senc-less saiz/saio boxes pointing at it.
        let aux_len = payload.len() as u32;
        let mut aux_record = Vec::new();
        aux_record.extend_from_slice(&1u16.to_be_bytes());
        aux_record.extend_from_slice(&0u16.to_be_bytes());
        aux_record.extend_from_slice(&aux_len.to_be_bytes());

        // Build segment manually with free box and saiz/saio boxes.
        let build_seg = |offset_extra: usize| -> (Vec<u8>, usize) {
            let tfhd = mp4_full_box("tfhd", 0, 0x020000, &1u32.to_be_bytes());
            let tfdt = mp4_full_box("tfdt", 0, 0, &500u32.to_be_bytes());
            // placeholder data offset, fixed later
            let mut trun_body = Vec::new();
            trun_body.extend_from_slice(&1u32.to_be_bytes());
            trun_body.extend_from_slice(&0i32.to_be_bytes());
            trun_body.extend_from_slice(&1500u32.to_be_bytes());
            trun_body.extend_from_slice(&(payload.len() as u32).to_be_bytes());
            let trun = mp4_full_box("trun", 0, 0x000301, &trun_body);
            let mut saiz_body = vec![aux_record.len() as u8];
            saiz_body.extend_from_slice(&1u32.to_be_bytes());
            let saiz = mp4_full_box("saiz", 0, 0, &saiz_body);
            let mut saio_body = Vec::new();
            saio_body.extend_from_slice(&1u32.to_be_bytes());
            saio_body.extend_from_slice(&0u32.to_be_bytes()); // patched below
            let saio = mp4_full_box("saio", 0, 0, &saio_body);
            let free = mp4_box("free", &aux_record);
            let traf = mp4_box(
                "traf",
                &concat_bytes(&[&tfhd, &tfdt, &trun, &saiz, &saio, &free]),
            );
            let mfhd = mp4_full_box("mfhd", 0, 0, &1u32.to_be_bytes());
            let moof = mp4_box("moof", &concat_bytes(&[&mfhd, &traf]));
            (moof, offset_extra)
        };
        // Compute moof length, then locate free body inside and patch offsets.
        let (moof, _) = build_seg(0);
        let moof_len = moof.len();
        let mdat = mp4_box("mdat", &enc);
        let mut full = concat_bytes(&[&init, &moof, &mdat]);
        // Locate saio and trun boxes inside full and patch trun data_offset +
        // saio offset (both relative to moof start).
        let moof_start = init.len();
        let boxes = parse_boxes(&full, moof_start, moof_start + moof_len);
        let moof_box = &boxes[0];
        let traf = parse_boxes(&full, moof_box.body, moof_box.end)
            .into_iter()
            .find(|b| b.typ == "traf")
            .unwrap();
        let tchildren = parse_boxes(&full, traf.body, traf.end);
        let trun = tchildren.iter().find(|b| b.typ == "trun").unwrap();
        let saio_b = tchildren.iter().find(|b| b.typ == "saio").unwrap();
        let free_b = tchildren.iter().find(|b| b.typ == "free").unwrap();
        let data_offset = (moof_len + 8) as i32;
        full[trun.body + 8..trun.body + 12].copy_from_slice(&data_offset.to_be_bytes());
        let aux_rel = (free_b.body - moof_start) as u32;
        full[saio_b.body + 8..saio_b.body + 12].copy_from_slice(&aux_rel.to_be_bytes());

        let result = decrypt_cenc_subtitle_fmp4(&full, &[(hex_encode(&kid), hex_encode(&key))])
            .unwrap()
            .expect("stpp track");
        assert_eq!(result.kind, "stpp");
        assert!(result.encrypted);
        assert_eq!(result.scheme.as_deref(), Some("cbcs"));
        let ttml_out = result.ttml.expect("ttml output");
        assert!(ttml_out.contains("<tt>"));
        assert!(ttml_out.contains("Encrypted TTML cue"));

        // File output helper writes raw TTML.
        let dir = std::env::temp_dir();
        let input_path = dir.join("rb_sub_enc.mp4");
        let output_path = dir.join("rb_sub_out.ttml");
        let _ = std::fs::remove_file(&input_path);
        let _ = std::fs::remove_file(&output_path);
        std::fs::write(&input_path, &full).unwrap();
        let kind = decrypt_cenc_subtitle_to_file(
            input_path.to_str().unwrap(),
            output_path.to_str().unwrap(),
            &[(hex_encode(&kid), hex_encode(&key))],
        )
        .unwrap();
        assert_eq!(kind, "stpp");
        let written = std::fs::read_to_string(&output_path).unwrap();
        assert!(written.contains("Encrypted TTML cue"));
        let _ = std::fs::remove_file(&input_path);
        let _ = std::fs::remove_file(&output_path);
    }

    // ---- FairPlay/PlayReady external-key + codec tests -------------------

    fn test_der_len(len: usize) -> Vec<u8> {
        if len < 0x80 {
            vec![len as u8]
        } else if len < 0x100 {
            vec![0x81, len as u8]
        } else {
            vec![0x82, ((len >> 8) & 0xff) as u8, (len & 0xff) as u8]
        }
    }

    fn test_der_tlv(tag: u8, content: &[u8]) -> Vec<u8> {
        let mut out = vec![tag];
        out.extend(test_der_len(content.len()));
        out.extend_from_slice(content);
        out
    }

    fn test_der_oid(oid: &str) -> Vec<u8> {
        let parts: Vec<u32> = oid.split('.').map(|p| p.parse().unwrap()).collect();
        let mut content = vec![(parts[0] * 40 + parts[1]) as u8];
        for &raw in &parts[2..] {
            let mut v = raw;
            let mut chunk = vec![(v & 0x7f) as u8];
            v >>= 7;
            while v > 0 {
                chunk.insert(0, ((v & 0x7f) | 0x80) as u8);
                v >>= 7;
            }
            content.extend(chunk);
        }
        test_der_tlv(0x06, &content)
    }

    fn test_utf16le(s: &str) -> Vec<u8> {
        let mut out = Vec::new();
        for unit in s.encode_utf16() {
            out.extend_from_slice(&unit.to_le_bytes());
        }
        out
    }

    fn test_playready_object(xml: &str, license_url: Option<&str>) -> Vec<u8> {
        let mut body = Vec::new();
        let header = test_utf16le(xml);
        body.extend_from_slice(&1u16.to_le_bytes());
        body.extend_from_slice(&(header.len() as u16).to_le_bytes());
        body.extend_from_slice(&header);
        let mut records = 1u16;
        if let Some(url) = license_url {
            let u = test_utf16le(url);
            body.extend_from_slice(&2u16.to_le_bytes());
            body.extend_from_slice(&(u.len() as u16).to_le_bytes());
            body.extend_from_slice(&u);
            records += 1;
        }
        let total = 6 + body.len();
        let mut out = Vec::new();
        out.extend_from_slice(&(total as u32).to_le_bytes());
        out.extend_from_slice(&records.to_le_bytes());
        out.extend_from_slice(&body);
        out
    }

    #[test]
    fn fairplay_skd_certificate_and_external_key_map() {
        let skd = parse_skd_uri("skd://asset-123").unwrap();
        assert_eq!(skd.asset_id, "asset-123");
        assert_eq!(skd.key_id, None);
        let hex_asset = "aabbccddeeff00112233445566778899";
        let skd_hex = parse_skd_uri(&format!("skd://{hex_asset}")).unwrap();
        assert_eq!(skd_hex.key_id.as_deref(), Some(hex_asset));
        let skd_q = parse_skd_uri(
            "skd://itunes.apple.com/show/episode%201?kid=AABBCCDD-EEFF-0011-2233-445566778899",
        )
        .unwrap();
        assert_eq!(skd_q.asset_id, "itunes.apple.com/show/episode 1");
        assert_eq!(skd_q.key_id.as_deref(), Some(hex_asset));
        assert!(parse_skd_uri("https://example.test/key").is_err());
        assert!(parse_skd_uri("skd://").is_err());

        // Synthetic CMS SignedData DER with a FairPlay OID.
        let mut children = Vec::new();
        children.extend(test_der_oid("1.2.840.113549.1.7.2"));
        children.extend(test_der_oid("1.2.840.113635.100.6.1.3"));
        children.extend(test_der_tlv(0x04, &[0xab; 32]));
        let cert_der = test_der_tlv(0x30, &children);
        let cert = parse_fairplay_certificate(&cert_der).unwrap();
        assert!(cert.is_cms_signed_data);
        assert!(cert.has_fairplay_oid);
        assert!(cert.oid_count >= 2);
        assert!(parse_fairplay_certificate(&[]).is_err());
        assert!(parse_fairplay_certificate(&[0x30, 0x04, 0, 0]).is_err());
        let mut truncated = cert_der.clone();
        truncated.pop();
        assert!(parse_fairplay_certificate(&truncated).is_err());
        let req = FairPlayKeyRequest::from_skd(&format!("skd://{hex_asset}"), Some(&cert_der)).unwrap();
        assert_eq!(req.skd.key_id.as_deref(), Some(hex_asset));
        assert!(req.certificate.is_some());

        let key_hex = "00112233445566778899aabbccddeeff";
        let asset_key = "ffeeddccbbaa99887766554433221100";
        let map = ExternalKeyMap::parse_text(&format!(
            "{hex_asset}:{key_hex}\nasset-123:{asset_key}\n"
        ))
        .unwrap();
        assert_eq!(map.resolve_kid(hex_asset).as_deref(), Some(key_hex));
        // GUID byte-order variant also resolves.
        let swapped = guid_swapped_kid_hex(hex_asset);
        assert_eq!(map.resolve_kid(&swapped).as_deref(), Some(key_hex));
        let asset_skd = parse_skd_uri("skd://asset-123").unwrap();
        assert_eq!(map.keys_for_skd(&asset_skd), vec![(String::new(), asset_key.to_string())]);
        assert_eq!(map.resolve_asset("asset-123").as_deref(), Some(asset_key));
        assert!(ExternalKeyMap::parse_text("nothex:zz").is_err());
        let bare = ExternalKeyMap::parse_text(key_hex).unwrap();
        assert_eq!(bare.bare_keys, vec![key_hex.to_string()]);

        // Decrypt a cbcs pattern sample with the external key map.
        let kid_bytes = hex_decode(hex_asset).unwrap();
        let key_bytes = hex_decode(key_hex).unwrap();
        let iv = [0x66u8; 16];
        let plain: Vec<u8> = (0..48u8).collect();
        let aes = AesAny::new(&key_bytes).unwrap();
        let mut cipher = plain.clone();
        let mut prev = iv;
        for block_idx in [0usize, 2usize] {
            let off = block_idx * 16;
            let mut block = [0u8; 16];
            for i in 0..16 {
                block[i] = plain[off + i] ^ prev[i];
            }
            aes.encrypt_block(&mut block);
            cipher[off..off + 16].copy_from_slice(&block);
            prev = block;
        }
        let dec = decrypt_cenc_sample_with_external_keys(
            &map,
            &hex_encode(&kid_bytes),
            &iv,
            &cipher,
            "cbcs",
            &[],
            1,
            1,
        )
        .unwrap();
        assert_eq!(dec, plain);
        let empty = ExternalKeyMap::default();
        let err = decrypt_cenc_sample_with_external_keys(&empty, "", &iv, &cipher, "cbcs", &[], 1, 1)
            .unwrap_err();
        assert!(err.contains("no external content keys"), "err={err}");
    }

    #[test]
    fn playready_object_pssh_and_external_key_decrypt() {
        let kid_bytes = [0x11u8, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff, 0x10];
        let kid_hex = hex_encode(&kid_bytes);
        let kid_b64 = base64_encode(&kid_bytes);
        let xml = format!(
            "<WRMHEADER xmlns=\"http://schemas.microsoft.com/DRM/2007/03/PlayReadyHeader\" version=\"4.3.0.0\"><DATA><PROTECTINFO><KID>{kid_b64}</KID></PROTECTINFO><LA_URL>https://lic.test/pr</LA_URL></DATA></WRMHEADER>"
        );
        let pro_bytes = test_playready_object(&xml, Some("https://lic.test/pr2"));
        let pro = parse_playready_object(&pro_bytes).unwrap();
        assert_eq!(pro.key_ids, vec![kid_hex.clone()]);
        assert_eq!(pro.records.len(), 2);
        assert_eq!(pro.license_url.as_deref(), Some("https://lic.test/pr"));
        let err = parse_playready_object(&[1, 0, 0, 0, 1, 0]).unwrap_err();
        assert!(err.contains("exceeds"), "err={err}");

        // PlayReady v0 PSSH carrying the PRO in init data.
        let pssh_box = build_pssh_box(&PLAYREADY_SYSTEM_ID, &[], &pro_bytes);
        let pssh = Pssh::parse(&pssh_box).unwrap();
        assert!(pssh.is_playready());
        assert_eq!(pssh.system_name(), "PlayReady");
        assert_eq!(pssh.key_ids_hex(), vec![kid_hex.clone()]);

        // v1 PSSH key ids also parse directly.
        let v1 = build_pssh_box(&PLAYREADY_SYSTEM_ID, &[kid_bytes.to_vec()], &[]);
        let pssh_v1 = Pssh::parse(&v1).unwrap();
        assert_eq!(pssh_v1.key_ids_hex(), vec![kid_hex.clone()]);

        // External key map resolves PlayReady KID and decrypts a CENC sample.
        let key_bytes = [0x42u8; 16];
        let key_hex = hex_encode(&key_bytes);
        let map = ExternalKeyMap::parse_text(&format!("{kid_hex}:{key_hex}")).unwrap();
        assert_eq!(map.require_key_for_kid(&kid_hex).unwrap(), key_hex);
        let iv = [0x05u8; 8];
        let plain = b"playready cenc sample data".to_vec();
        let cipher = cenc_aes_ctr_decrypt(&key_bytes, &iv, &plain).unwrap();
        let dec = decrypt_cenc_sample_with_external_keys(
            &map, &kid_hex, &iv, &cipher, "cenc", &[], 0, 0,
        )
        .unwrap();
        assert_eq!(dec, plain);
        let missing = ExternalKeyMap::parse_text("00112233445566778899aabbccddeeff:00112233445566778899aabbccddeeff").unwrap();
        let err = decrypt_cenc_sample_with_external_keys(&missing, &kid_hex, &iv, &cipher, "cenc", &[], 0, 0)
            .unwrap_err();
        assert!(err.contains("no external key matches KID"), "err={err}");
        let err = decrypt_mp4_with_external_key_map("in.mp4", "out.mp4", "").unwrap_err();
        assert!(err.contains("no external content keys"), "err={err}");
    }

    #[test]
    fn codec_support_matrix_classification_and_ffmpeg_flags() {
        let matrix = drm_codec_support_matrix();
        assert_eq!(matrix.len(), 8);
        let families: Vec<DrmCodec> = matrix.iter().map(|m| m.codec).collect();
        for c in [
            DrmCodec::Avc,
            DrmCodec::Hevc,
            DrmCodec::Vp9,
            DrmCodec::Av1,
            DrmCodec::Aac,
            DrmCodec::Opus,
            DrmCodec::Ac3,
            DrmCodec::Eac3,
        ] {
            assert!(families.contains(&c), "missing {c:?}");
        }
        assert_eq!(classify_drm_codec("avc1.64001f"), Some(DrmCodec::Avc));
        assert_eq!(classify_drm_codec("hvc1.1.6.L93.B0"), Some(DrmCodec::Hevc));
        assert_eq!(classify_drm_codec("vp09.00.10.08"), Some(DrmCodec::Vp9));
        assert_eq!(classify_drm_codec("av01.0.04M.08"), Some(DrmCodec::Av1));
        assert_eq!(classify_drm_codec("mp4a.40.2"), Some(DrmCodec::Aac));
        assert_eq!(classify_drm_codec("opus"), Some(DrmCodec::Opus));
        assert_eq!(classify_drm_codec("ac-3"), Some(DrmCodec::Ac3));
        assert_eq!(classify_drm_codec("ec-3"), Some(DrmCodec::Eac3));
        assert_eq!(classify_drm_codec("stpp"), None);

        let decoders: HashSet<String> = ["h264", "hevc", "vp9", "av1", "aac", "opus", "ac3", "eac3"]
            .iter()
            .map(|s| s.to_string())
            .collect();
        let ok = validate_drm_codecs("avc1.64001f, hvc1.1.6.L93.B0, mp4a.40.2, opus, ec-3", Some(&decoders));
        assert!(ok.missing_decoders.is_empty());
        assert!(ok.unknown.is_empty());
        assert!(ok.known.contains(&DrmCodec::Avc));
        assert!(ok.known.contains(&DrmCodec::Hevc));
        let no_opus: HashSet<String> = ["h264"].iter().map(|s| s.to_string()).collect();
        let bad = validate_drm_codecs("avc1.64001f,opus", Some(&no_opus));
        assert_eq!(bad.missing_decoders, vec![DrmCodec::Opus]);

        let args = drm_ffmpeg_args(&[DrmCodec::Hevc, DrmCodec::Opus, DrmCodec::Vp9]);
        assert!(args.windows(2).any(|w| w[0] == "-tag:v" && w[1] == "hvc1"));
        assert!(args.windows(2).any(|w| w[0] == "-strict" && w[1] == "-2"));
        // Duplicate -strict -2 is deduped.
        assert_eq!(
            args.windows(2)
                .filter(|w| w[0] == "-strict" && w[1] == "-2")
                .count(),
            1
        );
        // Optional live FFmpeg decoder probe (if ffmpeg is installed).
        if detect_ffmpeg_decoders().is_some() {
            assert_eq!(ffmpeg_decoder_available(DrmCodec::Avc), Some(true));
            assert_eq!(ffmpeg_decoder_available(DrmCodec::Aac), Some(true));
        }
    }
}
