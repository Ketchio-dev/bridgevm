use super::label;
const ID: &str = "01234567-89AB-CDEF-0123-456789ABCDEF";

#[test]
fn input_receipt_labels_never_repeat_payloads() {
    for verb in ["TEXTINPUT", "KEYINPUT", "POINTERINPUT"] {
        for payload in ["cHJpdmF0ZQ==", "malformed-private", "", "line\nbreak"] {
            let command = format!("{verb} {ID} {payload}");
            assert_eq!(label(&command), format!("{verb} {ID}"));
        }
    }
}

#[test]
fn text_set_in_a_control_is_not_logged() {
    let target = format!("PING BVCONTROLS2 {ID} set 1 2 edit TmFtZQ== -");
    assert_eq!(label(&format!("{target} cHJpdmF0ZQ==")), target);
    let press = format!("PING BVCONTROLS2 {ID} press 1 2 button TmFtZQ== -");
    assert_eq!(label(&press), press);
}

#[test]
fn input_receipt_labels_are_idempotent() {
    let command = format!("TEXTINPUT {ID} cHJpdmF0ZQ==");
    assert_eq!(label(label(&command)), label(&command));
}

#[test]
fn malformed_input_identity_is_not_logged() {
    for command in [
        "POINTERINPUT",
        "POINTERINPUT bad secret",
        "TEXTINPUT",
        "KEYINPUT private",
        "TEXTINPUT invalid secret",
        "TEXTINPUT  secret",
        "KEYINPUT bad\tid secret",
    ] {
        assert_eq!(label(command), "INPUT <redacted>");
    }
}

#[test]
fn unrelated_command_labels_are_unchanged() {
    for command in ["PING", "INPUTCAPS id", "RUN YQ==", "CLIPGET"] {
        assert_eq!(label(command), command);
    }
}
