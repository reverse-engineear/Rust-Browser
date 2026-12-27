//! Local end-to-end test server for the Widevine L3 pipeline.
//!
//! Generates a fresh WVD (L3 test device), a CENC-encrypted video (key 1) and
//! a CENC-encrypted AAC audio track (key 2), serves a DASH manifest with
//! video + audio AdaptationSets and implements the *license server side* of
//! the Widevine protocol for both keys (RSA-OAEP session key, AES-CMAC key
//! derivation, AES-CBC key wrapping, HMAC-SHA256 license signature).
//!
//! Usage: mock_license_server <port> <workdir>

use std::fs;
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::process::Command;

use hmac::{Hmac, Mac};
use rand::rngs::OsRng;
use rsa::pkcs1::EncodeRsaPrivateKey;
use rsa::{Oaep, RsaPrivateKey, RsaPublicKey};
use sha1::Sha1;
use sha2::Sha256;

use webengine::drm::pb;
use webengine::drm::{self, Pssh, Wvd};

fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.len() < 3 {
        eprintln!("usage: mock_license_server <port> <workdir>");
        std::process::exit(2);
    }
    let port: u16 = args[1].parse().expect("invalid port");
    let workdir = std::path::PathBuf::from(&args[2]);
    fs::create_dir_all(&workdir).expect("create workdir");

    // Fresh L3 CHROME device.
    let key = RsaPrivateKey::new(&mut OsRng, 2048).expect("generate RSA key");
    let der = key.to_pkcs1_der().expect("encode key").as_bytes().to_vec();
    let mut cid = pb::Writer::new();
    cid.varint(1, 1);
    cid.bytes(2, b"mock-client");
    let wvd = Wvd {
        device_type: 1, // CHROME
        security_level: 3,
        private_key_der: der,
        client_id: cid.into_vec(),
    };
    fs::write(workdir.join("device.wvd"), wvd.dumps()).expect("write wvd");

    // Two content keys: video + audio (key rotation / separate tracks).
    let video_key: [u8; 16] = [0x44; 16];
    let video_kid: [u8; 16] = [0x33; 16];
    let audio_key: [u8; 16] = [0x55; 16];
    let audio_kid: [u8; 16] = [0x22; 16];

    let video_hex = drm::hex_encode(&video_key);
    let video_kid_hex = drm::hex_encode(&video_kid);
    let audio_hex = drm::hex_encode(&audio_key);
    let audio_kid_hex = drm::hex_encode(&audio_kid);

    let run_ffmpeg = |args: &[&str]| {
        let status = Command::new("ffmpeg")
            .args(args)
            .status()
            .expect("run ffmpeg");
        assert!(status.success(), "ffmpeg failed: {args:?}");
    };

    // CENC encrypt a test video.
    let video_path = workdir.join("video.mp4");
    let vp = video_path.to_str().unwrap().to_string();
    run_ffmpeg(&[
        "-v", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=160x90:rate=15:duration=3",
        "-c:v", "libx264", "-pix_fmt", "yuv420p", "-encryption_scheme", "cenc-aes-ctr",
        "-encryption_key", &video_hex, "-encryption_kid", &video_kid_hex, &vp,
    ]);
    let video_bytes = fs::read(&video_path).expect("read video");

    // CENC encrypt an AAC audio track with a second key.
    let audio_path = workdir.join("audio.mp4");
    let ap = audio_path.to_str().unwrap().to_string();
    run_ffmpeg(&[
        "-v", "error", "-y", "-f", "lavfi", "-i", "sine=frequency=440:duration=3",
        "-c:a", "aac", "-b:a", "96k", "-encryption_scheme", "cenc-aes-ctr",
        "-encryption_key", &audio_hex, "-encryption_kid", &audio_kid_hex, &ap,
    ]);
    let audio_bytes = fs::read(&audio_path).expect("read audio");

    // Widevine PSSH box.
    let mut init = pb::Writer::new();
    init.bytes(2, &video_kid);
    init.varint(9, 0x6365_6e63); // cenc
    let pssh = Pssh::parse(&init.into_vec()).expect("pssh");
    let pssh_b64 = drm::base64_encode(&pssh.raw_box);

    let manifest = format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<MPD xmlns="urn:mpeg:dash:schema:mpd:2011" xmlns:cenc="urn:mpeg:cenc:2013" type="static" mediaPresentationDuration="PT3S" minBufferTime="PT1S" profiles="urn:mpeg:dash:profile:isoff-on-demand:2011">
  <Period duration="PT3S">
    <AdaptationSet mimeType="video/mp4" contentType="video" segmentAlignment="true">
      <ContentProtection schemeIdUri="urn:mpeg:dash:mp4protection:2011" value="cenc" cenc:default_KID="{video_kid_hex}"/>
      <ContentProtection schemeIdUri="urn:uuid:edef8ba9-79d6-4ace-a3c8-27dcd51d21ed">
        <cenc:pssh>{pssh_b64}</cenc:pssh>
      </ContentProtection>
      <Representation id="1" bandwidth="500000" codecs="avc1.64000d" width="160" height="90" mimeType="video/mp4">
        <BaseURL>video.mp4</BaseURL>
      </Representation>
    </AdaptationSet>
    <AdaptationSet mimeType="audio/mp4" contentType="audio" lang="en">
      <ContentProtection schemeIdUri="urn:mpeg:dash:mp4protection:2011" value="cenc" cenc:default_KID="{audio_kid_hex}"/>
      <ContentProtection schemeIdUri="urn:uuid:edef8ba9-79d6-4ace-a3c8-27dcd51d21ed">
        <cenc:pssh>{pssh_b64}</cenc:pssh>
      </ContentProtection>
      <Representation id="2" bandwidth="128000" codecs="mp4a.40.2" mimeType="audio/mp4">
        <BaseURL>audio.mp4</BaseURL>
      </Representation>
    </AdaptationSet>
  </Period>
