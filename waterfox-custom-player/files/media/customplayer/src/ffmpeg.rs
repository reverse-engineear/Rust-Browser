use std::io::{ErrorKind, Read};
use std::path::{Path, PathBuf};
use std::process::{ChildStderr, Command, Stdio};
use std::thread::{self, JoinHandle};

use crate::frame::MAX_FRAME_DIMENSION;

const STDERR_LIMIT: usize = 8192;
const PROBE_ENTRIES: &str = "stream=width,height:format=duration";

#[derive(Clone, Debug, Default, PartialEq)]
pub(crate) struct ProbeResult {
    pub width: Option<u32>,
    pub height: Option<u32>,
    pub duration_ms: Option<f64>,
    pub detail: Option<String>,
}

pub(crate) fn resolve_ffprobe_bin(ffmpeg_bin: &Path, configured: Option<&Path>) -> PathBuf {
    if let Some(path) = configured {
        return path.to_path_buf();
    }
    let parent = ffmpeg_bin.parent().unwrap_or_else(|| Path::new(""));
    let file_name = if cfg!(windows) {
        "ffprobe.exe"
    } else {
        "ffprobe"
    };
    if parent.as_os_str().is_empty() {
        PathBuf::from(file_name)
    } else {
        parent.join(file_name)
    }
}

pub(crate) fn probe_media(
    ffmpeg_bin: &Path,
    ffprobe_bin: &Path,
    source: &str,
) -> Result<ProbeResult, String> {
    if let Some(result) = probe_with_ffprobe(ffprobe_bin, source) {
        if result.width.is_some() && result.height.is_some() {
            return Ok(result);
        }
        if result.detail.is_none() && result.duration_ms.is_some() {
            return Ok(result);
        }
    }
    let output = Command::new(ffmpeg_bin)
        .args(["-hide_banner", "-nostdin", "-i", source])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .output()
        .map_err(|e| format!("failed to run {}: {e}", ffmpeg_bin.display()))?;
    let stderr = String::from_utf8_lossy(&output.stderr);
    Ok(parse_ffmpeg_probe_stderr(&stderr))
}

fn probe_with_ffprobe(ffprobe_bin: &Path, source: &str) -> Option<ProbeResult> {
    let output = Command::new(ffprobe_bin)
        .args([
            "-v",
            "error",
            "-select_streams",
            "v:0",
            "-show_entries",
            PROBE_ENTRIES,
            "-of",
            "default=nw=1",
            source,
        ])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .output()
        .ok()?;
    if !output.status.success() {
        return None;
    }
    let text = String::from_utf8_lossy(&output.stdout);
    let mut result = ProbeResult::default();
    for line in text.lines() {
        let Some((key, value)) = line.trim().split_once('=') else {
            continue;
        };
        let value = value.trim();
        match key {
            "width" => {
                result.width = value
                    .parse::<u32>()
                    .ok()
                    .filter(|width| *width > 0);
            }
            "height" => {
                result.height = value
                    .parse::<u32>()
                    .ok()
                    .filter(|height| *height > 0);
            }
            "duration" => {
                result.duration_ms = value
                    .parse::<f64>()
                    .ok()
                    .filter(|duration| duration.is_finite() && *duration >= 0.0)
                    .map(|duration| duration * 1000.0);
            }
            _ => {}
        }
    }
    Some(result)
}

pub(crate) fn parse_ffmpeg_probe_stderr(stderr: &str) -> ProbeResult {
    let mut result = ProbeResult {
        detail: summarize_probe_detail(stderr),
        ..ProbeResult::default()
    };
    for line in stderr.lines() {
        let trimmed = line.trim();
        if result.duration_ms.is_none() {
            if let Some(rest) = trimmed.strip_prefix("Duration:") {
                if let Some(value) = rest.trim().split(',').next() {
                    result.duration_ms = parse_timestamp_ms(value.trim());
                }
            }
        }
        if result.width.is_none() && trimmed.contains("Video:") {
            if let Some((width, height)) = find_dimensions(trimmed) {
                result.width = Some(width);
                result.height = Some(height);
            }
        }
    }
    result
}

