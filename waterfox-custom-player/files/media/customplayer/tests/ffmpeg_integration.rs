use std::env;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use waterfox_custom_player::{Event, MediaEngine, PlayerConfig, State};

fn find_ffmpeg() -> Option<PathBuf> {
    let mut candidates = Vec::new();
    if let Ok(path) = env::var("WATERFOX_FFMPEG_BIN") {
        if !path.is_empty() {
            candidates.push(PathBuf::from(path));
        }
    }
    candidates.push(PathBuf::from("ffmpeg"));
    if let Ok(home) = env::var("HOME") {
        candidates.push(PathBuf::from(&home).join(".local/bin/ffmpeg"));
    }
    candidates.push(PathBuf::from("/usr/bin/ffmpeg"));
    candidates.push(PathBuf::from("/usr/local/bin/ffmpeg"));
    for candidate in candidates {
        let works = Command::new(&candidate)
            .arg("-version")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .map(|status| status.success())
            .unwrap_or(false);
        if works {
            return Some(candidate);
        }
    }
    None
}

struct TempDir {
    path: PathBuf,
}

impl TempDir {
    fn new(label: &str) -> Self {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|duration| duration.as_nanos())
            .unwrap_or(0);
        let path = env::temp_dir().join(format!(
            "waterfox-custom-player-{label}-{}-{nanos}",
            std::process::id()
        ));
        fs::create_dir_all(&path).expect("create temp dir");
        TempDir { path }
    }

    fn path(&self) -> &Path {
        &self.path
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.path);
    }
}

fn generate_clip(ffmpeg: &Path, output: &Path, duration_secs: f64) -> bool {
    let source = format!("testsrc=size=160x120:rate=25:duration={duration_secs}");
    let result = Command::new(ffmpeg)
        .args(["-y", "-hide_banner", "-v", "error", "-f", "lavfi", "-i"])
        .arg(&source)
        .args([
            "-c:v",
            "mpeg4",
            "-q:v",
            "5",
            "-pix_fmt",
            "yuv420p",
        ])
        .arg(output)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .output();
    match result {
        Ok(output) => {
            if !output.status.success() {
                eprintln!(
                    "clip generation failed: {}",
                    String::from_utf8_lossy(&output.stderr)
                );
                false
            } else {
                output.status.success()
            }
        }
        Err(error) => {
            eprintln!("clip generation failed: {error}");
            false
        }
    }
}

fn wait_event<F>(engine: &MediaEngine, timeout: Duration, predicate: F) -> Option<Event>
where
    F: Fn(&Event) -> bool,
{
    let deadline = Instant::now() + timeout;
    let mut seen = Vec::new();
    loop {
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            eprintln!("timed out waiting for event; saw {seen:?}");
            return None;
        }
        match engine.wait_event(remaining) {
            Some(event) => {
                if predicate(&event) {
                    return Some(event);
                }
                seen.push(event);
            }
            None => {
                eprintln!("timed out waiting for event; saw {seen:?}");
                return None;
            }
        }
    }
}

