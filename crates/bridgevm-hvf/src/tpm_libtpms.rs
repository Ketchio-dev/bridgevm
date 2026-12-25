//! The TPM 2.0 behind the TIS: libtpms, called in this process.
//!
//! libtpms is one TPM per process, which is what a VMM process has. It keeps its
//! permanent state through the callbacks below (`tpm_state`), and makes a new
//! TPM only when they say that there is none.

use super::state::{StateDir, StateKey};
use super::{validate_packet, Tpm2Backend, TpmBackendError};
use std::ffi::{c_char, c_int, CStr, CString};
use std::mem::transmute;
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::ptr::null_mut;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, PoisonError};
use std::{fmt, io};

pub(super) const PERMANENT: &str = "permall";
const VOLATILE: &str = "volatilestate";

const TPM_SUCCESS: u32 = 0;
const TPM_FAIL: u32 = 9;
/// From the load callback: there is no such state.
const TPM_RETRY: u32 = 0x800;
const TPM_VERSION_2: c_int = 1;

const TPM2_CC_SHUTDOWN: [u8; 4] = [0, 0, 1, 0x45];
const SHUTDOWN_STATE: [u8; 12] = [0x80, 0x01, 0, 0, 0, 12, 0, 0, 1, 0x45, 0, 1];
const SHUTDOWN_CLEAR: [u8; 12] = [0x80, 0x01, 0, 0, 0, 12, 0, 0, 1, 0x45, 0, 0];

/// The running TPM's files. libtpms' callbacks take no context argument.
static STATE: Mutex<Option<StateDir>> = Mutex::new(None);
/// Whether libtpms may continue with a saved running state.
static RESUMING: AtomicBool = AtomicBool::new(false);

#[repr(C)]
struct Callbacks {
    size: c_int,
    nvram_init: Option<extern "C" fn() -> u32>,
    load: extern "C" fn(*mut *mut u8, *mut u32, u32, *const c_char) -> u32,
    store: extern "C" fn(*const u8, u32, u32, *const c_char) -> u32,
    delete: extern "C" fn(u32, *const c_char, u8) -> u32,
    io_init: Option<extern "C" fn() -> u32>,
    locality: Option<extern "C" fn(*mut u32, u32) -> u32>,
    physical_presence: Option<extern "C" fn(*mut u8, u32) -> u32>,
}

fn with_state<T>(name: *const c_char, use_it: impl FnOnce(&StateDir, &str) -> T) -> Option<T> {
    // SAFETY: libtpms passes one of its constant state names.
    let name = unsafe { CStr::from_ptr(name) }.to_str().ok()?;
    let state = STATE.lock().unwrap_or_else(PoisonError::into_inner);
    state.as_ref().map(|state| use_it(state, name))
}

fn result(done: Option<io::Result<()>>) -> u32 {
    match done {
        Some(Ok(())) => TPM_SUCCESS,
        Some(Err(error)) => {
            crate::host_log::err(format_args!("TPM: its state could not be saved: {error}"));
            TPM_FAIL
        }
        None => TPM_FAIL,
    }
}

extern "C" fn load(data: *mut *mut u8, length: *mut u32, _: u32, name: *const c_char) -> u32 {
    let load = |state: &StateDir, name: &str| {
        if name == VOLATILE && !RESUMING.load(Ordering::Relaxed) {
            return Ok(None);
        }
        state.load(name)
    };
    match with_state(name, load) {
        Some(Ok(Some(state))) => {
            // SAFETY: libtpms passes valid outputs and frees the buffer with free().
            unsafe {
                let copy = libc::malloc(state.len().max(1)).cast::<u8>();
                if copy.is_null() {
                    return TPM_FAIL;
                }
                copy.copy_from_nonoverlapping(state.as_ptr(), state.len());
                *data = copy;
                *length = state.len() as u32;
            }
            TPM_SUCCESS
        }
        Some(Ok(None)) => TPM_RETRY,
        Some(Err(error)) => {
            crate::host_log::err(format_args!("TPM: its state could not be read: {error}"));
            TPM_FAIL
        }
        None => TPM_FAIL,
    }
}

extern "C" fn store(data: *const u8, length: u32, _: u32, name: *const c_char) -> u32 {
    // SAFETY: libtpms passes `length` readable bytes.
    let bytes = unsafe { std::slice::from_raw_parts(data, length as usize) };
    result(with_state(name, |state, name| state.store(name, bytes)))
}

extern "C" fn delete(_: u32, name: *const c_char, _: u8) -> u32 {
    result(with_state(name, StateDir::remove))
}

