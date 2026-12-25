//! Suspend and resume of the TIS frontend.

use super::*;

const LOC1: u64 = LOCALITY_SIZE;
const STARTUP_CLEAR: [u8; 12] = [0x80, 0x01, 0, 0, 0, 12, 0, 0, 0x01, 0x44, 0, 0];
/// TPM2_PCR_Read of SHA-256 PCR 16; the digest is the response's last 32 bytes.
const READ_PCR16: [u8; 20] = [
    0x80, 0x01, 0, 0, 0, 20, 0, 0, 0x01, 0x7e, 0, 0, 0, 1, 0, 0x0b, 3, 0, 0, 1,
];

/// Answers every command with a success that carries the command back.
#[derive(Debug)]
struct Echo;

impl Tpm2Backend for Echo {
    fn execute(&mut self, _: u8, command: &[u8]) -> Result<Vec<u8>, TpmBackendError> {
        let mut response = vec![0x80, 0x01, 0, 0, 0, 10 + command.len() as u8, 0, 0, 0, 0];
        response.extend_from_slice(command);
        Ok(response)
    }
}

fn send(tis: &mut TpmTis, base: u64, command: &[u8]) {
    tis.mmio_write(base + REG_STS, 1, STS_COMMAND_READY as u64);
    for &byte in command {
        tis.mmio_write(base + REG_DATA_FIFO, 1, u64::from(byte));
    }
    tis.mmio_write(base + REG_STS, 1, STS_TPM_GO as u64);
}

fn receive(tis: &mut TpmTis, base: u64) -> Vec<u8> {
    let mut response = Vec::new();
    while tis.mmio_read(base + REG_STS, 1) as u8 & STS_DATA_AVAILABLE != 0 {
        response.push(tis.mmio_read(base + REG_DATA_FIFO, 1) as u8);
    }
    response
}

fn registers(tis: &mut TpmTis) -> Vec<u64> {
    (0..LOCALITY_COUNT as u64)
        .flat_map(|locality| {
            [REG_ACCESS, REG_STS, REG_INT_ENABLE, REG_INT_STATUS]
                .map(|register| locality * LOCALITY_SIZE + register)
        })
        .map(|offset| tis.mmio_read(offset, 4))
        .collect()
}

fn restored(tis: &TpmTis, backend: Box<dyn Tpm2Backend>) -> TpmTis {
    let mut fresh = TpmTis::new(backend);
    fresh.restore_state(&tis.snapshot_state());
    fresh
}

#[test]
fn a_restored_tis_continues_a_half_read_response_and_a_half_written_command() {
    let mut tis = TpmTis::new(Box::new(Echo));
    tis.mmio_write(LOC1 + REG_ACCESS, 1, ACCESS_REQUEST_USE as u64);
    tis.mmio_write(3 * LOCALITY_SIZE + REG_ACCESS, 1, ACCESS_REQUEST_USE as u64);
    tis.mmio_write(LOC1 + REG_INT_ENABLE, 4, 0x8000_0005);
    send(&mut tis, LOC1, &STARTUP_CLEAR);
    let first = tis.mmio_read(LOC1 + REG_DATA_FIFO, 4);
    assert_eq!(first, 0x0000_0180);

    let mut resumed = restored(&tis, Box::new(Echo));
    assert_eq!(registers(&mut resumed), registers(&mut tis));
    let rest = receive(&mut resumed, LOC1);
    assert_eq!(rest.len(), 10 + STARTUP_CLEAR.len() - 4);
    assert_eq!(rest, receive(&mut tis, LOC1));
    // A response retry rewinds to the start of the same response.
    resumed.mmio_write(LOC1 + REG_STS, 1, STS_RESPONSE_RETRY as u64);
    assert_eq!(resumed.mmio_read(LOC1 + REG_DATA_FIFO, 4), first);

    // Suspend again in the middle of writing the next command.
    resumed.mmio_write(LOC1 + REG_STS, 1, STS_COMMAND_READY as u64);
    for &byte in &READ_PCR16[..7] {
        resumed.mmio_write(LOC1 + REG_DATA_FIFO, 1, u64::from(byte));
    }
    let mut again = restored(&resumed, Box::new(Echo));
    assert_eq!(registers(&mut again), registers(&mut resumed));
    assert_ne!(again.mmio_read(LOC1 + REG_STS, 1) as u8 & STS_EXPECT, 0);
    for &byte in &READ_PCR16[7..] {
        again.mmio_write(LOC1 + REG_DATA_FIFO, 1, u64::from(byte));
    }
    again.mmio_write(LOC1 + REG_STS, 1, STS_TPM_GO as u64);
    assert_eq!(receive(&mut again, LOC1)[10..], READ_PCR16);
}

#[test]
fn a_backend_without_support_refuses_to_save_volatile_state() {
    TpmTis::new(Box::new(Echo))
        .save_volatile()
        .expect_err("the default backend method reports it is unsupported");
}