#[test]
fn ffmpeg_play_pause_seek_stop_roundtrip() {
    let Some(ffmpeg) = find_ffmpeg() else {
        eprintln!("skipping ffmpeg_play_pause_seek_stop_roundtrip: ffmpeg not found");
        return;
    };
    let temp = TempDir::new("roundtrip");
    let clip = temp.path().join("clip.mp4");
    assert!(generate_clip(&ffmpeg, &clip, 2.0));

    let config = PlayerConfig::new()
        .with_ffmpeg_bin(ffmpeg)
        .with_fps(25.0)
        .with_ring_capacity(4);
    let engine = MediaEngine::new(config);
    let info = engine
        .load(clip.to_string_lossy().to_string())
        .expect("load clip");
    assert_eq!(info.width, 160);
    assert_eq!(info.height, 120);
    assert_eq!(info.fps, 25.0);
    assert!(
        info.duration_ms > 1500.0 && info.duration_ms < 2500.0,
        "duration {}",
        info.duration_ms
    );
    assert_eq!(engine.state(), State::Ready);
    assert_eq!(engine.dimensions(), Some((160, 120)));
    assert!((engine.duration_ms() - info.duration_ms).abs() < 0.001);
    let load_events = engine.drain_events();
    assert!(load_events.iter().any(|event| matches!(
        event,
        Event::Loaded {
            width: 160,
            height: 120,
            ..
        }
    )));
    assert!(load_events.iter().any(|event| matches!(
        event,
        Event::StateChanged { state } if state == "ready"
    )));

    engine.play().expect("play");
    assert_eq!(engine.state(), State::Playing);
    assert!(engine.is_playing());
    let first = engine
        .wait_for_frame(0, Duration::from_secs(5))
        .expect("first frame");
    assert_eq!(first.width(), 160);
    assert_eq!(first.height(), 120);
    assert_eq!(first.stride(), 640);
    assert_eq!(first.byte_len(), 640 * 120);
    assert!(first.data().iter().any(|&byte| byte != 0));
    assert!(first.pts_ms() >= 0.0 && first.pts_ms() < 500.0, "pts {}", first.pts_ms());

    let mut serial = first.serial();
    let mut previous_pts = first.pts_ms();
    while serial < 5 {
        let frame = engine
            .wait_for_frame(serial, Duration::from_secs(5))
            .expect("playing frame");
        assert!(frame.serial() > serial);
        let step = frame.pts_ms() - previous_pts;
        let frames_skipped = (step / 40.0).round();
        assert!(frames_skipped >= 1.0, "pts step {step}");
        assert!(
            (step - frames_skipped * 40.0).abs() < 0.02,
            "pts step {step} is not a multiple of the 40ms frame interval"
        );
        previous_pts = frame.pts_ms();
        serial = frame.serial();
    }

    engine.pause().expect("pause");
    assert_eq!(engine.state(), State::Paused);
    assert!(!engine.is_playing());
    let paused_serial = engine.latest_frame().expect("frame").serial();
    let paused_position = engine.position_ms();
    std::thread::sleep(Duration::from_millis(150));
    assert_eq!(
        engine.latest_frame().expect("frame").serial(),
        paused_serial
    );
    assert!((engine.position_ms() - paused_position).abs() < 0.001);

    engine.seek(1000.0).expect("paused seek");
    assert_eq!(engine.state(), State::Paused);
    assert!((engine.position_ms() - 1000.0).abs() < 0.001);
    let sought = engine
        .wait_for_frame(paused_serial, Duration::from_secs(5))
        .expect("sought frame");
    assert!(sought.serial() > paused_serial);
    assert!(
        (sought.pts_ms() - 1000.0).abs() < 0.001,
        "pts {}",
        sought.pts_ms()
    );
    let sought_serial = sought.serial();
    std::thread::sleep(Duration::from_millis(120));
    assert_eq!(
        engine.latest_frame().expect("frame").serial(),
        sought_serial
    );

    engine.play().expect("play after paused seek");
    assert_eq!(engine.state(), State::Playing);
    let resumed = engine
        .wait_for_frame(sought_serial, Duration::from_secs(5))
        .expect("resumed frame");
    assert!(resumed.serial() > sought_serial);
    assert!(
        resumed.pts_ms() >= 1000.0 && resumed.pts_ms() < 1500.0,
        "resumed pts {}",
        resumed.pts_ms()
    );

    engine.seek(0.0).expect("playing seek");
    let before_restart = engine.latest_frame().expect("frame").serial();
    let restarted = engine
        .wait_for_frame(before_restart, Duration::from_secs(5))
        .expect("restarted frame");
    assert!(restarted.serial() > before_restart);
    assert!(
        restarted.pts_ms() < 800.0,
        "restarted pts {}",
        restarted.pts_ms()
    );
    assert_eq!(engine.state(), State::Playing);

    let buffer = engine.frame_buffer();
    let stats = buffer.stats();
    assert_eq!(stats.capacity, 4);
    assert!(stats.len <= 4);
    assert!(stats.pushed >= 5);
    assert!(stats.evicted >= 1);

    engine.stop().expect("stop");
    assert_eq!(engine.state(), State::Stopped);
    assert!(!engine.is_playing());
    assert_eq!(engine.position_ms(), 0.0);
    let stopped_serial = engine.latest_frame().expect("frame").serial();
    std::thread::sleep(Duration::from_millis(150));
    assert_eq!(
        engine.latest_frame().expect("frame").serial(),
        stopped_serial
    );
    let stop_events = engine.drain_events();
    assert!(stop_events.iter().any(|event| matches!(
        event,
        Event::StateChanged { state } if state == "stopped"
    )));

    let drop_started = Instant::now();
    drop(engine);
    assert!(drop_started.elapsed() < Duration::from_secs(3));
    assert!(buffer.is_closed());
}

