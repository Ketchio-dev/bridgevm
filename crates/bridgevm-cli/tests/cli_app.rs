//! The built `bridgevm` binary, run as a user runs it.
use std::io::Write;
use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;
use std::process::{Command, Output, Stdio};

struct Fixture(PathBuf);

impl Fixture {
    fn new(name: &str) -> Self {
        let root = std::env::temp_dir().join(format!("bridgevm-cli-{name}-{}", std::process::id()));
        std::fs::create_dir_all(&root).unwrap();
        Self(root)
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn invoke(args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_bridgevm"))
        .args(args)
        .output()
        .unwrap()
}

#[test]
fn help_describes_the_commands_without_looking_for_the_app() {
    for (args, expected) in [
        (&["--help"][..], &["app", "hvf"][..]),
        (
            &["app", "--help"],
            &["--library", "--json", "  start ", "needs the app open"],
        ),
        (
            &["hvf", "--help"],
            &["virtio-gpu-trace-report", "virtio-gpu-3d-host-preflight"],
        ),
    ] {
        let output = invoke(args);
        assert_eq!(output.status.code(), Some(0));
        let help = String::from_utf8(output.stdout).unwrap();
        for text in expected {
            assert!(help.contains(text), "{args:?}: {text}");
        }
    }
}

#[test]
fn wrong_arguments_exit_2_with_nothing_on_stdout() {
    for args in [
        &["app"][..],
        &["app", "unsupported", "vm"],
        &["app", "list", "--store", "/s"],
        &["app", "status", "vm", "--json", "--json"],
    ] {
        let output = invoke(args);
        assert_eq!(output.status.code(), Some(2), "{args:?}");
        assert!(output.stdout.is_empty() && !output.stderr.is_empty());
    }
}

/// The app's CLI replaces this process: same PID, streams, exact arguments and exit status.
#[cfg(target_os = "macos")]
#[test]
fn the_paired_app_takes_over_the_process() {
    let fixture = Fixture::new("paired");
    let contents = fixture.0.join("Owned Fixture.app/Contents");
    let cli = contents.join("Resources/target/release/bridgevm");
    let helper = contents.join("MacOS/BridgeVMControl");
    std::fs::create_dir_all(cli.parent().unwrap()).unwrap();
    std::fs::create_dir_all(helper.parent().unwrap()).unwrap();
    std::fs::copy(env!("CARGO_BIN_EXE_bridgevm"), &cli).unwrap();
    let script = "#!/bin/sh\n# bridgevm-native-cli-v1\nprintf 'pid=%s\\n' \"$$\"\nprintf 'arg=<%s>\\n' \"$@\"\nIFS= read -r line\nprintf 'stdin=<%s>\\n' \"$line\"\nprintf 'fixture-stderr\\n' >&2\nexit 23\n";
    std::fs::write(&helper, script).unwrap();
    std::fs::set_permissions(&helper, std::fs::Permissions::from_mode(0o755)).unwrap();
    let mut child = Command::new(&cli)
        .args([
            "app",
            "stop",
            "개발-vm",
            "--library",
            "/library with 'quotes'",
            "--json",
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let pid = child.id();
    child
        .stdin
        .take()
        .unwrap()
        .write_all(b"owned stdin\n")
        .unwrap();
    let output = child.wait_with_output().unwrap();
    assert_eq!(output.status.code(), Some(23));
    assert_eq!(
        String::from_utf8(output.stderr).unwrap(),
        "fixture-stderr\n"
    );
    assert_eq!(
        String::from_utf8(output.stdout).unwrap(),
        format!("pid={pid}\narg=<--cli>\narg=<stop>\narg=<개발-vm>\narg=<--library>\narg=</library with 'quotes'>\narg=<--json>\nstdin=<owned stdin>\n")
    );
}
