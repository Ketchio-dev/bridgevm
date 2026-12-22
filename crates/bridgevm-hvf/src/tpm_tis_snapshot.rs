//! Suspend save and restore of the TIS frontend.
//!
//! This covers the locality registers and the FIFO, including a half-written
//! command or a response the guest has not finished reading. The TPM's own
//! state belongs to the backend; see `Tpm2Backend::save_volatile`.

use super::*;

const NO_LOCALITY: u8 = 0xff;

impl TpmTis {
    /// Have the backend persist its volatile state for the next process.
    pub fn save_volatile(&mut self) -> Result<(), TpmBackendError> {
        self.backend.save_volatile()
    }

    /// Before a resumed guest's first instruction; see `Tpm2Backend`.
    pub fn drop_saved_volatile(&mut self) -> Result<(), TpmBackendError> {
        self.backend.drop_saved_volatile()
    }

    pub fn snapshot_state(&self) -> Vec<u8> {
        let Self {
            backend: _,
            localities,
            active_locality,
            buffer,
            rw_offset,
            stats: _,
        } = self;
        let mut out = crate::checkpoint::StateWriter::new();
        out.write_u32(1);
        for locality in localities {
            let Locality {
                access,
                status,
                state,
                int_enable,
                int_status,
            } = *locality;
            out.write_u8(access);
            out.write_u8(status);
            out.write_u8(match state {
                TisState::Idle => 0,
                TisState::Ready => 1,
                TisState::Reception => 2,
                TisState::Completion => 3,
            });
            out.write_u32(int_enable);
            out.write_u32(int_status);
        }
        out.write_u8(active_locality.unwrap_or(NO_LOCALITY));
        out.write_blob(buffer);
        out.write_u32(*rw_offset as u32);
        out.into_inner()
    }

    /// Restore the frontend only; nothing is sent to the backend.
    pub fn restore_state(&mut self, data: &[u8]) {
        let mut input = crate::checkpoint::StateReader::new(data);
        assert_eq!(input.read_u32(), 1, "unsupported TPM TIS snapshot version");
        for locality in &mut self.localities {
            *locality = Locality {
                access: input.read_u8(),
                status: input.read_u8(),
                state: match input.read_u8() {
                    0 => TisState::Idle,
                    1 => TisState::Ready,
                    2 => TisState::Reception,
                    3 => TisState::Completion,
                    other => panic!("invalid TPM TIS state {other}"),
                },
                int_enable: input.read_u32(),
                int_status: input.read_u32(),
            };
        }
        self.active_locality = match input.read_u8() {
            NO_LOCALITY => None,
            locality => Some(locality),
        };
        self.buffer = input.read_blob();
        self.rw_offset = input.read_u32() as usize;
        input.finish();
    }
}

#[cfg(all(test, unix))]
#[path = "tpm_tis_snapshot_tests.rs"]
mod tests;