fn parse_timestamp_ms(text: &str) -> Option<f64> {
    if text.is_empty() || text.starts_with("N/A") {
        return None;
    }
    let mut parts = text.split(':');
    let hours = parts.next()?.parse::<f64>().ok()?;
    let minutes = parts.next()?.parse::<f64>().ok()?;
    let seconds = parts.next()?.parse::<f64>().ok()?;
    if parts.next().is_some() {
        return None;
    }
    let total = hours * 3600.0 + minutes * 60.0 + seconds;
    if total.is_finite() && total >= 0.0 {
        Some(total * 1000.0)
    } else {
        None
    }
}

fn find_dimensions(line: &str) -> Option<(u32, u32)> {
    let bytes = line.as_bytes();
    let mut index = 0;
    while index < bytes.len() {
        if bytes[index].is_ascii_digit() {
            let width_start = index;
            while index < bytes.len() && bytes[index].is_ascii_digit() {
                index += 1;
            }
            if index < bytes.len() && matches!(bytes[index], b'x' | b'X') {
                let width_end = index;
                index += 1;
                let height_start = index;
                while index < bytes.len() && bytes[index].is_ascii_digit() {
                    index += 1;
                }
                if index > height_start {
                    let width = line[width_start..width_end].parse::<u32>().ok();
                    let height = line[height_start..index].parse::<u32>().ok();
                    if let (Some(width), Some(height)) = (width, height) {
                        if width > 0
                            && height > 0
                            && width <= MAX_FRAME_DIMENSION
                            && height <= MAX_FRAME_DIMENSION
                        {
                            return Some((width, height));
                        }
                    }
                }
            }
        } else {
            index += 1;
        }
    }
    None
}

fn truncate_line(line: &str) -> String {
    let mut summary: String = line.chars().take(300).collect();
    if line.chars().count() > 300 {
        summary.push_str("...");
    }
    summary
}

fn summarize_probe_detail(stderr: &str) -> Option<String> {
    const ERROR_MARKERS: [&str; 13] = [
        "no such file",
        "invalid data",
        "permission denied",
        "error opening",
        "failed",
        "not found",
        "protocol not found",
        "server returned",
        "http error",
        "connection refused",
        "timed out",
        "end of file",
        "error",
    ];
    let mut fallback = None;
    for line in stderr.lines().map(str::trim).filter(|line| !line.is_empty()) {
        let lower = line.to_ascii_lowercase();
        if ERROR_MARKERS
            .iter()
            .any(|marker| lower.contains(marker))
        {
            return Some(truncate_line(line));
        }
        if fallback.is_none()
            && !lower.starts_with("ffmpeg version")
            && !lower.starts_with("built with")
            && !lower.starts_with("configuration:")
            && !lower.starts_with("libav")
        {
            fallback = Some(truncate_line(line));
        }
    }
    fallback
}

pub(crate) fn summarize_stderr(text: &str) -> String {
    let line = text
        .lines()
        .map(str::trim)
        .find(|line| !line.is_empty())
        .unwrap_or("");
    truncate_line(line)
}

pub(crate) fn decode_command(
    ffmpeg_bin: &Path,
    source: &str,
    start_ms: f64,
    fps: f64,
    width: u32,
    height: u32,
    extra_args: &[String],
) -> Command {
    let mut cmd = Command::new(ffmpeg_bin);
    cmd.arg("-hide_banner")
        .arg("-v")
        .arg("error")
        .arg("-nostdin");
    cmd.args(extra_args);
    if start_ms > 0.0 {
        cmd.arg("-ss").arg(format!("{:.3}", start_ms / 1000.0));
    }
    cmd.arg("-i").arg(source);
    cmd.args(["-an", "-sn", "-dn"]);
    cmd.arg("-vf")
        .arg(format!("fps={fps:.6},scale={width}:{height}:flags=bilinear"));
    cmd.args(["-f", "rawvideo", "-pix_fmt", "rgba", "-"]);
    cmd.stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    cmd
}

