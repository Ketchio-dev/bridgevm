//! Line framing, base64, and command wire encoding.

#[derive(Default)]
pub(super) struct LineFramer {
    pub(super) pending: Vec<u8>,
    pub(super) discarding_oversized_line: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Base64DecodeError {
    Byte,
    Length,
    Padding,
}

pub(super) fn base64_encode(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len().div_ceil(3) * 4);
    base64_encode_into(bytes, &mut out);
    out
}

pub(super) fn base64_encode_into(bytes: &[u8], out: &mut String) {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    out.reserve(bytes.len().div_ceil(3) * 4);
    for chunk in bytes.chunks(3) {
        let b0 = chunk[0];
        let b1 = chunk.get(1).copied().unwrap_or(0);
        let b2 = chunk.get(2).copied().unwrap_or(0);
        out.push(TABLE[(b0 >> 2) as usize] as char);
        out.push(TABLE[(((b0 & 0x03) << 4) | (b1 >> 4)) as usize] as char);
        if chunk.len() >= 2 {
            out.push(TABLE[(((b1 & 0x0f) << 2) | (b2 >> 6)) as usize] as char);
        } else {
            out.push('=');
        }
        if chunk.len() == 3 {
            out.push(TABLE[(b2 & 0x3f) as usize] as char);
        } else {
            out.push('=');
        }
    }
}

pub(super) fn base64_decode(text: &str) -> Result<Vec<u8>, Base64DecodeError> {
    let bytes = text.as_bytes();
    if bytes.len() % 4 != 0 {
        return Err(Base64DecodeError::Length);
    }
    let mut out = Vec::with_capacity(bytes.len() / 4 * 3);
    let mut saw_padding = false;
    for chunk in bytes.chunks(4) {
        let mut vals = [0u8; 4];
        let mut padding = 0usize;
        for (i, byte) in chunk.iter().copied().enumerate() {
            match byte {
                b'A'..=b'Z' if !saw_padding => vals[i] = byte - b'A',
                b'a'..=b'z' if !saw_padding => vals[i] = byte - b'a' + 26,
                b'0'..=b'9' if !saw_padding => vals[i] = byte - b'0' + 52,
                b'+' if !saw_padding => vals[i] = 62,
                b'/' if !saw_padding => vals[i] = 63,
                b'=' => {
                    saw_padding = true;
                    padding += 1;
                    if i < 2 {
                        return Err(Base64DecodeError::Padding);
                    }
                }
                _ => return Err(Base64DecodeError::Byte),
            }
        }
        if padding > 2 {
            return Err(Base64DecodeError::Padding);
        }
        if padding > 0 && chunk[3] != b'=' {
            return Err(Base64DecodeError::Padding);
        }
        out.push((vals[0] << 2) | (vals[1] >> 4));
        if padding < 2 {
            out.push((vals[1] << 4) | (vals[2] >> 2));
        }
        if padding == 0 {
            out.push((vals[2] << 6) | vals[3]);
        }
    }
    Ok(out)
}

/// Verbs the guest agent handles directly (not shell commands). These are sent
/// to the agent verbatim; everything else is wrapped as `RUN <base64>`.
pub(super) fn is_raw_verb(token: &str) -> bool {
    matches!(
        token,
        "CLIPGET"
            | "CLIPSET"
            | "LS"
            | "LSR"
            | "GET"
            | "PUT"
            | "PUTBEG"
            | "PUTCHUNK"
            | "PUTEND"
            | "DEL"
            | "PING" | "WINLIST" | "WINBOUNDS" | "WINFOCUS" | "WINCLOSE"
            | "WINMIN" | "WINRESTORE" | "SHELLBAR" | "WINWATCH"
            | "DISPLAYMODE" | "DISPLAYSCALE" | "DISPLAY2"
            | "LINKWATCH"
            | "PRINTWATCH"
            | "CARET"
            | "STARTAPPS"
            | "STARTAPP"
    )
}

/// Build the wire line for a command string using the scripted-command rule: a
/// protocol verb (CLIPGET/CLIPSET/LS/GET/PUT/PING) is sent verbatim; anything
/// else is a shell line wrapped as `RUN <base64(cmd)>`. This lets both
/// BRIDGEVM_VIRTIO_CONSOLE_CMDS and the control file drive clipboard/file verbs
/// directly, e.g. "CLIPSET <b64>" or "CLIPGET".
pub(super) fn command_wire_line(command: &str) -> String {
    let mut line = String::new();
    write_command_wire_line_into(command, &mut line);
    line
}

pub(super) fn write_command_wire_line_into(command: &str, out: &mut String) {
    if let Some(args) = controls_args(command) {
        out.push_str("BUTTONS1 ");
        out.push_str(args);
        out.push('\n');
    } else if is_direct_agent_command(command) {
        let wire = if super::window_protocol::window_request_id(command).is_some() {
            "WINLIST"
        } else if command.starts_with("STARTAPP ") {
            tagged_launch(command).unwrap_or(command)
        } else {
            command
        };
        out.push_str(wire);
        out.push('\n');
    } else {
        out.push_str("RUN ");
        base64_encode_into(command.as_bytes(), out);
        out.push('\n');
    }
}

/// PING keeps an older relay out of the shell. BUTTONS1 is wire-only, never a raw verb.
pub(super) fn controls_args(command: &str) -> Option<&str> {
    let args = command.strip_prefix("PING BVCONTROLS1 ")?;
    let (id, target) = args.split_once(' ')?;
    let (hwnd, pid) = target.split_once(' ')?;
    let positive = |s: &str, max: u64| {
        matches!(s.as_bytes().first(), Some(b'1'..=b'9'))
            && s.parse::<u64>().is_ok_and(|value| value <= max)
    };
    (valid_request_id(id)
        && !id.bytes().any(|b| b.is_ascii_uppercase())
        && positive(hwnd, i64::MAX as u64)
        && positive(pid, u64::from(u32::MAX)))
    .then_some(args)
}

/// Only the host receipt carries vmctl's launch UUID. Guest Tools takes a single base64 AppID;
/// leave untagged clients and malformed requests untouched, so the agent still refuses the latter.
fn tagged_launch(command: &str) -> Option<&str> {
    let (launch, id) = command.rsplit_once(' ')?;
    let app = launch.strip_prefix("STARTAPP ")?;
    if !valid_request_id(id) || app.is_empty() || app.len() > 4096 {
        return None;
    }
    let bytes = base64_decode(app).ok()?;
    (base64_encode(&bytes) == app).then_some(launch)
}

pub(super) fn is_direct_agent_command(command: &str) -> bool {
    let verb = command.split_whitespace().next().unwrap_or("");
    is_raw_verb(verb) || unicode_input::is_command(command)
}

pub(super) fn parse_out_line(line: &str) -> Option<(i32, &str)> {
    let rest = line.strip_prefix("OUT ")?;
    let (exit_code, output) = rest.split_once(' ')?;
    Some((exit_code.parse().ok()?, output))
}

pub(super) fn valid_request_id(id: &str) -> bool {
    id.len() == 36
        && id.bytes().enumerate().all(|(i, b)| {
            if matches!(i, 8 | 13 | 18 | 23) {
                b == b'-'
            } else {
                b.is_ascii_hexdigit()
            }
        })
}
#[path = "input_protocol.rs"]
mod unicode_input;
