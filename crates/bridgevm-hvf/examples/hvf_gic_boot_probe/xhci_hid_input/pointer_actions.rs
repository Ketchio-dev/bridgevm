use bridgevm_hvf::xhci::{PointerInputAction, PointerPosition};

const MAX_BYTES: usize = 128;
const MAX_ACTIONS: usize = 16;
// Live Linux gestures hold a state by repeating its report, one per 4 ms pacing
// interval; Linux ignores the repeats. Every hold must outlast libinput's 25 ms
// button debounce, and a drag's ends must give the apps time to answer.
const DOUBLE_CLICK_HOLD_REPORTS: usize = 15;
// GNOME dropped the second click after a 40 ms gap whenever its compositor was late.
const DOUBLE_CLICK_GAP_REPORTS: usize = 30;
const DRAG_HOLD_REPORTS: usize = 25;
const DRAG_STEPS: i32 = 8;
const DRAG_STEP_REPORTS: usize = 5;

/// Pointer actions separated by commas or blanks. `live` input.ctl lines also
/// take the Linux launcher's gestures. The error is the reason its reader reports.
pub(crate) fn parse_pointer_input_actions(
    value: &str,
    live: bool,
) -> Result<Vec<PointerInputAction>, &'static str> {
    if value.len() > MAX_BYTES {
        return Err("too_long");
    }
    let trimmed = value.trim();
    // The Linux launcher's physical input extensions apply only to live commands.
    // Each is a whole line, never part of a coalescible move or a boot sequence.
    if live && crate::env_flag("BRIDGEVM_LINUX_KEYBOARD") {
        if let Some(position) = trimmed.strip_prefix("middle-press:") {
            return Ok(vec![PointerInputAction::Press {
                position: parse_position(position)?,
                buttons: 4,
            }]);
        }
        if let Some(position) = trimmed.strip_prefix("double-click:") {
            return Ok(double_click(parse_position(position)?));
        }
        if let Some((from, to)) = trimmed
            .strip_prefix("drag:")
            .and_then(|ends| ends.split_once(':'))
        {
            return Ok(drag(parse_position(from)?, parse_position(to)?));
        }
    }
    let mut actions = Vec::new();
    for token in trimmed
        .split([',', ' ', '\t', '\n'])
        .filter(|token| !token.is_empty())
    {
        parse_token(&token.to_ascii_lowercase(), &mut actions)?;
        if actions.len() > MAX_ACTIONS {
            return Err("too_many_actions");
        }
    }
    if actions.is_empty() {
        return Err("empty");
    }
    Ok(actions)
}

fn double_click(position: PointerPosition) -> Vec<PointerInputAction> {
    let press = PointerInputAction::Press {
        position,
        buttons: 1,
    };
    let release = PointerInputAction::Release(position);
    let mut actions = Vec::new();
    actions.extend([press; DOUBLE_CLICK_HOLD_REPORTS]);
    actions.extend([release; DOUBLE_CLICK_GAP_REPORTS]);
    actions.extend([press; DOUBLE_CLICK_HOLD_REPORTS]);
    actions.push(release);
    actions
}

/// Queued as one sequence, so the release is there whenever the press is.
fn drag(from: PointerPosition, to: PointerPosition) -> Vec<PointerInputAction> {
    let between = |from: u16, to: u16, step: i32| {
        (i32::from(from) + (i32::from(to) - i32::from(from)) * step / DRAG_STEPS) as u16
    };
    let mut actions = vec![
        PointerInputAction::Press {
            position: from,
            buttons: 1,
        };
        DRAG_HOLD_REPORTS
    ];
    for step in 1..=DRAG_STEPS {
        let point = PointerPosition::new(
            between(from.x(), to.x(), step),
            between(from.y(), to.y(), step),
        )
        .expect("a point between two valid positions");
        actions.extend([PointerInputAction::Move(point); DRAG_STEP_REPORTS]);
    }
    actions.extend([PointerInputAction::Move(to); DRAG_HOLD_REPORTS]);
    actions.push(PointerInputAction::Release(to));
    actions
}

fn parse_token(token: &str, actions: &mut Vec<PointerInputAction>) -> Result<(), &'static str> {
    let (verb, value) = token.split_once(':').ok_or("unsupported_token")?;
    let press = |buttons| {
        let position = parse_position(value)?;
        Ok(PointerInputAction::Press { position, buttons })
    };
    let action = match verb {
        "move" => PointerInputAction::Move(parse_position(value)?),
        "click" => PointerInputAction::Click(parse_position(value)?),
        "press" => press(1)?,
        "right-press" => press(2)?,
        "release" => PointerInputAction::Release(parse_position(value)?),
        "right-click" => {
            actions.push(press(2)?);
            PointerInputAction::Release(parse_position(value)?)
        }
        "scroll" => {
            let (delta, position) = value.split_once('@').ok_or("unsupported_token")?;
            let delta = delta.parse().ok().filter(|&delta: &i8| delta != 0);
            PointerInputAction::Scroll {
                delta: delta.ok_or("unsupported_token")?,
                position: parse_position(position)?,
            }
        }
        _ => return Err("unsupported_token"),
    };
    actions.push(action);
    Ok(())
}

fn parse_position(value: &str) -> Result<PointerPosition, &'static str> {
    if value == "center" {
        return Ok(PointerPosition::center());
    }
    let axis = |value: &str| value.parse::<u32>().map_err(|_| "invalid_coordinate");
    let (x, y) = value.split_once('x').ok_or("invalid_coordinate")?;
    let (x, y) = (axis(x)?, axis(y)?);
    let position = u16::try_from(x).ok().zip(u16::try_from(y).ok());
    position
        .and_then(|(x, y)| PointerPosition::new(x, y))
        .ok_or("coordinate_out_of_range")
}
