use std::fmt;

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ProtocolError {
    MalformedJson(String),
    ExpectedObject,
    MissingField(&'static str),
    InvalidField { field: &'static str, reason: String },
    UnknownCommand(String),
    UnknownEvent(String),
}

impl fmt::Display for ProtocolError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            ProtocolError::MalformedJson(reason) => write!(f, "malformed JSON: {reason}"),
            ProtocolError::ExpectedObject => f.write_str("expected a JSON object"),
            ProtocolError::MissingField(field) => write!(f, "missing required field `{field}`"),
            ProtocolError::InvalidField { field, reason } => {
                write!(f, "invalid field `{field}`: {reason}")
            }
            ProtocolError::UnknownCommand(command) => write!(f, "unknown command `{command}`"),
            ProtocolError::UnknownEvent(event) => write!(f, "unknown event `{event}`"),
        }
    }
}

impl std::error::Error for ProtocolError {}

#[derive(Clone, Debug, PartialEq)]
pub enum Command {
    Load { source: String },
    Play,
    Pause,
    Stop,
    Seek { position_ms: f64 },
    SetRate { rate: f64 },
    SetVolume { volume: f64 },
    Shutdown,
}

#[derive(Clone, Debug, PartialEq)]
pub enum Event {
    Loaded {
        source: String,
        width: u32,
        height: u32,
        duration_ms: f64,
        fps: f64,
    },
    FrameReady {
        serial: u64,
        pts_ms: f64,
        width: u32,
        height: u32,
        stride: usize,
    },
    StateChanged {
        state: String,
    },
    Eof {
        position_ms: f64,
    },
    Error {
        code: String,
        message: String,
    },
}

#[derive(Debug, Clone, PartialEq)]
enum JsonValue {
    Null,
    Bool(bool),
    Number(f64),
    String(String),
    Array(Vec<JsonValue>),
    Object(Vec<(String, JsonValue)>),
}

struct Parser<'a> {
    input: &'a [u8],
    pos: usize,
}

const MAX_JSON_DEPTH: usize = 32;

impl<'a> Parser<'a> {
    fn new(input: &'a str) -> Self {
        Parser {
            input: input.as_bytes(),
            pos: 0,
        }
    }

    fn skip_whitespace(&mut self) {
        while matches!(self.peek(), Some(b' ' | b'\n' | b'\r' | b'\t')) {
            self.pos += 1;
        }
    }

    fn peek(&self) -> Option<u8> {
        self.input.get(self.pos).copied()
    }

    fn parse_document(&mut self) -> Result<JsonValue, String> {
        self.skip_whitespace();
        let value = self.parse_value(0)?;
        self.skip_whitespace();
        if self.pos != self.input.len() {
            return Err(format!("unexpected trailing data at byte {}", self.pos));
        }
        Ok(value)
    }

    fn parse_value(&mut self, depth: usize) -> Result<JsonValue, String> {
        if depth > MAX_JSON_DEPTH {
            return Err("JSON nesting is too deep".into());
        }
        match self.peek() {
            Some(b'{') => self.parse_object(depth),
            Some(b'[') => self.parse_array(depth),
            Some(b'"') => self.parse_string().map(JsonValue::String),
            Some(b't') => {
                self.expect_literal(b"true")?;
                Ok(JsonValue::Bool(true))
            }
            Some(b'f') => {
                self.expect_literal(b"false")?;
                Ok(JsonValue::Bool(false))
            }
            Some(b'n') => {
                self.expect_literal(b"null")?;
                Ok(JsonValue::Null)
            }
            Some(b'-' | b'0'..=b'9') => self.parse_number().map(JsonValue::Number),
            Some(byte) => Err(format!(
                "unexpected byte 0x{byte:02x} at offset {}",
                self.pos
            )),
            None => Err("unexpected end of input".into()),
        }
    }

    fn expect_literal(&mut self, literal: &[u8]) -> Result<(), String> {
        if self.input.get(self.pos..self.pos + literal.len()) == Some(literal) {
            self.pos += literal.len();
            Ok(())
        } else {
            Err(format!("invalid literal at offset {}", self.pos))
        }
    }

