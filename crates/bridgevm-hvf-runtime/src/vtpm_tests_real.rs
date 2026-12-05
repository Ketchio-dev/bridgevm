//! Tests that need a real swtpm binary on the host.
//!
//! The ones that do not live in vtpm_tests.rs.

use super::super::*;
use super::{scratch_state, wait_for_state_file};
use std::path::PathBuf;

#[test]
fn a_real_swtpm_serves_sockets_and_dies_with_the_handle() {
    let swtpm = PathBuf::from("/opt/homebrew/bin/swtpm");
    if !swtpm.exists() {
        eprintln!("skipping: no swtpm on this host");
        return;
    }
    let state = scratch_state("real");
    let process = start_swtpm_controlled(
        &VtpmConfig {
            state_dir: state.clone(),
            swtpm_bin: swtpm,
            state_key: None,
        },
        &RuntimeControl::default(),
    )
    .expect("swtpm starts");
    assert!(process.data_socket().exists());
    assert!(process.control_socket().exists());
    let runtime_dir = process.data_socket().parent().unwrap().to_path_buf();
    drop(process);
    assert!(
        !runtime_dir.exists(),
        "drop must remove the socket directory"
    );
    let _ = std::fs::remove_dir_all(&state);
}

#[test]
fn a_binary_that_dies_just_after_binding_its_sockets_is_not_trusted() {
    // Reproduce swtpm binding both sockets and then exiting before readiness.
    let dir = std::env::temp_dir().join(format!("bv-vtpm-flashbin-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let script = dir.join("flash-swtpm.py");
    std::fs::write(
        &script,
        "#!/usr/bin/env python3\n\
         import socket, sys, time\n\
         paths = [arg.split('path=', 1)[1].split(',', 1)[0] for arg in sys.argv if 'path=' in arg]\n\
         assert len(paths) == 2 and len(set(paths)) == 2\n\
         listeners = []\n\
         for path in paths:\n\
         \x20 listener = socket.socket(socket.AF_UNIX); listener.bind(path); listener.listen(); listeners.append(listener)\n\
         open(__file__ + '.bound-two', 'x').close()\n\
         time.sleep(0.05)\n",
    )
    .unwrap();
    let mut permissions = std::fs::metadata(&script).unwrap().permissions();
    std::os::unix::fs::PermissionsExt::set_mode(&mut permissions, 0o755);
    std::fs::set_permissions(&script, permissions).unwrap();

    let state = scratch_state("flash");
    let outcome = start_swtpm_controlled(
        &VtpmConfig {
            state_dir: state.clone(),
            swtpm_bin: script,
            state_key: None,
        },
        &RuntimeControl::default(),
    );
    let bound_two = dir.join("flash-swtpm.py.bound-two").exists();
    let error = match outcome {
        Err(error) => error,
        Ok(_) => panic!("a process that exits right after binding must not be trusted"),
    };
    assert!(bound_two, "fixture did not bind two distinct sockets");
    assert!(
        error.to_string().contains("sockets"),
        "the error must name the socket wait: {error}"
    );
    let _ = std::fs::remove_dir_all(&dir);
    let _ = std::fs::remove_dir_all(&state);
}

#[test]
fn runtime_directory_names_cannot_collide_within_a_process() {
    // The name was pid plus subsec_nanos, which only distinguishes within one
    // second: 177,519 collisions in 200,000 draws. Two instances that collided
    // shared a runtime directory, so dropping either one deleted the other's
    // live sockets while it was still serving them. A rapid burst is exactly
    // the case that broke, so generate one rather than sampling slowly.
    let names: std::collections::HashSet<String> =
        (0..200_000).map(|_| unique_runtime_dir_name()).collect();
    assert_eq!(
        names.len(),
        200_000,
        "runtime directory names collided; two swtpm instances would share one"
    );

    // The sockets live inside this directory and a Unix socket path is capped
    // at 104 bytes. A nanosecond timestamp in the name reached 103 on a macOS
    // temp dir, which broke swtpm as soon as the counter needed two digits.
    let longest = std::env::temp_dir()
        .join(unique_runtime_dir_name())
        .join("control.sock");
    assert!(
        longest.as_os_str().len() < 104,
        "socket path {} is {} bytes; the Unix limit is 104",
        longest.display(),
        longest.as_os_str().len()
    );
}

#[test]
fn an_encrypted_state_dir_refuses_the_wrong_key() {
    let swtpm = PathBuf::from("/opt/homebrew/bin/swtpm");
    if !swtpm.exists() {
        eprintln!("skipping: no swtpm on this host");
        return;
    }
    let state = scratch_state("keyed");
    let key = vec![0x42u8; 32];
    // First run creates state under the key.
    let first = start_swtpm_controlled(
        &VtpmConfig {
            state_dir: state.clone(),
            swtpm_bin: swtpm.clone(),
            state_key: Some(key.clone()),
        },
        &RuntimeControl::default(),
    )
    .expect("keyed swtpm starts");
    let persisted = wait_for_state_file(&state.join("tpm2-00.permall"));
    drop(first);
    assert!(persisted, "keyed state must persist");
    // Same key: opens.
    let same = start_swtpm_controlled(
        &VtpmConfig {
            state_dir: state.clone(),
            swtpm_bin: swtpm.clone(),
            state_key: Some(key),
        },
        &RuntimeControl::default(),
    );
    assert!(same.is_ok(), "the right key must open the state");
    drop(same);
    // Wrong key: swtpm must fail, not serve sockets over unreadable state.
    // Dropping SIGKILLs swtpm, so confirm the encrypted state actually survived
    // before concluding anything from the refusal -- against an absent state
    // file any key "works", which would make this assertion vacuous.
    assert!(
        state.join("tpm2-00.permall").exists(),
        "the encrypted state must still exist for the wrong key to be refused"
    );
    let wrong = start_swtpm_controlled(
        &VtpmConfig {
            state_dir: state.clone(),
            swtpm_bin: swtpm,
            state_key: Some(vec![0x24u8; 32]),
        },
        &RuntimeControl::default(),
    );
    assert!(wrong.is_err(), "the wrong key must be refused");
    let _ = std::fs::remove_dir_all(&state);
}

/// A runner killed with SIGKILL (or crashing) never stops its swtpm. launchd adopts it and it
/// keeps the lock on the VM's vTPM state, so every later swtpm for that VM exited at once and
/// Windows could not start again until the Mac restarted.
#[test]
fn a_swtpm_left_by_a_killed_runner_does_not_block_the_next_start() {
    let swtpm = PathBuf::from("/opt/homebrew/bin/swtpm");
    if !swtpm.exists() {
        eprintln!("skipping: no swtpm on this host");
        return;
    }
    let state = scratch_state("leftover");
    std::fs::create_dir_all(&state).unwrap();
    let sockets = PathBuf::from(format!("/tmp/bv-left-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&sockets);
    std::fs::create_dir_all(&sockets).unwrap();
    // sh starts swtpm in the background and exits, so launchd adopts it, as after a killed runner.
    let script = format!(
        "'{}' socket --tpm2 --tpmstate dir='{}' --server type=unixio,path='{2}/d' \
         --ctrl type=unixio,path='{2}/c' --flags not-need-init,startup-clear \
         </dev/null >/dev/null 2>&1 & echo $!",
        swtpm.display(),
        state.display(),
        sockets.display()
    );
    let output = std::process::Command::new("/bin/sh")
        .args(["-c", &script])
        .output()
        .unwrap();
    let pid: libc::pid_t = String::from_utf8_lossy(&output.stdout)
        .trim()
        .parse()
        .unwrap();
    assert!(
        wait_for_state_file(&sockets.join("c")),
        "the leftover swtpm serves"
    );
    // Its control socket can appear before it locks the state; under load the next start
    // then found no holder and lost the lock race instead of meeting a leftover.
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
    while super::super::leftover::lock_holder(&state) != Some(pid)
        && std::time::Instant::now() < deadline
    {
        std::thread::sleep(std::time::Duration::from_millis(10));
    }
    assert_eq!(
        super::super::leftover::lock_holder(&state),
        Some(pid),
        "the leftover swtpm holds the state's lock"
    );

    let next = start_swtpm_controlled(
        &VtpmConfig {
            state_dir: state.clone(),
            swtpm_bin: swtpm,
            state_key: None,
        },
        &RuntimeControl::default(),
    );
    let leftover_alive = unsafe { libc::kill(pid, 0) } == 0;
    unsafe { libc::kill(pid, libc::SIGKILL) };
    let started = next.is_ok();
    drop(next);
    let _ = std::fs::remove_dir_all(&sockets);
    let _ = std::fs::remove_dir_all(&state);
    assert!(
        started,
        "the next start must not be blocked by the leftover"
    );
    assert!(!leftover_alive, "the leftover swtpm is stopped");
}

/// The leftover rule never touches a swtpm whose runner is alive: a second start for the same
/// state is refused and the first keeps serving.
#[test]
fn a_live_runners_swtpm_is_left_alone() {
    let swtpm = PathBuf::from("/opt/homebrew/bin/swtpm");
    if !swtpm.exists() {
        eprintln!("skipping: no swtpm on this host");
        return;
    }
    let state = scratch_state("live-holder");
    let config = VtpmConfig {
        state_dir: state.clone(),
        swtpm_bin: swtpm,
        state_key: None,
    };
    let mut first =
        start_swtpm_controlled(&config, &RuntimeControl::default()).expect("swtpm starts");
    let second = start_swtpm_controlled(&config, &RuntimeControl::default());
    let first_alive = super::super::controlled::require_live(
        &mut first,
        "the first swtpm",
        &RuntimeControl::default(),
    )
    .is_ok();
    drop(second);
    drop(first);
    let _ = std::fs::remove_dir_all(&state);
    assert!(first_alive, "a live runner's swtpm keeps serving");
}
