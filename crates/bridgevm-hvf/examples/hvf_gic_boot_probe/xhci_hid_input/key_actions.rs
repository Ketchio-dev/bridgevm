use bridgevm_hvf::xhci::SetupInputAction;

const MAX_BYTES: usize = 128;
const MAX_ACTIONS: usize = 32;

/// Comma-separated named keys, `text:<ASCII>` and `text-hex:<bytes>`. The
/// error is the reason input.ctl's reader reports.
pub(crate) fn parse_setup_input_actions(
    value: &str,
) -> Result<Vec<SetupInputAction>, &'static str> {
    if value.len() > MAX_BYTES {
        return Err("too_long");
    }
    let mut actions = Vec::new();
    for token in value.split(',').map(str::trim).filter(|token| !token.is_empty()) {
        parse_token(token, &mut actions)?;
        if actions.len() > MAX_ACTIONS {
            return Err("too_many_actions");
        }
    }
    if actions.is_empty() {
        return Err("empty");
    }
    Ok(actions)
}

fn parse_token(token: &str, actions: &mut Vec<SetupInputAction>) -> Result<(), &'static str> {
    if token.contains('*') {
        return Err("repeat");
    }
    if let Some(text) = token.strip_prefix("text:") {
        return push_text(text.as_bytes(), actions);
    }
    if let Some(hex) = token.strip_prefix("text-hex:") {
        let bytes = hex.as_bytes().chunks(2).map(|pair| match pair {
            [high, low] => {
                let digit = |byte: &u8| char::from(*byte).to_digit(16);
                Some((digit(high)? * 16 + digit(low)?) as u8)
            }
            _ => None,
        });
        let bytes: Option<Vec<u8>> = bytes.collect();
        return push_text(&bytes.ok_or("unsupported_token")?, actions);
    }
    let token = token.to_ascii_lowercase();
    if token.starts_with("0x") || token.starts_with("usage:") {
        return Err("unsupported_usage");
    }
    actions.push(match token.as_str() {
        "tab" => SetupInputAction::Tab,
        "enter" => SetupInputAction::Enter,
        "space" => SetupInputAction::Space,
        name => {
            let name = match name {
                "lgui+r" => "win+r",
                "ctrl+alt+del" => "ctrl+alt+delete",
                "escape" => "esc",
                "del" => "delete",
                name => name,
            };
            match KEYS.iter().find(|key| key.0 == name) {
                Some(&(name, modifier, usage)) => SetupInputAction::Key {
                    name,
                    modifier,
                    usage,
                },
                None if name.contains('+') => return Err("modifier"),
                None => return Err("arbitrary_text"),
            }
        }
    });
    Ok(())
}

const KEYS: &[(&str, u8, u8)] = &[
    ("ctrl+v", 0x01, 0x19),
    ("win+r", 0x08, 0x15),
    ("ctrl+alt+delete", 0x05, 0x4c),
    ("esc", 0, 0x29),
    ("backspace", 0, 0x2a),
    ("delete", 0, 0x4c),
    ("f1", 0, 0x3a),
    ("f2", 0, 0x3b),
    ("f3", 0, 0x3c),
    ("f4", 0, 0x3d),
    ("f5", 0, 0x3e),
    ("f6", 0, 0x3f),
    ("f7", 0, 0x40),
    ("f8", 0, 0x41),
    ("f9", 0, 0x42),
    ("f10", 0, 0x43),
    ("f11", 0, 0x44),
    ("f12", 0, 0x45),
    ("home", 0, 0x4a),
    ("pageup", 0, 0x4b),
    ("end", 0, 0x4d),
    ("pagedown", 0, 0x4e),
    ("right", 0, 0x4f),
    ("left", 0, 0x50),
    ("down", 0, 0x51),
    ("up", 0, 0x52),
];

fn push_text(text: &[u8], actions: &mut Vec<SetupInputAction>) -> Result<(), &'static str> {
    if text.is_empty() {
        return Err("unsupported_token");
    }
    for &byte in text {
        actions.push(text_key(byte).ok_or("unsupported_token")?);
    }
    Ok(())
}

/// The US-layout key of one printable ASCII character.
fn text_key(byte: u8) -> Option<SetupInputAction> {
    // Consecutive HID usages from the first; `\0` is a usage with no ASCII key.
    const PLAIN: &str = "abcdefghijklmnopqrstuvwxyz1234567890\0\0\0\0 -=[]\\\0;'`,./";
    const SHIFTED: &str = "ABCDEFGHIJKLMNOPQRSTUVWXYZ!@#$%^&*()\0\0\0\0\0_+{}|\0:\"~<>?";
    let find = |keys: &'static str| {
        let index = keys.bytes().position(|key| key == byte && key != 0)?;
        let name = if byte == b' ' { "space" } else { &keys[index..=index] };
        Some((name, 0x04 + index as u8))
    };
    let (modifier, (name, usage)) = find(PLAIN)
        .map(|key| (0, key))
        .or_else(|| Some((0x02, find(SHIFTED)?)))?;
    Some(SetupInputAction::Text {
        name,
        modifier,
        usage,
    })
}

#[cfg(test)]
#[path = "key_actions_tests.rs"]
mod tests;
