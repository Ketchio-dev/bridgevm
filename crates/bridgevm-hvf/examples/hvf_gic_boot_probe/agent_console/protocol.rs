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
            | "WINMIN" | "WINRESTORE" | "SHELLBAR" | "WINWATCH" | "WINICON"
            | "DISPLAYMODE" | "DISPLAYSCALE" | "DISPLAY2"
            | "LINKWATCH"
            | "PRINTWATCH"
            | "CARET"
            | "STARTAPPS"
            | "STARTAPP"
            | "OPENSHARE"
            | "INPUTCAPS"
            | "TEXTINPUT"
            | "KEYINPUT"
            | "POINTERINPUT"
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

/// The guest agent checks every argument; these labels only differ from the wire in what a receipt needs.
pub(super) fn write_command_wire_line_into(command: &str, out: &mut String) {
    let verb = command.split_whitespace().next().unwrap_or("");
    if let Some(args) = controls_args(command) {
        out.push_str("CONTROLS ");
        out.push_str(args);
    } else if verb == "WINLIST" {
        out.push_str(verb);
    } else if matches!(verb, "STARTAPP" | "OPENSHARE") {
        // The launch UUID is only for the host receipt.
        let tagged = command.rsplit_once(' ').filter(|(_, id)| valid_request_id(id));
        out.push_str(tagged.map_or(command, |(launch, _)| launch));
    } else if is_raw_verb(verb) {
        out.push_str(command);
    } else {
        out.push_str("RUN ");
        base64_encode_into(command.as_bytes(), out);
    }
    out.push('\n');
}

/// PING keeps an older relay out of the shell. CONTROLS is wire-only, never a raw verb.
pub(super) fn controls_args(command: &str) -> Option<&str> {
    command.strip_prefix("PING BVCONTROLS2 ")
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

/// Whether `line` is the reply `words`, alone or with something after it.
pub(super) fn answers(line: &str, words: &str) -> bool {
    line.strip_prefix(words)
        .is_some_and(|rest| rest.is_empty() || rest.starts_with(' '))
}

/// One line of a GET or GETRANGE reply.
pub(super) enum RangePart<'a> {
    Begin(&'a str),
    Chunk(&'a str),
    End,
    Error,
}

impl<'a> RangePart<'a> {
    pub(super) fn parse(line: &'a str) -> Option<Self> {
        if let Some(rest) = line.strip_prefix("GETBEG ") {
            Some(Self::Begin(rest))
        } else if let Some(rest) = line.strip_prefix("GETCHUNK ") {
            Some(Self::Chunk(rest))
        } else if line.starts_with("GETEND ") {
            Some(Self::End)
        } else {
            line.starts_with("ERR").then_some(Self::Error)
        }
    }

    /// The reply ends with this line, which frees the wire.
    pub(super) fn is_last(&self) -> bool {
        matches!(self, Self::End | Self::Error)
    }
}