/// The functions of libtpms 0.10 that BridgeVM calls.
struct Library {
    register_callbacks: unsafe extern "C" fn(*const Callbacks) -> u32,
    choose_version: unsafe extern "C" fn(c_int) -> u32,
    main_init: unsafe extern "C" fn() -> u32,
    terminate: unsafe extern "C" fn(),
    process: unsafe extern "C" fn(*mut *mut u8, *mut u32, *mut u32, *mut u8, u32) -> u32,
    store_volatile: unsafe extern "C" fn(*mut *mut u8, *mut u32) -> u32,
}

impl Library {
    /// The app's own copy; a development build uses Homebrew's.
    fn path() -> io::Result<PathBuf> {
        let exe = std::env::current_exe()?.canonicalize()?;
        let bundled = exe
            .ancestors()
            .find(|path| path.ends_with("Contents/Resources"))
            .and_then(Path::parent);
        Ok(match bundled {
            Some(contents) => contents.join("Frameworks/libtpms.0.dylib"),
            None => "/opt/homebrew/opt/libtpms/lib/libtpms.0.dylib".into(),
        })
    }

    #[allow(clippy::missing_transmute_annotations)] // the fields above name the types
    fn open() -> io::Result<Self> {
        let path = Self::path()?;
        let file = CString::new(path.as_os_str().as_bytes())?;
        // SAFETY: a valid path; the library stays loaded for the process's life.
        let library = unsafe { libc::dlopen(file.as_ptr(), libc::RTLD_NOW | libc::RTLD_LOCAL) };
        if library.is_null() {
            let path = path.display();
            return Err(io::Error::other(format!("could not load {path}")));
        }
        let symbol = |name: &CStr| {
            // SAFETY: a live handle and a valid name.
            let symbol = unsafe { libc::dlsym(library, name.as_ptr()) };
            (!symbol.is_null())
                .then_some(symbol)
                .ok_or_else(|| io::Error::other(format!("libtpms has no {name:?}")))
        };
        // SAFETY: the types are those of libtpms/tpm_library.h.
        unsafe {
            Ok(Self {
                register_callbacks: transmute(symbol(c"TPMLIB_RegisterCallbacks")?),
                choose_version: transmute(symbol(c"TPMLIB_ChooseTPMVersion")?),
                main_init: transmute(symbol(c"TPMLIB_MainInit")?),
                terminate: transmute(symbol(c"TPMLIB_Terminate")?),
                process: transmute(symbol(c"TPMLIB_Process")?),
                store_volatile: transmute(symbol(c"TPMLIB_VolatileAll_Store")?),
            })
        }
    }
}

/// This process's TPM.
pub struct LibTpms {
    library: Library,
    running: bool,
    /// The guest shut the TPM down, or a resume has not begun to use it: ending it
    /// now loses nothing.
    settled: bool,
}

impl fmt::Debug for LibTpms {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("LibTpms")
    }
}

fn check(what: &str, code: u32) -> Result<(), TpmBackendError> {
    if code == TPM_SUCCESS {
        return Ok(());
    }
    Err(TpmBackendError::Protocol(format!(
        "libtpms {what} failed ({code:#x})"
    )))
}

impl LibTpms {
    /// The TPM whose state is in `directory`, made there when it has none.
    ///
    /// `resuming` continues with the running state a suspend saved; that file
    /// stays until `drop_saved_volatile`, so a resume that is given up can be
    /// tried again. Otherwise the TPM starts as after a power cycle.
    pub fn start(
        directory: PathBuf,
        key: Option<StateKey>,
        resuming: bool,
    ) -> Result<Self, TpmBackendError> {
        let library = Library::open()?;
        let state = StateDir::open(directory, key)?;
        // A file that does not open ends here, before libtpms sees anything.
        let permanent = state.load(PERMANENT)?;
        // libtpms would give a running guest a new or a freshly started TPM.
        if resuming && (permanent.is_none() || state.load(VOLATILE)?.is_none()) {
            return Err(TpmBackendError::Protocol(
                "the suspended VM's TPM state is missing".into(),
            ));
        }
        *STATE.lock().unwrap_or_else(PoisonError::into_inner) = Some(state);
        let mut tpm = Self {
            library,
            running: false,
            settled: true,
        };
        let callbacks = Callbacks {
            size: size_of::<Callbacks>() as c_int,
            nvram_init: None,
            load,
            store,
            delete,
            io_init: None,
            locality: None,
            physical_presence: None,
        };
        // SAFETY: libtpms copies the callbacks, which are 'static functions.
        unsafe {
            check("setup", (tpm.library.register_callbacks)(&callbacks))?;
            check("setup", (tpm.library.choose_version)(TPM_VERSION_2))?;
        }
        if resuming {
            RESUMING.store(true, Ordering::Relaxed);
            tpm.power_on()?;
            // Until the resume is final, the saved state is the one to continue.
            tpm.settled = true;
        } else {
            tpm.reset()?;
        }
        Ok(tpm)
    }

