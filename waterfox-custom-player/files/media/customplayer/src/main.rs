use std::ffi::OsString;
use std::io::{self, BufRead, BufWriter, Write};
use std::path::PathBuf;
use std::process::ExitCode;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread;
use std::time::Duration;

use waterfox_custom_player::{Command, MediaEngine, PlayerConfig};

const USAGE: &str = "\
Usage: waterfox-custom-player [OPTIONS]

Reads newline-delimited JSON commands from stdin and writes newline-delimited
JSON events to stdout.

Options:
  --ffmpeg <PATH>       FFmpeg binary (default: ffmpeg)
  --ffprobe <PATH>      ffprobe binary (default: sibling of --ffmpeg or ffprobe)
  --fps <FPS>           Output frame rate, clamped to 1..=60 (default: 24)
  --width <PIXELS>      Force output width (requires --height)
  --height <PIXELS>     Force output height (requires --width)
  --ring-capacity <N>   Bounded frame ring capacity (default: 8)
  --event-capacity <N>  Bounded event queue capacity (default: 256)
  -h, --help            Print help
  -V, --version         Print version
";

struct Cli {
    config: PlayerConfig,
    help: bool,
    version: bool,
}

fn next_value(
    args: &mut impl Iterator<Item = OsString>,
    flag: &str,
) -> Result<OsString, String> {
    args.next()
        .ok_or_else(|| format!("{flag} requires a value"))
}

fn next_string(
    args: &mut impl Iterator<Item = OsString>,
    flag: &str,
) -> Result<String, String> {
    let value = next_value(args, flag)?;
    value
        .into_string()
        .map_err(|_| format!("{flag} value is not valid UTF-8"))
}

fn parse_args() -> Result<Cli, String> {
    let mut cli = Cli {
        config: PlayerConfig::default(),
        help: false,
        version: false,
    };
    let mut args = std::env::args_os().skip(1);
    while let Some(argument) = args.next() {
        let Some(flag) = argument.to_str() else {
            return Err(format!(
                "argument is not valid UTF-8: {}",
                argument.to_string_lossy()
            ));
        };
        match flag {
            "-h" | "--help" => cli.help = true,
            "-V" | "--version" => cli.version = true,
            "--ffmpeg" => {
                cli.config.ffmpeg_bin = PathBuf::from(next_value(&mut args, flag)?);
            }
            "--ffprobe" => {
                cli.config.ffprobe_bin = Some(PathBuf::from(next_value(&mut args, flag)?));
            }
            "--fps" => {
                let value = next_string(&mut args, flag)?;
                let fps = value
                    .parse::<f64>()
                    .map_err(|_| format!("invalid --fps value: {value}"))?;
                if !fps.is_finite() {
                    return Err("--fps must be finite".into());
                }
                cli.config.fps = fps;
            }
            "--width" => {
                let value = next_string(&mut args, flag)?;
                let width = value
                    .parse::<u32>()
                    .map_err(|_| format!("invalid --width value: {value}"))?;
                if width == 0 {
                    return Err("--width must be greater than zero".into());
                }
                cli.config.width = Some(width);
            }
            "--height" => {
                let value = next_string(&mut args, flag)?;
                let height = value
                    .parse::<u32>()
                    .map_err(|_| format!("invalid --height value: {value}"))?;
                if height == 0 {
                    return Err("--height must be greater than zero".into());
                }
                cli.config.height = Some(height);
            }
            "--ring-capacity" => {
                let value = next_string(&mut args, flag)?;
                let capacity = value
                    .parse::<usize>()
                    .map_err(|_| format!("invalid --ring-capacity value: {value}"))?;
                if capacity == 0 {
                    return Err("--ring-capacity must be greater than zero".into());
                }
                cli.config.ring_capacity = capacity;
            }
            "--event-capacity" => {
                let value = next_string(&mut args, flag)?;
                let capacity = value
                    .parse::<usize>()
                    .map_err(|_| format!("invalid --event-capacity value: {value}"))?;
                if capacity == 0 {
                    return Err("--event-capacity must be greater than zero".into());
                }
                cli.config.event_capacity = capacity;
            }
            other => return Err(format!("unknown argument: {other}\n\n{USAGE}")),
        }
    }
    if cli.config.width.is_some() != cli.config.height.is_some() {
        return Err("--width and --height must be provided together".into());
    }
    Ok(cli)
}

fn apply_command(engine: &MediaEngine, command: Command) {
    let result = match command {
        Command::Load { source } => engine.load(source).map(|_| ()),
        Command::Play => engine.play(),
        Command::Pause => engine.pause(),
        Command::Stop => engine.stop(),
        Command::Seek { position_ms } => engine.seek(position_ms),
        Command::SetRate { rate } => engine.set_rate(rate),
        Command::SetVolume { volume } => engine.set_volume(volume),
        Command::Shutdown => Ok(()),
    };
    let _ = result;
}

fn pump_events(engine: &MediaEngine, stop: &AtomicBool) {
    let stdout = io::stdout();
    let mut output = BufWriter::new(stdout.lock());
    loop {
        match engine.wait_event(Duration::from_millis(50)) {
            Some(event) => {
                if writeln!(output, "{}", event.to_json()).is_err() {
                    return;
                }
                let _ = output.flush();
            }
            None => {
                if stop.load(Ordering::SeqCst) {
                    for event in engine.drain_events() {
                        if writeln!(output, "{}", event.to_json()).is_err() {
                            return;
                        }
                    }
                    let _ = output.flush();
                    return;
                }
            }
        }
    }
}

fn run() -> Result<(), String> {
    let cli = parse_args()?;
    if cli.help {
        print!("{USAGE}");
        return Ok(());
    }
    if cli.version {
        println!("waterfox-custom-player {}", env!("CARGO_PKG_VERSION"));
        return Ok(());
    }
    let engine = MediaEngine::new(cli.config);
    let stop = Arc::new(AtomicBool::new(false));
    let stop_for_pump = Arc::clone(&stop);
    thread::scope(|scope| {
        let engine_ref = &engine;
        let pump = scope.spawn(move || pump_events(engine_ref, &stop_for_pump));
        let stdin = io::stdin();
        let mut reader = stdin.lock();
        let mut line = String::new();
        loop {
            line.clear();
            match reader.read_line(&mut line) {
                Ok(0) => break,
                Ok(_) => {
                    let trimmed = line.trim();
                    if trimmed.is_empty() {
                        continue;
                    }
                    match Command::parse(trimmed) {
                        Ok(Command::Shutdown) => break,
                        Ok(command) => apply_command(&engine, command),
                        Err(error) => {
                            engine.emit_error_event("protocol_error", error.to_string());
                        }
                    }
                }
                Err(error) => {
                    engine.emit_error_event(
                        "io_error",
                        format!("failed to read stdin: {error}"),
                    );
                    break;
                }
            }
        }
        drop(reader);
        engine.close();
        stop.store(true, Ordering::SeqCst);
        let _ = pump.join();
    });
    Ok(())
}

fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("waterfox-custom-player: {error}");
            ExitCode::from(2)
        }
    }
}
