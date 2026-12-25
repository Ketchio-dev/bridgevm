//! libtpms itself, on the state swtpm 0.10.1 left behind.
//!
//! `tests/fixtures/swtpm-0.10.1-state` was written by the swtpm in the released
//! BridgeVM v0.1.2 app, under the test key: a new TPM, SHA-256 PCR 16 extended
//! once, then its running state saved as for a suspend. It belongs to no VM.

use super::*;
use std::fs;
use std::sync::MutexGuard;

const KEY: [u8; 32] = [7; 32];
const STARTUP_CLEAR: [u8; 12] = [0x80, 0x01, 0, 0, 0, 12, 0, 0, 1, 0x44, 0, 0];
/// TPM2_PCR_Read of SHA-256 PCR 16; the digest is the response's last 32 bytes.
const READ_PCR16: [u8; 20] = [
    0x80, 0x01, 0, 0, 0, 20, 0, 0, 1, 0x7e, 0, 0, 0, 1, 0, 0x0b, 3, 0, 0, 1,
];
/// What swtpm answered for PCR 16 and for the endorsement key, a P-256 key that
/// TPM2_CreatePrimary derives from the TPM's endorsement seed.
const SWTPM_PCR16: &str = "d342b8b5fddabfc1d94e5c8c53388211df379791089b772ec02a15d94adcc7f5";
const SWTPM_ENDORSEMENT_KEY: &str = "0023000b00030072000000060080004300100003001000\
    20ddb63e324752e2a1fdaa62fa0de4b5dafe5107eef9c5e7457b06ea28fb58cb65\
    0020c23177c950efc43b9093b6abc57f2abc385f04de74c95ba741d2eb08eb6780f6";