</MPD>
"#
    );

    let public_key = RsaPublicKey::from(&key);
    // Also include the static cbcs fixture keys (testdata/sample_aes) so the
    // HLS Widevine e2e test can use the same license endpoint.
    let sample_kid1: [u8; 16] = [
        0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff, 0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88,
        0x99,
    ];
    let sample_key1: [u8; 16] = [
        0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee,
        0xff,
    ];
    let sample_kid2: [u8; 16] = [
        0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0x00, 0xaa, 0xbb, 0xcc, 0xdd, 0xee,
        0xff,
    ];
    let sample_key2: [u8; 16] = [
        0xff, 0xee, 0xdd, 0xcc, 0xbb, 0xaa, 0x99, 0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11,
        0x00,
    ];
    let content_keys: Vec<([u8; 16], [u8; 16])> = vec![
        (video_kid, video_key),
        (audio_kid, audio_key),
        (sample_kid1, sample_key1),
        (sample_kid2, sample_key2),
    ];
    let listener = TcpListener::bind(("127.0.0.1", port)).expect("bind");
    println!("READY {port} {}", workdir.display());
    let _ = std::io::stdout().flush();

    for stream in listener.incoming() {
        if let Ok(stream) = stream {
            handle_request(stream, &manifest, &video_bytes, &audio_bytes, &public_key, &content_keys);
        }
    }
}

fn handle_request(
    mut stream: TcpStream,
    manifest: &str,
    video: &[u8],
    audio: &[u8],
    public_key: &RsaPublicKey,
    content_keys: &[([u8; 16], [u8; 16])],
) {
    let mut buf: Vec<u8> = Vec::new();
    let mut tmp = [0u8; 4096];
    let header_end;
    loop {
        match stream.read(&mut tmp) {
            Ok(0) => return,
            Ok(n) => buf.extend_from_slice(&tmp[..n]),
            Err(_) => return,
        }
        if let Some(pos) = find_subslice(&buf, b"\r\n\r\n") {
            header_end = pos + 4;
            break;
        }
        if buf.len() > 1_000_000 {
            return;
        }
    }
    let head = String::from_utf8_lossy(&buf[..header_end]).to_string();
    let mut lines = head.lines();
    let request_line = lines.next().unwrap_or("").to_string();
    let mut parts = request_line.split_whitespace();
    let method = parts.next().unwrap_or("").to_string();
    let path = parts.next().unwrap_or("").to_string();
    let mut content_length = 0usize;
    for line in lines {
        let lower = line.to_ascii_lowercase();
        if let Some(rest) = lower.strip_prefix("content-length:") {
            content_length = rest.trim().parse().unwrap_or(0);
        }
    }
    let mut body = buf[header_end..].to_vec();
    while body.len() < content_length {
        match stream.read(&mut tmp) {
            Ok(0) => break,
            Ok(n) => body.extend_from_slice(&tmp[..n]),
            Err(_) => break,
        }
    }

    let (status, content_type, payload): (&str, &str, Vec<u8>) = match (method.as_str(), path.as_str()) {
        ("GET", "/manifest.mpd") => ("200 OK", "application/dash+xml", manifest.as_bytes().to_vec()),
        ("GET", "/video.mp4") => ("200 OK", "video/mp4", video.to_vec()),
        ("GET", "/audio.mp4") => ("200 OK", "audio/mp4", audio.to_vec()),
        ("POST", "/license") => match build_license(&body, public_key, content_keys) {
            Ok(resp) => ("200 OK", "application/octet-stream", resp),
            Err(e) => {
                eprintln!("license error: {e}");
                ("500 Internal Server Error", "text/plain", e.into_bytes())
            }
        },
        _ => ("404 Not Found", "text/plain", b"not found".to_vec()),
    };

    let head = format!(
        "HTTP/1.1 {status}\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        payload.len()
    );
    let _ = stream.write_all(head.as_bytes());
    let _ = stream.write_all(&payload);
    let _ = stream.flush();
}

