use super::*;
use crate::owned_control::test_support::Fixture;
use std::os::unix::process::ExitStatusExt;
use std::process::{Command, Stdio};

#[test]
fn normal_exit_is_observed_and_repeated_shutdown_does_not_signal() {
    let child = Command::new("/bin/sh")
        .args(["-c", "exit 17"])
        .spawn()
        .unwrap();
    let mut child = OwnedChild::new(child, ChildRole::Helper);
    let exit = child.wait(&RuntimeControl::default()).unwrap();
    assert_eq!(exit.status.code(), Some(17));
    assert!(!exit.cancelled);
    assert_eq!(child.shutdown(&RuntimeControl::default()).code(), Some(17));
}

#[test]
fn cancellation_terminates_only_the_retained_child() {
    let child = Command::new("/bin/sleep").arg("20").spawn().unwrap();
    let mut child = OwnedChild::new(child, ChildRole::Helper);
    let start = Instant::now();
    let exit = child
        .wait(&RuntimeControl::new(&|| true, &|_| {
            panic!("unexpected uncertainty")
        }))
        .unwrap();
    assert!(exit.cancelled);
    assert_eq!(exit.status.signal(), Some(libc::SIGTERM));
    assert!(start.elapsed() < Duration::from_secs(2));
}

#[test]
fn ignored_term_escalates_after_two_seconds_and_reaps() {
    let fixture = Fixture::new();
    let script = fixture.script(
        "ignore.sh",
        "trap '' TERM; printf ready > \"$1\"; exec /bin/sleep 20",
    );
    let child = Command::new(script)
        .arg(fixture.root.join("ready"))
        .stdout(Stdio::null())
        .spawn()
        .unwrap();
    let mut child = OwnedChild::new(child, ChildRole::Swtpm);
    fixture.wait_file("ready");
    let start = Instant::now();
    let exit = child
        .wait(&RuntimeControl::new(&|| true, &|_| {
            panic!("unexpected uncertainty")
        }))
        .unwrap();
    assert_eq!(exit.status.signal(), Some(libc::SIGKILL));
    assert!(start.elapsed() >= Duration::from_secs(2));
    assert!(start.elapsed() < Duration::from_secs(4));
    assert!(child.try_wait().unwrap().is_some());
}

/// swtpm 0.10.1 forgets a TERM that arrives while it handles the helper's closed connection, and then
/// polls without end: it was killed after 2 s and never shut the TPM down.
#[test]
fn swtpm_that_forgets_a_term_gets_another_and_ends_by_itself() {
    let fixture = Fixture::new();
    let script = fixture.script(
        "forget.sh",
        "trap 'trap \"exit 0\" TERM' TERM; printf ready > \"$1\"; while :; do sleep 0.05; done",
    );
    let child = Command::new(script)
        .arg(fixture.root.join("ready"))
        .stdout(Stdio::null())
        .spawn()
        .unwrap();
    let mut child = OwnedChild::new(child, ChildRole::Swtpm);
    fixture.wait_file("ready");
    assert_eq!(child.shutdown(&RuntimeControl::default()).code(), Some(0));
}

#[test]
fn the_helper_gets_time_to_save_its_media_before_kill() {
    let fixture = Fixture::new();
    // Like the probe on TERM: finish the stop (here 3 s of persistence), then exit normally.
    let script = fixture.script(
        "persist.sh",
        "trap 'sleep 3; exit 0' TERM; printf ready > \"$1\"; while :; do sleep 0.05; done",
    );
    let child = Command::new(script)
        .arg(fixture.root.join("ready"))
        .stdout(Stdio::null())
        .spawn()
        .unwrap();
    let mut child = OwnedChild::new(child, ChildRole::Helper);
    fixture.wait_file("ready");
    let start = Instant::now();
    let exit = child
        .wait(&RuntimeControl::new(&|| true, &|_| {
            panic!("unexpected uncertainty")
        }))
        .unwrap();
    assert!(exit.cancelled);
    assert_eq!(
        exit.status.code(),
        Some(0),
        "the persisting helper was killed"
    );
    assert!(start.elapsed() >= Duration::from_secs(3));
}
