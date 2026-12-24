use super::*;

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
const SETTINGS: [(&str, &str, &[&str], &str); 7] = [
    ("set-network", "--network", &["on", "off"], "auto"),
    (
        "set-durable-disk-writes",
        "--durable-disk-writes",
        &["on", "off"],
        "true",
    ),
    ("set-auto-start", "--auto-start", &["on", "off"], "true"),
    (
        "set-hardware-cursor",
        "--hardware-cursor",
        &["on", "off"],
        "auto",
    ),
    ("set-retina", "--retina", &["on", "off"], "auto"),
    (
        "set-command-key",
        "--command-key",
        &["mac", "windows"],
        "Mac",
    ),
    (
        "set-resolution",
        "--resolution",
        &["auto", "1024x768", "1920x1200", "2560x1600"],
        "1600x900",
    ),
];
const CREATE: [&str; 3] = ["create-windows", "--iso", "/owned media/Windows 11.iso"];

fn forwarded(arguments: &[&str]) -> std::result::Result<Vec<OsString>, clap::Error> {
    let cli = Cli::try_parse_from([&["bridgevm", "app"], arguments].concat())?;
    let Command::App(args) = cli.command else {
        panic!("expected native app command")
    };
    Ok(native_arguments(args))
}

fn assert_forwarded(arguments: &[&str], native: &[&str]) {
    let native = [&["--cli"], native].concat();
    assert_eq!(forwarded(arguments).unwrap(), native, "{arguments:?}");
}

fn refusal(arguments: &[&str]) -> String {
    match forwarded(arguments) {
        Ok(native) => panic!("{arguments:?} was accepted and forwarded as {native:?}"),
        Err(error) => {
            assert_eq!(error.exit_code(), 2, "{arguments:?}: {error}");
            error.to_string()
        }
    }
}

#[test]
fn each_command_forwards_one_exact_id_and_the_namespace_options() {
    let options = ["--library", "/owned library/with 'quotes'", "--json"];
    assert_forwarded(&["list"], &["list"]);
    for verb in ID_VERBS {
        let command = [verb, "개발-vm"];
        assert_forwarded(&command, &command);
        assert_forwarded(&[verb, "--", "개발-vm"], &command);
        let native = [&command[..], &options].concat();
        assert_forwarded(&[&command[..], &options].concat(), &native);
        assert_forwarded(&[&options[..], &command].concat(), &native);
        refusal(&[verb]);
        refusal(&[verb, "vm", "other"]);
    }
    let export = ["snapshot-export", "개발-vm", "/external/current.snapshot"];
    assert_forwarded(
        &[&options[..], &export].concat(),
        &[&export[..], &options].concat(),
    );
}

#[test]
fn each_setting_takes_one_explicit_choice_for_one_vm() {
    for (verb, flag, choices, wrong) in SETTINGS {
        for choice in choices {
            let command = [verb, "개발-vm", flag, choice, "--library", "/VMs", "--json"];
            assert_forwarded(&command, &command);
        }
        for flags in [
            &[][..],
            &[flag, wrong],
            &[flag, choices[0], flag, choices[1]],
            &[flag, choices[0], "--cpus", "2"],
        ] {
            refusal(&[&[verb, "vm"], flags].concat());
        }
        refusal(&[verb, flag, choices[0], "--", "--help"]);
    }
    let resources = [
        "set-resources",
        "개발-vm",
        "--cpus",
        "3",
        "--memory-mib",
        "4096",
    ];
    assert_forwarded(&resources, &resources);
    refusal(&resources[..4]);
    refusal(&["set-resources", "vm", "--memory-mib", "4096"]);
}

#[test]
fn create_windows_forwards_the_whole_request() {
    let defaults = [
        "--disk-gib",
        "64",
        "--cpus",
        "4",
        "--resolution",
        "1440x900",
    ];
    // The app picks memory for this Mac; a fixed 6144 overrode it on 8 GiB Macs.
    assert_forwarded(
        &[&CREATE[..], &["개발 VM 'A'"]].concat(),
        &[&[CREATE[0], "개발 VM 'A'"], &CREATE[1..], &defaults].concat(),
    );
    let chosen = [
        "--disk-gib",
        "128",
        "--cpus",
        "6",
        "--resolution",
        "1920x1080",
        "--memory-mib",
        "8192",
        "--no-network",
        "--fetch-drivers",
    ];
    assert_forwarded(
        &[&CREATE[..], &["VM"], &chosen].concat(),
        &[&[CREATE[0], "VM"], &CREATE[1..], &chosen].concat(),
    );
    for wrong in [
        ["--disk-gib", "63"],
        ["--memory-mib", "1234"],
        ["--resolution", "800x600"],
        ["--resolution", "auto"],
    ] {
        refusal(&[&CREATE[..], &["VM"], &wrong].concat());
    }
}

#[test]
fn paths_are_absolute_and_never_climb() {
    for path in ["relative", "/tmp/../x"] {
        refusal(&["list", "--library", path]);
        refusal(&["create-windows", "VM", "--iso", path]);
        refusal(&["snapshot-export", "vm", path]);
    }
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
        &["list", "--library", "/A", "--library", "/B"],
    ] {
        assert!(refusal(args).contains("--library"), "{args:?}");
    }
    assert_forwarded(
        &[
            "--json",
            "pause",
            "--library=/A/--library=/B",
            "--json",
            "--",
            "resume",
        ],
        &["pause", "resume", "--library", "/A/--library=/B", "--json"],
    );
}

/// The app's CLI has no `--`, so it would read such an ID as an option.
#[test]
fn ids_and_names_that_look_like_options_are_refused() {
    let expected = "VM IDs and names starting with '-' are not accepted by the CLI";
    for value in ["--help", "-h", "--json", "-vm", "-"] {
        for verb in ID_VERBS {
            assert!(refusal(&[verb, "--", value]).contains(expected));
        }
        assert!(refusal(&["snapshot-export", "--", value, "/out"]).contains(expected));
        assert!(refusal(&[&CREATE[..], &["--", value]].concat()).contains(expected));
    }
}