    fn state<T>(use_it: impl FnOnce(&StateDir) -> io::Result<T>) -> io::Result<T> {
        let state = STATE.lock().unwrap_or_else(PoisonError::into_inner);
        use_it(state.as_ref().expect("a started TPM has its state"))
    }

    fn power_on(&mut self) -> Result<(), TpmBackendError> {
        // SAFETY: the callbacks are registered, and the TPM is off.
        check("start", unsafe { (self.library.main_init)() })?;
        self.running = true;
        self.settled = false;
        Ok(())
    }

    /// A TPM that loses power without TPM2_Shutdown counts it against the
    /// guest's failed unlock attempts, so one the guest left running is shut down.
    fn power_off(&mut self) {
        if self.running && !self.settled {
            let state = self.process(&SHUTDOWN_STATE);
            if !state.is_ok_and(|response| response[6..10] == [0; 4]) {
                let _ = self.process(&SHUTDOWN_CLEAR);
            }
        }
        if self.running {
            if let Err(error) = Self::state(|state| state.sync(PERMANENT)) {
                crate::host_log::err(format_args!(
                    "TPM: its state may not survive a power loss: {error}"
                ));
            }
        }
        self.running = false;
        // SAFETY: also right for a TPM that failed to start.
        unsafe { (self.library.terminate)() };
    }

    fn process(&mut self, command: &[u8]) -> Result<Vec<u8>, TpmBackendError> {
        let mut command = command.to_vec();
        let (mut response, mut length, mut capacity) = (null_mut(), 0, 0);
        // SAFETY: libtpms allocates the response with malloc, sets its length and
        // reads `command` only during the call.
        let (code, bytes) = unsafe {
            let code = (self.library.process)(
                &mut response,
                &mut length,
                &mut capacity,
                command.as_mut_ptr(),
                command.len() as u32,
            );
            let bytes = if response.is_null() {
                Vec::new()
            } else {
                std::slice::from_raw_parts(response, length as usize).to_vec()
            };
            libc::free(response.cast());
            (code, bytes)
        };
        check("command", code)?;
        validate_packet("response", &bytes)?;
        Ok(bytes)
    }
}

impl Tpm2Backend for LibTpms {
    fn execute(&mut self, locality: u8, command: &[u8]) -> Result<Vec<u8>, TpmBackendError> {
        if !self.running || locality != 0 {
            return Err(TpmBackendError::Protocol(format!(
                "no TPM at locality {locality}"
            )));
        }
        validate_packet("command", command)?;
        self.settled = command[6..10] == TPM2_CC_SHUTDOWN;
        self.process(command)
    }

    /// A power cycle: PCRs, sessions and platform authorization are cleared. A
    /// running state no resume used (a suspend that failed late or was thrown
    /// away) is ignored, and removed once the TPM has started.
    fn reset(&mut self) -> Result<(), TpmBackendError> {
        self.power_off();
        RESUMING.store(false, Ordering::Relaxed);
        self.power_on()?;
        Ok(Self::state(|state| state.remove(VOLATILE))?)
    }

    fn save_volatile(&mut self) -> Result<(), TpmBackendError> {
        let (mut data, mut length) = (null_mut(), 0);
        // SAFETY: libtpms allocates the state with malloc and sets its length.
        let saved = unsafe {
            check(
                "save",
                (self.library.store_volatile)(&mut data, &mut length),
            )?;
            let bytes = std::slice::from_raw_parts(data, length as usize);
            let saved = Self::state(|state| state.store(VOLATILE, bytes));
            libc::free(data.cast());
            saved
        };
        saved?;
        Ok(Self::state(|state| state.sync(VOLATILE))?)
    }

    fn drop_saved_volatile(&mut self) -> Result<(), TpmBackendError> {
        self.settled = false;
        Ok(Self::state(|state| state.remove(VOLATILE))?)
    }
}

impl Drop for LibTpms {
    fn drop(&mut self) {
        self.power_off();
        *STATE.lock().unwrap_or_else(PoisonError::into_inner) = None;
    }
}

#[cfg(test)]
#[path = "tpm_libtpms_tests.rs"]
mod tests;