    fn parse_object(&mut self, depth: usize) -> Result<JsonValue, String> {
        self.pos += 1;
        self.skip_whitespace();
        let mut fields = Vec::new();
        if self.peek() == Some(b'}') {
            self.pos += 1;
            return Ok(JsonValue::Object(fields));
        }
        loop {
            self.skip_whitespace();
            if self.peek() != Some(b'"') {
                return Err(format!("expected object key at offset {}", self.pos));
            }
            let key = self.parse_string()?;
            self.skip_whitespace();
            if self.peek() != Some(b':') {
                return Err(format!("expected ':' at offset {}", self.pos));
            }
            self.pos += 1;
            self.skip_whitespace();
            let value = self.parse_value(depth + 1)?;
            fields.push((key, value));
            self.skip_whitespace();
            match self.peek() {
                Some(b',') => {
                    self.pos += 1;
                }
                Some(b'}') => {
                    self.pos += 1;
                    return Ok(JsonValue::Object(fields));
                }
                _ => return Err(format!("expected ',' or '}}' at offset {}", self.pos)),
            }
        }
    }

    fn parse_array(&mut self, depth: usize) -> Result<JsonValue, String> {
        self.pos += 1;
        self.skip_whitespace();
        let mut values = Vec::new();
        if self.peek() == Some(b']') {
            self.pos += 1;
            return Ok(JsonValue::Array(values));
        }
        loop {
            self.skip_whitespace();
            let value = self.parse_value(depth + 1)?;
            values.push(value);
            self.skip_whitespace();
            match self.peek() {
                Some(b',') => {
                    self.pos += 1;
                }
                Some(b']') => {
                    self.pos += 1;
                    return Ok(JsonValue::Array(values));
                }
                _ => return Err(format!("expected ',' or ']' at offset {}", self.pos)),
            }
        }
    }

    fn parse_string(&mut self) -> Result<String, String> {
        if self.peek() != Some(b'"') {
            return Err(format!("expected string at offset {}", self.pos));
        }
        self.pos += 1;
        let mut out = String::new();
        loop {
            let Some(byte) = self.peek() else {
                return Err("unterminated string".into());
            };
            match byte {
                b'"' => {
                    self.pos += 1;
                    return Ok(out);
                }
                b'\\' => {
                    self.pos += 1;
                    let Some(escaped) = self.peek() else {
                        return Err("unterminated escape sequence".into());
                    };
                    self.pos += 1;
                    match escaped {
                        b'"' => out.push('"'),
                        b'\\' => out.push('\\'),
                        b'/' => out.push('/'),
                        b'b' => out.push('\u{0008}'),
                        b'f' => out.push('\u{000c}'),
                        b'n' => out.push('\n'),
                        b'r' => out.push('\r'),
                        b't' => out.push('\t'),
                        b'u' => {
                            let unit = self.parse_hex4()?;
                            let scalar = if (0xd800..=0xdbff).contains(&unit) {
                                if self.input.get(self.pos..self.pos + 2) != Some(b"\\u") {
                                    return Err("missing low surrogate escape".into());
                                }
                                self.pos += 2;
                                let low = self.parse_hex4()?;
                                if !(0xdc00..=0xdfff).contains(&low) {
                                    return Err("invalid low surrogate".into());
                                }
                                0x10000
                                    + (((unit as u32) - 0xd800) << 10)
                                    + ((low as u32) - 0xdc00)
                            } else if (0xdc00..=0xdfff).contains(&unit) {
                                return Err("unexpected low surrogate".into());
                            } else {
                                unit as u32
                            };
                            let ch = char::from_u32(scalar)
                                .ok_or_else(|| "invalid unicode escape".to_string())?;
                            out.push(ch);
                        }
                        other => {
                            return Err(format!("invalid escape sequence \\{}", other as char));
                        }
                    }
                }
                0x00..=0x1f => {
                    return Err(format!("unescaped control character at offset {}", self.pos));
                }
                _ => {
                    let start = self.pos;
                    while let Some(current) = self.peek() {
                        if current == b'"' || current == b'\\' || current < 0x20 {
                            break;
                        }
                        self.pos += 1;
                    }
                    let text = std::str::from_utf8(&self.input[start..self.pos])
                        .map_err(|_| "invalid UTF-8 in string".to_string())?;
                    out.push_str(text);
                }
            }
        }
    }

    fn parse_hex4(&mut self) -> Result<u16, String> {
        let Some(digits) = self.input.get(self.pos..self.pos + 4) else {
            return Err("truncated unicode escape".into());
        };
        let mut value: u16 = 0;
        for &digit in digits {
            let nibble = match digit {
                b'0'..=b'9' => digit - b'0',
                b'a'..=b'f' => digit - b'a' + 10,
                b'A'..=b'F' => digit - b'A' + 10,
                _ => return Err("invalid unicode escape".into()),
            };
            value = (value << 4) | nibble as u16;
        }
        self.pos += 4;
        Ok(value)
    }