fn find_subslice(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    haystack.windows(needle.len()).position(|w| w == needle)
}

fn build_license(
    challenge: &[u8],
    public_key: &RsaPublicKey,
    content_keys: &[([u8; 16], [u8; 16])],
) -> Result<Vec<u8>, String> {
    // SignedMessage challenge -> msg = LicenseRequest bytes.
    let mut request_bytes: &[u8] = &[];
    let mut reader = pb::Reader::new(challenge);
    while let Some((field, value)) = reader.next()? {
        if field == 2 {
            request_bytes = pb::as_bytes(value)?;
        }
    }
    if request_bytes.is_empty() {
        return Err("challenge has no msg".into());
    }

    // Extract request_id from LicenseRequest.content_id.widevine_pssh_data
    let mut request_id: Vec<u8> = Vec::new();
    let mut rr = pb::Reader::new(request_bytes);
    while let Some((field, value)) = rr.next()? {
        if field == 2 {
            let content = pb::as_bytes(value)?;
            let mut cr = pb::Reader::new(content);
            while let Some((cf, cv)) = cr.next()? {
                if cf == 1 {
                    let pssh_data = pb::as_bytes(cv)?;
                    let mut pr = pb::Reader::new(pssh_data);
                    while let Some((pf, pv)) = pr.next()? {
                        if pf == 3 {
                            request_id = pb::as_bytes(pv)?.to_vec();
                        }
                    }
                }
            }
        }
    }
    if request_id.is_empty() {
        return Err("challenge has no request_id".into());
    }

    // Session key + derived keys.
    let session_key: [u8; 16] = [9u8; 16];
    let (enc_context, mac_context) = drm::derive_context(request_bytes);
    let (enc_key, mac_key_server) = drm::derive_keys(&enc_context, &mac_context, &session_key)?;

    // License with one KeyContainer per content key (video + audio).
    let mut id = pb::Writer::new();
    id.bytes(1, &request_id);
    let id_bytes = id.into_vec();
    let mut license = pb::Writer::new();
    license.bytes(1, &id_bytes);
    for (i, (kid, key)) in content_keys.iter().enumerate() {
        let iv: [u8; 16] = [3u8.wrapping_add(i as u8); 16];
        let encrypted_content_key = drm::aes_cbc_encrypt(&enc_key, &iv, key)?;
        let mut container = pb::Writer::new();
        container.bytes(1, kid);
        container.bytes(2, &iv);
        container.bytes(3, &encrypted_content_key);
        container.varint(4, 2); // CONTENT
        license.bytes(3, &container.into_vec());
    }
    let license_bytes = license.into_vec();

    let mut mac = <Hmac<Sha256> as Mac>::new_from_slice(&mac_key_server)
        .map_err(|_| "hmac init".to_string())?;
    mac.update(&license_bytes);
    let signature = mac.finalize().into_bytes();

    let encrypted_session_key = public_key
        .encrypt(&mut OsRng, Oaep::new::<Sha1>(), &session_key)
        .map_err(|e| format!("oaep encrypt: {e}"))?;

    let mut signed = pb::Writer::new();
    signed.varint(1, 2); // LICENSE
    signed.bytes(2, &license_bytes);
    signed.bytes(3, &signature);
    signed.bytes(4, &encrypted_session_key);
    Ok(signed.into_vec())
}
