//! The swtpm lifecycle, with the host's real swtpm where there is one.
use super::*;
use crate::test_support::Fixture;
use bridgevm_hvf::tpm_tis::{SwtpmUnixBackend, Tpm2Backend};

const KEY: [u8; 32] = [0x42; 32];

fn start(fixture: &Fixture, swtpm: &str, key: [u8; 32]) -> Result<SwtpmProcess, RuntimeError> {
    let config = VtpmConfig {
        state_dir: fixture.root.join("state"),
        swtpm_bin: swtpm.into(),
        state_key: key,
    };
    start_swtpm(&config, &|| false)
}

fn real_swtpm() -> Option<&'static str> {
    let path = "/opt/homebrew/bin/swtpm";
    let found = Path::new(path).exists();
    if !found {
        eprintln!("skipping: no swtpm on this host");
    }
    found.then_some(path)
}

#[test]
fn a_swtpm_that_cannot_run_is_reported_at_once() {
    let fixture = Fixture::new();
    let error = start(&fixture, "/nonexistent/swtpm", KEY).err().unwrap();
    assert!(error.to_string().contains("spawn swtpm"), "{error}");
    // Exits before it reads the key, or after.
    let began = Instant::now();
    assert!(start(&fixture, "/usr/bin/false", KEY).is_err());
    assert!(began.elapsed() < Duration::from_secs(4), "{began:?}");
}

#[test]
fn an_encrypted_state_opens_only_with_its_key() {
    let Some(swtpm) = real_swtpm() else { return };
    let fixture = Fixture::new();
    let first = start(&fixture, swtpm, KEY).expect("swtpm starts");
    let sockets = first.data_socket.parent().unwrap().to_path_buf();
    // swtpm writes its state a little after it answers.
    fixture.wait_file("state/tpm2-00.permall");
    drop(first);
    assert!(!sockets.exists(), "the socket directory goes with it");
    assert!(start(&fixture, swtpm, KEY).is_ok());
    assert!(start(&fixture, swtpm, [0x24; 32]).is_err());
}

/// A runner killed with SIGKILL (or crashing) never stops its swtpm. launchd adopts it and it
/// keeps the lock on the VM's vTPM state, so every later swtpm for that VM exited at once and
/// Windows could not start again until the Mac restarted.
#[test]
fn a_swtpm_left_by_a_killed_runner_does_not_block_the_next_start() {
    let Some(swtpm) = real_swtpm() else { return };
    let fixture = Fixture::new();
    let state = fixture.root.join("state");
    std::fs::create_dir(&state).unwrap();
    // sh starts swtpm in the background and exits, so launchd adopts it, as after a killed runner.
    let script = format!(
        "cd '{}'; '{swtpm}' socket --tpm2 --tpmstate dir=state --server type=unixio,path=d \
         --ctrl type=unixio,path=c --flags not-need-init,startup-clear </dev/null >/dev/null 2>&1 & echo $!",
        fixture.root.display()
    );
    let output = Command::new("/bin/sh")
        .args(["-c", &script])
        .output()
        .unwrap();
    let pid = String::from_utf8_lossy(&output.stdout);
    let pid: libc::pid_t = pid.trim().parse().unwrap();
    let deadline = Instant::now() + Duration::from_secs(5);
    while leftover::lock_holder(&state) != Some(pid) {
        assert!(Instant::now() < deadline, "the leftover locks the state");
        std::thread::sleep(Duration::from_millis(10));
    }
    let next = start(&fixture, swtpm, KEY);
    // SAFETY: signal 0 only asks whether the process exists.
    let leftover_alive = unsafe { libc::kill(pid, 0) } == 0;
    // Its state is not encrypted, so only the lock matters here.
    assert!(!leftover_alive, "the leftover swtpm is stopped");
    assert_ne!(leftover::lock_holder(&state), Some(pid));
    drop(next);
}

/// The leftover rule never touches a swtpm whose runner is alive: a second start for the same
/// state is refused and the first keeps serving.
#[test]
fn a_live_runners_swtpm_is_left_alone() {
    let Some(swtpm) = real_swtpm() else { return };
    let fixture = Fixture::new();
    let mut first = start(&fixture, swtpm, KEY).expect("swtpm starts");
    assert!(start(&fixture, swtpm, KEY).is_err());
    assert!(first.child.child.try_wait().unwrap().is_none());
}

const STARTUP_CLEAR: [u8; 12] = [0x80, 0x01, 0, 0, 0, 12, 0, 0, 0x01, 0x44, 0, 0];
/// TPM2_PCR_Read of PCR 0 in the SHA-256 bank.
const PCR_READ_0: [u8; 20] = [
    0x80, 0x01, 0, 0, 0, 20, 0, 0, 0x01, 0x7e, 0, 0, 0, 1, 0x00, 0x0b, 3, 1, 0, 0,
];

/// TPM2_PCR_Extend of PCR 0 with one SHA-256 digest, authorized by an empty
/// password session, as firmware measurements are.
fn pcr_extend_0() -> Vec<u8> {
    let mut command = vec![
        0x80, 0x02, 0, 0, 0, 65, 0, 0, 0x01, 0x82, 0, 0, 0, 0, 0, 0, 0, 9,
    ];
    command.extend_from_slice(&[0x40, 0, 0, 0x09, 0, 0, 0, 0, 0]);
    command.extend_from_slice(&[0, 0, 0, 1, 0x00, 0x0b]);
    command.extend_from_slice(&[0x11; 32]);
    command
}

fn response_code(backend: &mut SwtpmUnixBackend, command: &[u8]) -> (u32, Vec<u8>) {
    let response = backend.execute(0, command).expect("swtpm answers");
    let code = u32::from_be_bytes(response[6..10].try_into().unwrap());
    (code, response)
}

fn pcr0(backend: &mut SwtpmUnixBackend) -> Vec<u8> {
    let (code, response) = response_code(backend, &PCR_READ_0);
    assert_eq!(code, 0, "PCR_Read");
    // Header, update counter, selection, digest count, digest size.
    response[30..62].to_vec()
}

/// Two helper generations against the run's one swtpm, connected as the probe does at boot.
#[test]
fn a_new_helper_generation_boots_from_cleared_pcrs() {
    let Some(swtpm) = real_swtpm() else { return };
    let fixture = Fixture::new();
    let process = start(&fixture, swtpm, KEY).expect("swtpm starts");
    let boot = || {
        SwtpmUnixBackend::connect_for_boot(&process.data_socket, Some(&process.control_socket))
            .expect("a generation connects")
    };

    // Generation 1: firmware's Startup(CLEAR), then one measurement.
    let mut first = boot();
    let (startup, _) = response_code(&mut first, &STARTUP_CLEAR);
    assert!(matches!(startup, 0 | 0x100), "Startup(CLEAR) {startup:#x}");
    assert_eq!(
        response_code(&mut first, &pcr_extend_0()).0,
        0,
        "PCR_Extend"
    );
    assert_ne!(pcr0(&mut first), [0; 32]);
    drop(first);

    // Generation 2, as after a guest reset: a new helper, the same swtpm.
    let mut second = boot();
    let (startup, _) = response_code(&mut second, &STARTUP_CLEAR);
    assert_eq!(
        pcr0(&mut second),
        [0; 32],
        "generation 2 inherited generation 1's PCR 0; Startup(CLEAR) returned {startup:#x}"
    );
}
