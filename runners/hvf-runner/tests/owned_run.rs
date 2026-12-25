//! The runner as the app starts it, with a shell script for the VMM helper.
use std::io::{Read, Write};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

struct Run {
    root: PathBuf,
    runner: Child,
}

fn command(root: &Path) -> Command {
    let mut command = Command::new(env!("CARGO_BIN_EXE_hvf-runner"));
    command.arg("--launch-spec").arg(root.join("launch.json"));
    command
}

impl Run {
    /// `$1` in the helper's script is the fixture's folder.
    fn start(name: &str, helper: &str) -> Self {
        let root = std::env::temp_dir().join(format!("bv-run-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(root.join("evidence")).unwrap();
        for file in ["disk.raw", "vars.fd", "evidence/input.ctl"] {
            std::fs::write(root.join(file), b"").unwrap();
        }
        let manifest = format!(
            r#"{{"disk":"{0}/disk.raw","uefi_vars":"{0}/vars.fd","ram_mib":1024,"vcpus":1}}"#,
            root.display()
        );
        std::fs::write(root.join("launch.json"), manifest).unwrap();
        let script = root.join("helper.sh");
        let body = format!("#!/bin/sh\nset -- '{}'\n{helper}\n", root.display());
        std::fs::write(&script, body).unwrap();
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755)).unwrap();
        let runner = command(&root)
            .arg("--helper")
            .arg(&script)
            .arg("--helper-evidence-dir")
            .arg(root.join("evidence"))
            .arg("--owned-runtime-stdio")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        Self { root, runner }
    }

    fn wait_for(&self, file: &str, text: &str) {
        let deadline = Instant::now() + Duration::from_secs(10);
        while std::fs::read_to_string(self.root.join(file))
            .ok()
            .as_deref()
            != Some(text)
        {
            assert!(Instant::now() < deadline, "no {text:?} in {file}");
            std::thread::sleep(Duration::from_millis(5));
        }
    }

    /// The names of the events, with the failure of `complete`, which is the runner's too.
    fn finish(mut self) -> Vec<String> {
        let mut output = String::new();
        let mut stdout = self.runner.stdout.take().unwrap();
        stdout.read_to_string(&mut output).unwrap();
        let failed = !output.contains(r#"{"failure":null}"#);
        assert_eq!(self.runner.wait().unwrap().success(), !failed);
        let checked = command(&self.root).output().unwrap();
        assert!(checked.status.success(), "the media is free again");
        std::fs::remove_dir_all(&self.root).unwrap();
        let name = |line: &str| {
            let event: serde_json::Value = serde_json::from_str(line).unwrap();
            let (name, fields) = event.as_object().unwrap().iter().next().unwrap();
            match fields.get("failure") {
                Some(failure) => format!("{name} {failure}"),
                None => name.clone(),
            }
        };
        output.lines().map(name).collect()
    }
}

const ONE_HELPER: [&str; 4] = ["ready", "helperStarted", "helperReaped", "complete null"];

#[test]
fn a_stop_ends_the_helper_and_frees_the_media() {
    let mut run = Run::start(
        "stop",
        "trap 'exit 0' TERM; echo up > \"$1/up\"; while :; do sleep 0.05; done",
    );
    run.wait_for("up", "up\n");
    let held = command(&run.root).output().unwrap();
    assert!(String::from_utf8_lossy(&held.stderr).contains("already open for writing"));
    let mut stdin = run.runner.stdin.take().unwrap();
    stdin.write_all(b"stop\n").unwrap();
    assert_eq!(run.finish(), ONE_HELPER);
}

#[test]
fn when_the_app_is_gone_windows_shuts_itself_down() {
    let mut run = Run::start(
        "gone",
        "trap 'echo term > \"$1/term\"; exit 1' TERM; echo up > \"$1/up\"
         until grep -q POWERBUTTON \"$1/evidence/input.ctl\"; do sleep 0.05; done; sleep 0.3",
    );
    run.wait_for("up", "up\n");
    // All of its pipes to the app close.
    drop((run.runner.stdin.take(), run.runner.stderr.take()));
    run.wait_for("evidence/input.ctl", "RESUME\nPOWERBUTTON\n");
    assert!(!run.root.join("term").exists());
    assert_eq!(run.finish(), ONE_HELPER);
}

#[test]
fn a_guest_restart_gets_a_new_helper_and_a_crash_is_reported() {
    let run = Run::start(
        "crash",
        "[ $BRIDGEVM_RESET_GENERATION = 1 ] || exit 42; exit 7",
    );
    let mut expected = ONE_HELPER[..3].to_vec();
    expected.extend(["helperStarted", "helperReaped", "complete \"helperFailed\""]);
    assert_eq!(run.finish(), expected);
}
