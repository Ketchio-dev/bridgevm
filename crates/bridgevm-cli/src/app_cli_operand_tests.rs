use super::*;
use clap::error::ErrorKind;

const ID_VERBS: [&str; 15] = [
    "inspect",
    "settings",
    "readiness",
    "status",
    "start",
    "pause",
    "resume",
    "suspend",
    "stop",
    "install",
    "install-status",
    "install-cancel",
    "snapshot-list",
    "snapshot-create",
    "snapshot-restore",
];
const CREATE: [&str; 5] = ["bridgevm", "app", "create-windows", "--iso", "/abs.iso"];

fn forwarded(arguments: &[&str]) -> std::result::Result<Vec<OsString>, clap::Error> {
    let cli = Cli::try_parse_from(arguments)?;
    let Command::App(args) = cli.command else {
        panic!("expected native app command")
    };
    Ok(native_arguments(args))
}

fn assert_rejected(arguments: &[&str]) {
    let error = match forwarded(arguments) {
        Ok(native) => panic!("{arguments:?} was accepted and forwarded as {native:?}"),
        Err(error) => error,
    };
    let message = error.to_string();
    assert_eq!(error.kind(), ErrorKind::ValueValidation, "{message}");
    assert_eq!(error.exit_code(), 2, "{message}");
    let expected = "VM IDs and names starting with '-' are not accepted by the CLI";
    assert!(message.contains(expected), "{arguments:?}: {message}");
}

#[test]
fn a_second_library_across_the_verb_cannot_retarget_the_command() {
    for args in [
        &[
            "--library",
            "/A",
            "pause",
            "dev",
            "--library",
            "/B",
            "--json",
        ][..],
        &["--library=/A", "resume", "--library=/B", "dev"],
        &["--library=/A", "list", "--library", "/B"],
    ] {
        let error = forwarded(&[&["bridgevm", "app"][..], args].concat()).unwrap_err();
        assert_eq!(error.exit_code(), 2, "{args:?}: {error}");
        assert!(error.to_string().contains("--library"), "{args:?}: {error}");
    }
}

#[test]
fn option_like_path_text_and_a_verb_as_id_are_forwarded_unchanged() {
    let native = forwarded(&[
        "bridgevm",
        "app",
        "--json",
        "pause",
        "--library=/A/--library=/B",
        "--json",
        "--",
        "resume",
    ])
    .unwrap();
    assert_eq!(
        native,
        [
            "--cli",
            "pause",
            "resume",
            "--library",
            "/A/--library=/B",
            "--json"
        ]
        .map(OsString::from)
    );
}

#[test]
fn network_requires_an_explicit_choice_for_one_exact_id() {
    let verb = ["bridgevm", "app", "set-network"];
    for choice in ["on", "off"] {
        let args = [&verb[..], &["개발-vm", "--network", choice, "--json"]].concat();
        assert_eq!(
            forwarded(&args).unwrap(),
            [
                "--cli",
                "set-network",
                "개발-vm",
                "--network",
                choice,
                "--json"
            ]
            .map(OsString::from)
        );
    }
    assert_rejected(&[&verb[..], &["--network", "off", "--", "--help"]].concat());
    for flags in [
        vec![],
        vec!["--network", "auto"],
        vec!["--network", "off", "--network", "on"],
    ] {
        let args = [&verb[..], &["vm"], &flags].concat();
        assert_eq!(forwarded(&args).unwrap_err().exit_code(), 2);
    }
}

#[test]
fn durable_disk_writes_forwards_only_one_explicit_choice() {
    let verb = ["bridgevm", "app", "set-durable-disk-writes"];
    let flag = "--durable-disk-writes";
    for choice in ["on", "off"] {
        let options = ["개발-vm", flag, choice, "--library", "/VMs", "--json"];
        let args = [&verb[..], &options].concat();
        let expected = [&["--cli", verb[2]][..], &options].concat();
        assert_eq!(forwarded(&args).unwrap(), expected);
    }
    assert_rejected(&[&verb[..], &[flag, "on", "--", "--help"]].concat());
    for flags in [
        vec![],
        vec![flag, "true"],
        vec![flag, "off", flag, "on"],
        vec![flag, "on", "--network", "off"],
    ] {
        let args = [&verb[..], &["vm"], &flags].concat();
        assert_eq!(forwarded(&args).unwrap_err().exit_code(), 2);
    }
}

