use super::super::clip_paste::LEGACY_PASTE_MARKER;
use super::super::protocol::{controls_args, valid_request_id};

/// Input payloads belong on the wire, never in diagnostic command labels.
pub(super) fn label(command: &str) -> &str {
    if let Some(label) = legacy_paste_label(command) {
        return label;
    }
    // `<id> set ... <text>`: the last word is what goes into the field.
    if controls_args(command).is_some_and(|args| args.split(' ').nth(1) == Some("set")) {
        return command.rsplit_once(' ').map_or(command, |(label, _)| label);
    }
    let (verb, rest) = command.split_once(' ').unwrap_or((command, ""));
    if !matches!(verb, "TEXTINPUT" | "KEYINPUT" | "POINTERINPUT") {
        return command;
    }
    let id = rest.split_once(' ').map_or(rest, |(id, _)| id);
    if valid_request_id(id) {
        &command[..verb.len() + 1 + id.len()]
    } else {
        "INPUT <redacted>"
    }
}

fn legacy_paste_label(command: &str) -> Option<&str> {
    let body = command.strip_prefix("powershell -NoProfile -STA -Command \"")?;
    let (_, output) = body.rsplit_once(";Write-Output '")?;
    let label = output.strip_suffix("'\"")?;
    valid_request_id(label.strip_prefix(LEGACY_PASTE_MARKER)?).then_some(label)
}

#[cfg(test)]
#[path = "input_receipt_label_tests.rs"]
mod tests;