pub(crate) fn spawn_stderr_reader(mut stderr: ChildStderr) -> JoinHandle<String> {
    thread::spawn(move || {
        let mut captured = Vec::new();
        let mut buf = [0u8; 1024];
        loop {
            match stderr.read(&mut buf) {
                Ok(0) => break,
                Ok(read) => {
                    if captured.len() < STDERR_LIMIT {
                        let take = read.min(STDERR_LIMIT - captured.len());
                        captured.extend_from_slice(&buf[..take]);
                    }
                }
                Err(err) if err.kind() == ErrorKind::Interrupted => continue,
                Err(_) => break,
            }
        }
        String::from_utf8_lossy(&captured).trim().to_string()
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    const SAMPLE_STDERR: &str = "\
ffmpeg version 7.0.2-static
Input #0, mov,mp4,m4a,3gp,3g2,mj2, from '/tmp/clip.mp4':
  Metadata:
    major_brand     : isom
  Duration: 00:00:01.60, start: 0.000000, bitrate: 123 kb/s
  Stream #0:0[0x1](und): Video: h264 (High) (avc1 / 0x31637661), yuv420p(progressive), 160x120 [SAR 1:1 DAR 4:3], 25 fps, 25 tbr, 12800 tbn (default)
  Stream #0:1[0x2](und): Audio: aac (LC) (mp4a / 0x6134706d), 48000 Hz, stereo, fltp, 96 kb/s (default)
At least one output file must be specified
";

    #[test]
    fn parses_timestamp() {
        assert_eq!(parse_timestamp_ms("00:00:01.60"), Some(1600.0));
        assert_eq!(parse_timestamp_ms("01:02:03.5"), Some(3723500.0));
        assert_eq!(parse_timestamp_ms("N/A"), None);
        assert_eq!(parse_timestamp_ms("bad"), None);
        assert_eq!(parse_timestamp_ms("00:00:NaN"), None);
        assert_eq!(parse_timestamp_ms("00:00:01:02"), None);
    }

    #[test]
    fn finds_dimensions_after_codec_hex_tag() {
        assert_eq!(
            find_dimensions(
                "Video: h264 (High) (avc1 / 0x31637661), yuv420p, 160x120 [SAR 1:1]"
            ),
            Some((160, 120))
        );
        assert_eq!(find_dimensions("Video: vp9, yuv420p, 1920x1080"), Some((1920, 1080)));
        assert_eq!(find_dimensions("Video: rawvideo, 0x0"), None);
        assert_eq!(find_dimensions("no dimensions here"), None);
        assert_eq!(find_dimensions("Video: h264, 99999x10"), None);
    }

    #[test]
    fn parses_ffmpeg_probe_stderr() {
        let result = parse_ffmpeg_probe_stderr(SAMPLE_STDERR);
        assert_eq!(result.width, Some(160));
        assert_eq!(result.height, Some(120));
        assert_eq!(result.duration_ms, Some(1600.0));
        assert_eq!(
            result.detail.as_deref(),
            Some("Input #0, mov,mp4,m4a,3gp,3g2,mj2, from '/tmp/clip.mp4':")
        );
    }

    #[test]
    fn probe_detail_prefers_error_lines() {
        let result = parse_ffmpeg_probe_stderr(
            "ffmpeg version 7.0\nbuilt with gcc\nInput #0, mov:\n/tmp/missing.mp4: No such file or directory\nAt least one output file must be specified\n",
        );
        assert_eq!(
            result.detail.as_deref(),
            Some("/tmp/missing.mp4: No such file or directory")
        );
        assert_eq!(result.width, None);
    }

    #[test]
    fn parses_missing_duration() {
        let result = parse_ffmpeg_probe_stderr(
            "Input #0, mp3:\n  Duration: N/A, bitrate: 128 kb/s\n  Stream #0:0: Audio: mp3\n",
        );
        assert_eq!(result.width, None);
        assert_eq!(result.height, None);
        assert_eq!(result.duration_ms, None);
    }

    #[test]
    fn resolves_ffprobe_sibling() {
        assert_eq!(
            resolve_ffprobe_bin(Path::new("/opt/bin/ffmpeg"), None),
            PathBuf::from("/opt/bin/ffprobe")
        );
        assert_eq!(
            resolve_ffprobe_bin(Path::new("ffmpeg"), None),
            PathBuf::from(if cfg!(windows) { "ffprobe.exe" } else { "ffprobe" })
        );
        assert_eq!(
            resolve_ffprobe_bin(Path::new("/opt/bin/ffmpeg"), Some(Path::new("/x/probe"))),
            PathBuf::from("/x/probe")
        );
    }

    #[test]
    fn summarize_truncates_to_first_line() {
        let long = format!("first line {}\nsecond line", "x".repeat(400));
        let summary = summarize_stderr(&long);
        assert!(summary.starts_with("first line "));
        assert!(summary.ends_with("..."));
        assert!(summary.chars().count() <= 303);
        assert_eq!(summarize_stderr("\n\n  \n"), "");
    }
}