#[test]
fn auto_start_is_an_explicit_preference_not_a_start_request() {
    let verb = ["bridgevm", "app", "set-auto-start"];
    for choice in ["on", "off"] {
        let options = [
            "개발-vm",
            "--auto-start",
            choice,
            "--library",
            "/VMs",
            "--json",
        ];
        let args = [&verb[..], &options].concat();
        let expected = [&["--cli", "set-auto-start"][..], &options].concat();
        assert_eq!(forwarded(&args).unwrap(), expected);
    }
    assert_rejected(&[&verb[..], &["--auto-start", "on", "--", "--help"]].concat());
    for flags in [
        vec![],
        vec!["--auto-start", "true"],
        vec!["--auto-start", "off", "--auto-start=on"],
        vec!["--auto-start", "on", "--network", "off"],
    ] {
        let args = [&verb[..], &["vm"], &flags].concat();
        assert_eq!(forwarded(&args).unwrap_err().exit_code(), 2);
    }
}

#[test]
fn hardware_cursor_requires_one_toggle_and_forwards_only_the_requested_choice() {
    let verb = ["bridgevm", "app", "set-hardware-cursor"];
    let flag = "--hardware-cursor";
    for choice in ["on", "off"] {
        let options = ["개발-vm", flag, choice, "--library", "/VMs", "--json"];
        let args = [&verb[..], &options].concat();
        let expected = [&["--cli", "set-hardware-cursor"][..], &options].concat();
        assert_eq!(forwarded(&args).unwrap(), expected);
    }
    assert_rejected(&[&verb[..], &[flag, "on", "--", "--help"]].concat());
    for flags in [
        vec![],
        vec![flag, "auto"],
        vec![flag, "off", "--hardware-cursor=on"],
        vec![flag, "on", "--retina", "off"],
        vec![flag, "off", "--command-key", "mac"],
    ] {
        let args = [&verb[..], &["vm"], &flags].concat();
        assert_eq!(forwarded(&args).unwrap_err().exit_code(), 2);
    }
}

#[test]
fn retina_requires_one_explicit_toggle_for_one_vm() {
    let verb = ["bridgevm", "app", "set-retina"];
    for choice in ["on", "off"] {
        let options = ["개발-vm", "--retina", choice, "--library", "/VMs", "--json"];
        let args = [&verb[..], &options].concat();
        let expected = [&["--cli", "set-retina"][..], &options].concat();
        assert_eq!(forwarded(&args).unwrap(), expected);
    }
    assert_rejected(&[&verb[..], &["--retina", "on", "--", "--help"]].concat());
    for flags in [
        vec![],
        vec!["--retina", "auto"],
        vec!["--retina", "off", "--retina=on"],
        vec!["--retina", "on", "--auto-start", "on"],
        vec!["--retina", "off", "--resolution", "auto"],
    ] {
        let args = [&verb[..], &["vm"], &flags].concat();
        assert_eq!(forwarded(&args).unwrap_err().exit_code(), 2);
    }
}