    fn parse_number(&mut self) -> Result<f64, String> {
        let start = self.pos;
        if self.peek() == Some(b'-') {
            self.pos += 1;
        }
        match self.peek() {
            Some(b'0') => {
                self.pos += 1;
                if matches!(self.peek(), Some(b'0'..=b'9')) {
                    return Err(format!("leading zero in number at offset {start}"));
                }
            }
            Some(b'1'..=b'9') => {
                while matches!(self.peek(), Some(b'0'..=b'9')) {
                    self.pos += 1;
                }
            }
            _ => return Err(format!("invalid number at offset {start}")),
        }
        if self.peek() == Some(b'.') {
            self.pos += 1;
            let fraction_start = self.pos;
            while matches!(self.peek(), Some(b'0'..=b'9')) {
                self.pos += 1;
            }
            if self.pos == fraction_start {
                return Err(format!("invalid number at offset {start}"));
            }
        }
        if matches!(self.peek(), Some(b'e' | b'E')) {
            self.pos += 1;
            if matches!(self.peek(), Some(b'+' | b'-')) {
                self.pos += 1;
            }
            let exponent_start = self.pos;
            while matches!(self.peek(), Some(b'0'..=b'9')) {
                self.pos += 1;
            }
            if self.pos == exponent_start {
                return Err(format!("invalid number at offset {start}"));
            }
        }
        let text = std::str::from_utf8(&self.input[start..self.pos])
            .map_err(|_| "invalid number".to_string())?;
        let value = text
            .parse::<f64>()
            .map_err(|_| format!("invalid number at offset {start}"))?;
        if !value.is_finite() {
            return Err(format!("number out of range at offset {start}"));
        }
        Ok(value)
    }
}

fn parse_json(line: &str) -> Result<JsonValue, ProtocolError> {
    Parser::new(line)
        .parse_document()
        .map_err(ProtocolError::MalformedJson)
}

fn object_fields(value: JsonValue) -> Result<Vec<(String, JsonValue)>, ProtocolError> {
    match value {
        JsonValue::Object(fields) => Ok(fields),
        _ => Err(ProtocolError::ExpectedObject),
    }
}

fn field<'a>(fields: &'a [(String, JsonValue)], name: &str) -> Option<&'a JsonValue> {
    fields
        .iter()
        .rev()
        .find(|(key, _)| key == name)
        .map(|(_, value)| value)
}

fn required_field<'a>(
    fields: &'a [(String, JsonValue)],
    name: &'static str,
) -> Result<&'a JsonValue, ProtocolError> {
    field(fields, name).ok_or(ProtocolError::MissingField(name))
}

fn required_string(
    fields: &[(String, JsonValue)],
    name: &'static str,
) -> Result<String, ProtocolError> {
    match required_field(fields, name)? {
        JsonValue::String(value) => Ok(value.clone()),
        _ => Err(ProtocolError::InvalidField {
            field: name,
            reason: "expected string".into(),
        }),
    }
}

fn required_f64(fields: &[(String, JsonValue)], name: &'static str) -> Result<f64, ProtocolError> {
    match required_field(fields, name)? {
        JsonValue::Number(value) => Ok(*value),
        _ => Err(ProtocolError::InvalidField {
            field: name,
            reason: "expected number".into(),
        }),
    }
}

fn required_u64(fields: &[(String, JsonValue)], name: &'static str) -> Result<u64, ProtocolError> {
    match required_field(fields, name)? {
        JsonValue::Number(value)
            if *value >= 0.0 && value.fract() == 0.0 && *value <= u64::MAX as f64 =>
        {
            Ok(*value as u64)
        }
        _ => Err(ProtocolError::InvalidField {
            field: name,
            reason: "expected non-negative integer".into(),
        }),
    }
}

fn required_u32(fields: &[(String, JsonValue)], name: &'static str) -> Result<u32, ProtocolError> {
    match required_field(fields, name)? {
        JsonValue::Number(value)
            if *value >= 0.0 && value.fract() == 0.0 && *value <= u32::MAX as f64 =>
        {
            Ok(*value as u32)
        }
        _ => Err(ProtocolError::InvalidField {
            field: name,
            reason: "expected non-negative 32-bit integer".into(),
        }),
    }
}

