use super::*;
use crate::test_support::Fixture;
use std::os::unix::process::ExitStatusExt;
use std::process::Command;

/// Starts a script that writes `ready` once its traps are set.
fn start(fixture: &Fixture, body: &str) -> Child {
    let child = Command::new(fixture.script("child.sh", body))
        .arg(fixture.root.join("ready"))
        .spawn()
        .unwrap();
    fixture.wait_file("ready");
    child
}

#[test]
fn a_cancelled_wait_ends_the_child_with_term() {
    let child = Command::new("/bin/sleep").arg("20").spawn().unwrap();
    let mut child = OwnedChild::helper(child);
    let (status, stopped) = child.wait(&|| true).unwrap();
    assert!(stopped);
    assert_eq!(status.signal(), Some(libc::SIGTERM));
    assert_eq!(child.stop().unwrap(), status, "already reaped");
}

#[test]
fn an_ignored_term_is_followed_by_kill() {
    let fixture = Fixture::new();
    let body = "trap '' TERM; printf ready > \"$1\"; exec /bin/sleep 20";
    let mut child = OwnedChild::swtpm(start(&fixture, body));
    let start = Instant::now();
    assert_eq!(child.stop().unwrap().signal(), Some(libc::SIGKILL));
    assert!(start.elapsed() >= Duration::from_secs(2));
}

/// swtpm 0.10.1 forgets a TERM that arrives while it handles the helper's closed connection, and then
/// polls without end: it was killed after 2 s and never shut the TPM down.
#[test]
fn swtpm_that_forgets_a_term_gets_another_and_ends_by_itself() {
    let fixture = Fixture::new();
    let body =
        "trap 'trap \"exit 0\" TERM' TERM; printf ready > \"$1\"; while :; do sleep 0.05; done";
    let mut child = OwnedChild::swtpm(start(&fixture, body));
    assert_eq!(child.stop().unwrap().code(), Some(0));
}

#[test]
fn the_helper_gets_time_to_save_its_media_before_kill() {
    let fixture = Fixture::new();
    // Like the probe on TERM: finish the stop (here 3 s of persistence), then exit normally.
    let body = "trap 'sleep 3; exit 0' TERM; printf ready > \"$1\"; while :; do sleep 0.05; done";
    let mut child = OwnedChild::helper(start(&fixture, body));
    assert_eq!(child.stop().unwrap().code(), Some(0), "it was killed");
}