#[test]
fn resolution_forwards_only_an_explicit_startup_choice() {
    let verb = ["bridgevm", "app", "set-resolution"];
    for mode in [
        "auto",
        "1024x768",
        "1280x800",
        "1440x900",
        "1680x1050",
        "1920x1080",
        "1920x1200",
        "2560x1440",
        "2560x1600",
    ] {
        let options = ["개발-vm", "--resolution", mode, "--json"];
        let expected = [&["--cli", "set-resolution"][..], &options].concat();
        let args = [&verb[..], &options].concat();
        assert_eq!(forwarded(&args).unwrap(), expected);
    }
    assert_rejected(&[&verb[..], &["--resolution", "auto", "--", "--help"]].concat());
    let create = [&CREATE[..], &["vm", "--resolution", "auto"]].concat();
    assert_eq!(forwarded(&create).unwrap_err().exit_code(), 2);
    for flags in [
        vec![],
        vec!["--resolution", "1600x900"],
        vec!["--resolution", "auto", "--resolution=1280x800"],
        vec!["--resolution", "auto", "--auto-start", "off"],
    ] {
        let args = [&verb[..], &["vm"], &flags].concat();
        assert_eq!(forwarded(&args).unwrap_err().exit_code(), 2);
    }
}

#[test]
fn command_key_requires_one_explicit_mapping_for_one_vm() {
    let verb = ["bridgevm", "app", "set-command-key"];
    for mode in ["mac", "windows"] {
        let options = ["개발-vm", "--command-key", mode, "--json"];
        let args = [&verb[..], &options].concat();
        let expected = [&["--cli", "set-command-key"][..], &options].concat();
        assert_eq!(forwarded(&args).unwrap(), expected);
    }
    assert_rejected(&[&verb[..], &["--command-key", "mac", "--", "--help"]].concat());
    for flags in [
        vec![],
        vec!["--command-key", "Mac"],
        vec!["--command-key", "windows", "--command-key=mac"],
        vec!["--command-key", "mac", "--resolution", "auto"],
    ] {
        let args = [&verb[..], &["vm"], &flags].concat();
        assert_eq!(forwarded(&args).unwrap_err().exit_code(), 2);
    }
}

#[test]
fn resources_require_both_values_for_one_exact_id() {
    let verb = ["bridgevm", "app", "set-resources"];
    let values = ["--cpus", "3", "--memory-mib", "4096"];
    let args = [
        &verb[..],
        &["개발-vm"],
        &values,
        &["--library", "/VM library", "--json"],
    ]
    .concat();
    assert_eq!(
        forwarded(&args).unwrap(),
        [
            "--cli",
            "set-resources",
            "개발-vm",
            "--cpus",
            "3",
            "--memory-mib",
            "4096",
            "--library",
            "/VM library",
            "--json"
        ]
        .map(OsString::from)
    );
    assert_rejected(&[&verb[..], &values, &["--", "--help"]].concat());
    for incomplete in [&values[..2], &values[2..]] {
        assert_eq!(
            forwarded(&[&verb[..], &["vm"], incomplete].concat())
                .unwrap_err()
                .exit_code(),
            2
        );
    }
}

#[test]
fn stop_after_separator_rejects_help_instead_of_forwarding_it() {
    assert_rejected(&["bridgevm", "app", "stop", "--", "--help"]);
}

#[test]
fn every_forwarded_id_and_name_rejects_dash_leading_values() {
    for value in ["--help", "-h", "--json", "-vm", "-"] {
        for verb in ID_VERBS {
            assert_rejected(&["bridgevm", "app", verb, "--", value]);
        }
        let output = "/external/current.snapshot";
        assert_rejected(&["bridgevm", "app", "snapshot-export", "--", value, output]);
        assert_rejected(&[&CREATE[..], &["--", value]].concat());
    }
}

#[test]
fn valid_ids_and_names_forward_unchanged_with_or_without_separator() {
    for verb in ID_VERBS {
        let expected = ["--cli", verb, "개발-vm"].map(OsString::from);
        for arguments in [[verb, "개발-vm"].as_slice(), &[verb, "--", "개발-vm"]] {
            let arguments = [&["bridgevm", "app"][..], arguments].concat();
            assert_eq!(forwarded(&arguments).unwrap(), expected);
        }
    }
    let native = forwarded(&[&CREATE[..], &["create-windows"]].concat()).unwrap();
    let expected = ["--cli", "create-windows", "create-windows", "--iso"];
    assert_eq!(native[..4], expected.map(OsString::from));
}