/// A private copy of the state. The process has one TPM, so tests take turns.
struct Fixture(PathBuf, #[allow(dead_code)] MutexGuard<'static, ()>);

impl Fixture {
    fn new(name: &str) -> Option<Self> {
        static ONE: Mutex<()> = Mutex::new(());
        let turn = ONE.lock().unwrap_or_else(PoisonError::into_inner);
        if !Library::path().unwrap().exists() {
            assert!(std::env::var_os("CI").is_none(), "CI has no libtpms");
            eprintln!("skipped: libtpms is not installed");
            return None;
        }
        let dir = std::env::temp_dir().join(format!("bv-tpm-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir(&dir).unwrap();
        let source = concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../tests/fixtures/swtpm-0.10.1-state"
        );
        for file in ["tpm2-00.permall", "tpm2-00.volatilestate"] {
            fs::copy(Path::new(source).join(file), dir.join(file)).unwrap();
        }
        Some(Self(dir, turn))
    }

    fn file(&self, name: &str) -> PathBuf {
        self.0.join(format!("tpm2-00.{name}"))
    }

    fn start(&self, key: [u8; 32], resuming: bool) -> Result<LibTpms, TpmBackendError> {
        LibTpms::start(
            self.0.clone(),
            Some(StateKey::read(&key[..]).unwrap()),
            resuming,
        )
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn run(tpm: &mut LibTpms, command: &[u8]) -> Vec<u8> {
    let response = tpm.execute(0, command).unwrap();
    assert_eq!(response[6..10], [0; 4], "{response:02x?}");
    response
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

fn pcr16(tpm: &mut LibTpms) -> String {
    let response = run(tpm, &READ_PCR16);
    hex(&response[response.len() - 32..])
}

/// A command authorized by an empty password.
fn authorized(code: u8, handle: u32, parameters: &[u8]) -> Vec<u8> {
    let mut command = vec![0x80, 0x02, 0, 0, 0, 27 + parameters.len() as u8, 0, 0, 1];
    command.push(code);
    command.extend_from_slice(&handle.to_be_bytes());
    command.extend_from_slice(&[0, 0, 0, 9, 0x40, 0, 0, 9, 0, 0, 0, 0, 0]);
    command.extend_from_slice(parameters);
    command
}

fn extend_pcr16(tpm: &mut LibTpms) {
    let mut digest = vec![0, 0, 0, 1, 0, 0x0b];
    digest.extend_from_slice(&[0x5a; 32]);
    run(tpm, &authorized(0x82, 16, &digest));
}

fn endorsement_key(tpm: &mut LibTpms) -> String {
    let template = [
        0, 0x23, 0, 0x0b, 0, 3, 0, 0x72, 0, 0, 0, 6, 0, 0x80, 0, 0x43, 0, 0x10, 0, 3, 0, 0x10, 0,
        0, 0, 0,
    ];
    let mut parameters = vec![0, 4, 0, 0, 0, 0, 0, template.len() as u8];
    parameters.extend_from_slice(&template);
    parameters.extend_from_slice(&[0; 6]);
    let response = run(tpm, &authorized(0x31, 0x4000_000b, &parameters));
    let length = usize::from(u16::from_be_bytes([response[18], response[19]]));
    hex(&response[20..20 + length])
}

#[test]
fn a_tpm_swtpm_made_resumes_resets_and_keeps_its_endorsement_key() {
    let Some(fixture) = Fixture::new("resume") else {
        return;
    };
    let volatile = fixture.file(VOLATILE);

    let mut tpm = fixture.start(KEY, true).unwrap();
    assert_eq!(pcr16(&mut tpm), SWTPM_PCR16);
    assert_eq!(endorsement_key(&mut tpm), SWTPM_ENDORSEMENT_KEY);
    assert!(volatile.exists(), "a resume given up can be tried again");
    tpm.drop_saved_volatile().unwrap();
    assert!(!volatile.exists());

    // A guest reset clears the PCRs and keeps the TPM.
    tpm.reset().unwrap();
    run(&mut tpm, &STARTUP_CLEAR);
    assert_eq!(pcr16(&mut tpm), "00".repeat(32));
    assert_eq!(endorsement_key(&mut tpm), SWTPM_ENDORSEMENT_KEY);

    // Suspended here and continued in the next process.
    extend_pcr16(&mut tpm);
    tpm.save_volatile().unwrap();
    drop(tpm);
    let mut tpm = fixture.start(KEY, true).unwrap();
    assert_eq!(pcr16(&mut tpm), SWTPM_PCR16);
    drop(tpm);

    // A start that does not resume drops the running state.
    let mut tpm = fixture.start(KEY, false).unwrap();
    assert!(!volatile.exists());
    run(&mut tpm, &STARTUP_CLEAR);
    assert_eq!(pcr16(&mut tpm), "00".repeat(32));
    assert_eq!(endorsement_key(&mut tpm), SWTPM_ENDORSEMENT_KEY);
}

#[test]
fn state_that_does_not_open_is_refused_and_left_as_it_was() {
    let Some(fixture) = Fixture::new("refused") else {
        return;
    };
    let permanent = fixture.file(PERMANENT);
    let original = fs::read(&permanent).unwrap();
    let refused = |key, bytes: &[u8]| {
        fs::write(&permanent, bytes).unwrap();
        assert!(fixture.start(key, false).is_err());
        assert_eq!(fs::read(&permanent).unwrap(), bytes);
        assert!(fixture.file(VOLATILE).exists());
    };
    refused([8; 32], &original);
    refused(KEY, &original[..original.len() - 1]);
    let mut damaged = original.clone();
    damaged[100] ^= 1;
    refused(KEY, &damaged);
    refused(KEY, &[]);

    fs::write(&permanent, &original).unwrap();
    let mut tpm = fixture.start(KEY, true).unwrap();
    assert_eq!(endorsement_key(&mut tpm), SWTPM_ENDORSEMENT_KEY);
}

#[test]
fn a_resume_without_the_whole_saved_tpm_is_refused_and_changes_nothing() {
    let Some(fixture) = Fixture::new("missing") else {
        return;
    };
    for missing in [VOLATILE, PERMANENT] {
        let other = if missing == VOLATILE {
            PERMANENT
        } else {
            VOLATILE
        };
        let saved = fs::read(fixture.file(missing)).unwrap();
        let kept = fs::read(fixture.file(other)).unwrap();
        fs::remove_file(fixture.file(missing)).unwrap();
        assert!(fixture.start(KEY, true).is_err());
        assert!(!fixture.file(missing).exists(), "a TPM was made");
        assert_eq!(fs::read(fixture.file(other)).unwrap(), kept);
        fs::write(fixture.file(missing), saved).unwrap();
    }
    // A resume given up before the guest ran leaves both files for the next try.
    let before = [PERMANENT, VOLATILE].map(|name| fs::read(fixture.file(name)).unwrap());
    drop(fixture.start(KEY, true).unwrap());
    let after = [PERMANENT, VOLATILE].map(|name| fs::read(fixture.file(name)).unwrap());
    assert!(before == after);
}

/// Without TPM2_Shutdown the next start counts a failed unlock attempt.
#[test]
fn a_tpm_that_ran_on_after_a_save_is_shut_down_when_it_ends() {
    let Some(fixture) = Fixture::new("ran-on") else {
        return;
    };
    let mut tpm = fixture.start(KEY, false).unwrap();
    run(&mut tpm, &STARTUP_CLEAR);
    tpm.save_volatile().unwrap();
    let running = fs::read(fixture.file(PERMANENT)).unwrap();
    drop(tpm);
    assert!(fs::read(fixture.file(PERMANENT)).unwrap() != running);
}

#[test]
fn state_libtpms_rejects_is_not_replaced_by_a_new_tpm() {
    let Some(fixture) = Fixture::new("rejected") else {
        return;
    };
    let permanent = fixture.file(PERMANENT);
    let key = Some(StateKey::read(&KEY[..]).unwrap());
    let state = StateDir::open(fixture.0.clone(), key).unwrap();
    state.store(PERMANENT, b"opens, but is not a TPM").unwrap();
    drop(state);
    let before = fs::read(&permanent).unwrap();
    for resuming in [false, true] {
        assert!(fixture.start(KEY, resuming).is_err());
        assert_eq!(fs::read(&permanent).unwrap(), before);
        assert!(fixture.file(VOLATILE).exists());
    }
}

#[test]
fn a_new_tpm_is_kept_encrypted_and_opens_again() {
    let Some(fixture) = Fixture::new("new") else {
        return;
    };
    fs::remove_file(fixture.file(PERMANENT)).unwrap();
    let mut tpm = fixture.start(KEY, false).unwrap();
    run(&mut tpm, &STARTUP_CLEAR);
    let made = endorsement_key(&mut tpm);
    assert_ne!(made, SWTPM_ENDORSEMENT_KEY);
    drop(tpm);
    assert!(fixture.start([8; 32], false).is_err());
    let mut tpm = fixture.start(KEY, false).unwrap();
    run(&mut tpm, &STARTUP_CLEAR);
    assert_eq!(endorsement_key(&mut tpm), made);
}