fn required_usize(
    fields: &[(String, JsonValue)],
    name: &'static str,
) -> Result<usize, ProtocolError> {
    let value = required_u64(fields, name)?;
    usize::try_from(value).map_err(|_| ProtocolError::InvalidField {
        field: name,
        reason: "value does not fit in usize".into(),
    })
}

fn push_quoted(out: &mut String, value: &str) {
    out.push('"');
    for ch in value.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            '\u{0008}' => out.push_str("\\b"),
            '\u{000c}' => out.push_str("\\f"),
            ch if (ch as u32) < 0x20 => {
                out.push_str(&format!("\\u{:04x}", ch as u32));
            }
            ch => out.push(ch),
        }
    }
    out.push('"');
}

fn push_number(out: &mut String, value: f64) {
    if value.is_finite() {
        out.push_str(&value.to_string());
    } else {
        out.push_str("null");
    }
}

fn push_field_string(out: &mut String, name: &str, value: &str, first: bool) {
    if !first {
        out.push(',');
    }
    push_quoted(out, name);
    out.push(':');
    push_quoted(out, value);
}

fn push_field_number(out: &mut String, name: &str, value: f64) {
    out.push(',');
    push_quoted(out, name);
    out.push(':');
    push_number(out, value);
}

impl Command {
    pub fn parse(line: &str) -> Result<Command, ProtocolError> {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            return Err(ProtocolError::MalformedJson("empty input".into()));
        }
        let fields = object_fields(parse_json(trimmed)?)?;
        let command = match field(&fields, "cmd").or_else(|| field(&fields, "command")) {
            Some(JsonValue::String(value)) => value.clone(),
            Some(_) => {
                return Err(ProtocolError::InvalidField {
                    field: "cmd",
                    reason: "expected string".into(),
                });
            }
            None => return Err(ProtocolError::MissingField("cmd")),
        };
        match command.as_str() {
            "load" => {
                let source = required_string(&fields, "source")?;
                if source.is_empty() {
                    return Err(ProtocolError::InvalidField {
                        field: "source",
                        reason: "must not be empty".into(),
                    });
                }
                Ok(Command::Load { source })
            }
            "play" => Ok(Command::Play),
            "pause" => Ok(Command::Pause),
            "stop" => Ok(Command::Stop),
            "seek" => Ok(Command::Seek {
                position_ms: required_f64(&fields, "position_ms")?,
            }),
            "set_rate" => Ok(Command::SetRate {
                rate: required_f64(&fields, "rate")?,
            }),
            "set_volume" => Ok(Command::SetVolume {
                volume: required_f64(&fields, "volume")?,
            }),
            "shutdown" => Ok(Command::Shutdown),
            other => Err(ProtocolError::UnknownCommand(other.to_string())),
        }
    }

    pub fn to_json(&self) -> String {
        let mut out = String::from("{\"cmd\":");
        match self {
            Command::Load { source } => {
                push_quoted(&mut out, "load");
                push_field_string(&mut out, "source", source, false);
            }
            Command::Play => push_quoted(&mut out, "play"),
            Command::Pause => push_quoted(&mut out, "pause"),
            Command::Stop => push_quoted(&mut out, "stop"),
            Command::Seek { position_ms } => {
                push_quoted(&mut out, "seek");
                push_field_number(&mut out, "position_ms", *position_ms);
            }
            Command::SetRate { rate } => {
                push_quoted(&mut out, "set_rate");
                push_field_number(&mut out, "rate", *rate);
            }
            Command::SetVolume { volume } => {
                push_quoted(&mut out, "set_volume");
                push_field_number(&mut out, "volume", *volume);
            }
            Command::Shutdown => push_quoted(&mut out, "shutdown"),
        }
        out.push('}');
        out
    }

    pub fn to_line(&self) -> String {
        let mut line = self.to_json();
        line.push('\n');
        line
    }
}

