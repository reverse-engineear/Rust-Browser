use std::io::{BufRead, BufReader, Write};
use std::process::{Command, Stdio};

use waterfox_custom_player::Event;

#[test]
fn binary_json_lines_protocol_reports_errors_and_shuts_down() {
    let mut child = Command::new(env!("CARGO_BIN_EXE_waterfox-custom-player"))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit())
        .spawn()
        .expect("spawn bridge binary");
    let mut stdin = child.stdin.take().expect("stdin");
    let stdout = child.stdout.take().expect("stdout");
    let mut reader = BufReader::new(stdout);

    let mut read_event = || -> Event {
        let mut line = String::new();
        let read = reader.read_line(&mut line).expect("read event line");
        assert!(read > 0, "bridge closed stdout unexpectedly");
        Event::parse(line.trim()).expect("valid event JSON")
    };

    writeln!(stdin, "{{\"cmd\":\"does_not_exist\"}}").unwrap();
    stdin.flush().unwrap();
    match read_event() {
        Event::Error { code, .. } => assert_eq!(code, "protocol_error"),
        other => panic!("unexpected event: {other:?}"),
    }

    writeln!(stdin, "{{\"cmd\":\"play\"}}").unwrap();
    stdin.flush().unwrap();
    match read_event() {
        Event::Error { code, .. } => assert_eq!(code, "invalid_state"),
        other => panic!("unexpected event: {other:?}"),
    }

    writeln!(stdin, "{{\"cmd\":\"set_volume\",\"volume\":0.25}}").unwrap();
    writeln!(stdin, "{{\"cmd\":\"set_rate\",\"rate\":2}}").unwrap();
    writeln!(stdin, "{{\"cmd\":\"shutdown\"}}").unwrap();
    stdin.flush().unwrap();
    drop(stdin);

    let mut events = Vec::new();
    loop {
        let mut line = String::new();
        let read = reader.read_line(&mut line).expect("read trailing event");
        if read == 0 {
            break;
        }
        events.push(Event::parse(line.trim()).expect("valid trailing event"));
    }
    let status = child.wait().expect("wait for bridge");
    assert!(status.success());
    assert!(events.iter().any(|event| matches!(
        event,
        Event::StateChanged { state } if state == "closed"
    )));
}

#[test]
fn binary_help_and_invalid_arguments() {
    let help = Command::new(env!("CARGO_BIN_EXE_waterfox-custom-player"))
        .arg("--help")
        .output()
        .expect("run --help");
    assert!(help.status.success());
    assert!(String::from_utf8_lossy(&help.stdout).contains("--ffmpeg"));

    let bad = Command::new(env!("CARGO_BIN_EXE_waterfox-custom-player"))
        .arg("--width")
        .arg("320")
        .output()
        .expect("run invalid args");
    assert!(!bad.status.success());
    let stderr = String::from_utf8_lossy(&bad.stderr);
    assert!(stderr.contains("--width and --height"));
}