#[test]
fn ffmpeg_rate_volume_eof_and_replay() {
    let Some(ffmpeg) = find_ffmpeg() else {
        eprintln!("skipping ffmpeg_rate_volume_eof_and_replay: ffmpeg not found");
        return;
    };
    let temp = TempDir::new("rate");
    let clip = temp.path().join("clip.mp4");
    assert!(generate_clip(&ffmpeg, &clip, 2.0));

    let config = PlayerConfig::new()
        .with_ffmpeg_bin(ffmpeg)
        .with_fps(25.0)
        .with_ring_capacity(6);
    let engine = MediaEngine::new(config);
    let info = engine
        .load(clip.to_string_lossy().to_string())
        .expect("load clip");
    engine.play().expect("play");
    let first = engine
        .wait_for_frame(0, Duration::from_secs(5))
        .expect("first frame");

    engine.set_volume(0.5).expect("volume");
    assert_eq!(engine.volume(), 0.5);
    engine.set_volume(50.0).expect("volume clamp");
    assert_eq!(engine.volume(), 2.0);

    engine.set_rate(4.0).expect("rate");
    assert_eq!(engine.rate(), 4.0);
    let rate_started = Instant::now();
    let eof = wait_event(&engine, Duration::from_secs(6), |event| {
        matches!(event, Event::Eof { .. })
    })
    .expect("eof event");
    let elapsed = rate_started.elapsed();
    match eof {
        Event::Eof { position_ms } => {
            assert!(position_ms > 0.0);
            assert!((position_ms - info.duration_ms).abs() < 1.0);
        }
        _ => unreachable!(),
    }
    assert!(
        elapsed < Duration::from_millis(1400),
        "4x playback of a remaining 2s clip took {elapsed:?}"
    );
    assert_eq!(engine.state(), State::Ended);
    assert!(!engine.is_playing());

    let stats = engine.frame_buffer().stats();
    assert_eq!(stats.capacity, 6);
    assert!(stats.len <= 6);
    assert!(stats.evicted > 0);
    let last_serial = engine.latest_frame().expect("last frame").serial();
    assert!(last_serial > first.serial());

    engine.play().expect("replay after ended");
    assert_eq!(engine.state(), State::Playing);
    let replayed = engine
        .wait_for_frame(last_serial, Duration::from_secs(5))
        .expect("replayed frame");
    assert!(replayed.serial() > last_serial);
    assert!(
        replayed.pts_ms() < 500.0,
        "replay started at pts {}",
        replayed.pts_ms()
    );
    engine.stop().expect("stop");
    assert_eq!(engine.state(), State::Stopped);

    let drop_started = Instant::now();
    drop(engine);
    assert!(drop_started.elapsed() < Duration::from_secs(3));
}

#[test]
fn ffmpeg_missing_source_reports_error() {
    let Some(ffmpeg) = find_ffmpeg() else {
        eprintln!("skipping ffmpeg_missing_source_reports_error: ffmpeg not found");
        return;
    };
    let temp = TempDir::new("missing");
    let missing = temp.path().join("does-not-exist.mp4");
    let config = PlayerConfig::new().with_ffmpeg_bin(ffmpeg);
    let engine = MediaEngine::new(config);
    let error = engine
        .load(missing.to_string_lossy().to_string())
        .expect_err("missing source should fail");
    assert_eq!(error.code(), "load_failed");
    assert_eq!(engine.state(), State::Error);
    assert!(engine.last_error().is_some());
    assert!(engine.info().is_none());
    let events = engine.drain_events();
    assert!(events.iter().any(|event| matches!(
        event,
        Event::Error { code, .. } if code == "load_failed"
    )));
    assert!(events.iter().any(|event| matches!(
        event,
        Event::StateChanged { state } if state == "error"
    )));
    engine.stop().expect("stop after error");
    assert_eq!(engine.state(), State::Stopped);
}