impl Event {
    pub fn parse(line: &str) -> Result<Event, ProtocolError> {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            return Err(ProtocolError::MalformedJson("empty input".into()));
        }
        let fields = object_fields(parse_json(trimmed)?)?;
        let event = match field(&fields, "event") {
            Some(JsonValue::String(value)) => value.clone(),
            Some(_) => {
                return Err(ProtocolError::InvalidField {
                    field: "event",
                    reason: "expected string".into(),
                });
            }
            None => return Err(ProtocolError::MissingField("event")),
        };
        match event.as_str() {
            "loaded" => {
                let source = required_string(&fields, "source")?;
                let width = required_u32(&fields, "width")?;
                let height = required_u32(&fields, "height")?;
                let duration_ms = required_f64(&fields, "duration_ms")?;
                let fps = match field(&fields, "fps") {
                    Some(JsonValue::Number(value)) => *value,
                    Some(_) => {
                        return Err(ProtocolError::InvalidField {
                            field: "fps",
                            reason: "expected number".into(),
                        });
                    }
                    None => 0.0,
                };
                Ok(Event::Loaded {
                    source,
                    width,
                    height,
                    duration_ms,
                    fps,
                })
            }
            "frame_ready" => Ok(Event::FrameReady {
                serial: required_u64(&fields, "serial")?,
                pts_ms: required_f64(&fields, "pts_ms")?,
                width: required_u32(&fields, "width")?,
                height: required_u32(&fields, "height")?,
                stride: required_usize(&fields, "stride")?,
            }),
            "state_changed" => Ok(Event::StateChanged {
                state: required_string(&fields, "state")?,
            }),
            "eof" => Ok(Event::Eof {
                position_ms: required_f64(&fields, "position_ms")?,
            }),
            "error" => Ok(Event::Error {
                code: required_string(&fields, "code")?,
                message: required_string(&fields, "message")?,
            }),
            other => Err(ProtocolError::UnknownEvent(other.to_string())),
        }
    }

    pub fn to_json(&self) -> String {
        let mut out = String::from("{\"event\":");
        match self {
            Event::Loaded {
                source,
                width,
                height,
                duration_ms,
                fps,
            } => {
                push_quoted(&mut out, "loaded");
                push_field_string(&mut out, "source", source, false);
                out.push_str(",\"width\":");
                out.push_str(&width.to_string());
                out.push_str(",\"height\":");
                out.push_str(&height.to_string());
                push_field_number(&mut out, "duration_ms", *duration_ms);
                push_field_number(&mut out, "fps", *fps);
            }
            Event::FrameReady {
                serial,
                pts_ms,
                width,
                height,
                stride,
            } => {
                push_quoted(&mut out, "frame_ready");
                out.push_str(",\"serial\":");
                out.push_str(&serial.to_string());
                push_field_number(&mut out, "pts_ms", *pts_ms);
                out.push_str(",\"width\":");
                out.push_str(&width.to_string());
                out.push_str(",\"height\":");
                out.push_str(&height.to_string());
                out.push_str(",\"stride\":");
                out.push_str(&stride.to_string());
            }
            Event::StateChanged { state } => {
                push_quoted(&mut out, "state_changed");
                push_field_string(&mut out, "state", state, false);
            }
            Event::Eof { position_ms } => {
                push_quoted(&mut out, "eof");
                push_field_number(&mut out, "position_ms", *position_ms);
            }
            Event::Error { code, message } => {
                push_quoted(&mut out, "error");
                push_field_string(&mut out, "code", code, false);
                push_field_string(&mut out, "message", message, false);
            }
        }
        out.push('}');
        out
    }

    pub fn to_line(&self) -> String {
        let mut line = self.to_json();
        line.push('\n');
        line
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn commands_round_trip_through_json_lines() {
        let commands = vec![
            Command::Load {
                source: "/tmp/clip \"one\" \\ two\né😀.mp4".into(),
            },
            Command::Play,
            Command::Pause,
            Command::Stop,
            Command::Seek { position_ms: 1234.5 },
            Command::SetRate { rate: 0.25 },
            Command::SetVolume { volume: 1.75 },
            Command::Shutdown,
        ];
        for command in commands {
            let line = command.to_line();
            assert!(line.ends_with('\n'));
            assert_eq!(line.matches('\n').count(), 1);
            assert_eq!(Command::parse(&line).unwrap(), command);
        }
    }

    #[test]
    fn events_round_trip_through_json_lines() {
        let events = vec![
            Event::Loaded {
                source: "https://example.invalid/a b.mp4?x=1&y=2".into(),
                width: 640,
                height: 360,
                duration_ms: 5000.25,
                fps: 24.0,
            },
            Event::FrameReady {
                serial: 42,
                pts_ms: 1750.0,
                width: 640,
                height: 360,
                stride: 2560,
            },
            Event::StateChanged {
                state: "playing".into(),
            },
            Event::Eof {
                position_ms: 5000.0,
            },
            Event::Error {
                code: "load_failed".into(),
                message: "bad \"source\"\nline".into(),
            },
        ];
        for event in events {
            let line = event.to_line();
            assert!(line.ends_with('\n'));
            assert_eq!(Event::parse(&line).unwrap(), event);
        }
    }

    #[test]
    fn command_parsing_handles_whitespace_aliases_and_extra_fields() {
        assert_eq!(
            Command::parse("  { \"command\" : \"pause\" , \"id\" : 7 } \n").unwrap(),
            Command::Pause
        );
        assert_eq!(
            Command::parse(r#"{"cmd":"load","source":"\u00e9\ud83d\ude00.mp4"}"#).unwrap(),
            Command::Load {
                source: "é😀.mp4".into()
            }
        );
        assert_eq!(
            Command::parse(r#"{"cmd":"seek","position_ms":1.5e2}"#).unwrap(),
            Command::Seek { position_ms: 150.0 }
        );
    }

    #[test]
    fn command_parsing_rejects_bad_input() {
        assert!(matches!(
            Command::parse(""),
            Err(ProtocolError::MalformedJson(_))
        ));
        assert!(matches!(
            Command::parse("{"),
            Err(ProtocolError::MalformedJson(_))
        ));
        assert_eq!(
            Command::parse("[]").unwrap_err(),
            ProtocolError::ExpectedObject
        );
        assert_eq!(
            Command::parse(r#"{"cmd":"play"} trailing"#).unwrap_err(),
            ProtocolError::MalformedJson("unexpected trailing data at byte 15".into())
        );
        assert_eq!(
            Command::parse(r#"{"cmd":"seek"}"#).unwrap_err(),
            ProtocolError::MissingField("position_ms")
        );
        assert!(matches!(
            Command::parse(r#"{"cmd":"seek","position_ms":"1"}"#).unwrap_err(),
            ProtocolError::InvalidField {
                field: "position_ms",
                ..
            }
        ));
        assert_eq!(
            Command::parse(r#"{"cmd":"rewind"}"#).unwrap_err(),
            ProtocolError::UnknownCommand("rewind".into())
        );
        assert_eq!(
            Command::parse(r#"{"cmd":"load","source":""}"#).unwrap_err(),
            ProtocolError::InvalidField {
                field: "source",
                reason: "must not be empty".into()
            }
        );
        assert!(matches!(
            Command::parse(r#"{"cmd":"load","source":"\ud800"}"#),
            Err(ProtocolError::MalformedJson(_))
        ));
        assert!(matches!(
            Command::parse(r#"{"cmd":"seek","position_ms":1e999}"#),
            Err(ProtocolError::MalformedJson(_))
        ));
        assert!(matches!(
            Command::parse(r#"{"cmd":"seek","position_ms":01}"#),
            Err(ProtocolError::MalformedJson(_))
        ));
    }

    #[test]
    fn event_parsing_rejects_bad_input() {
        assert_eq!(
            Event::parse(r#"{"event":"unknown"}"#).unwrap_err(),
            ProtocolError::UnknownEvent("unknown".into())
        );
        assert_eq!(
            Event::parse(r#"{"event":"frame_ready","serial":1,"pts_ms":0,"width":2,"height":2,"stride":"8"}"#)
                .unwrap_err(),
            ProtocolError::InvalidField {
                field: "stride",
                reason: "expected non-negative integer".into()
            }
        );
        assert_eq!(
            Event::parse(r#"{"event":"eof"}"#).unwrap_err(),
            ProtocolError::MissingField("position_ms")
        );
    }

    #[test]
    fn serializer_escapes_control_characters() {
        let event = Event::Error {
            code: "x".into(),
            message: "a\u{0001}b\tc\rd\ne\"f\\g".into(),
        };
        let json = event.to_json();
        assert!(json.contains("\\u0001"));
        assert!(json.contains("\\t"));
        assert!(json.contains("\\r"));
        assert!(json.contains("\\n"));
        assert!(json.contains("\\\""));
        assert!(json.contains("\\\\"));
        assert_eq!(Event::parse(&json).unwrap(), event);
    }

    #[test]
    fn non_finite_event_numbers_serialize_as_null() {
        let event = Event::Eof {
            position_ms: f64::NAN,
        };
        assert_eq!(event.to_json(), r#"{"event":"eof","position_ms":null}"#);
        assert!(Event::parse(&event.to_json()).is_err());
    }
}
