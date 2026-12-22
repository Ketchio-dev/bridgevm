//! A disc inserted and taken out while the guest runs.

use super::super::*;
use super::helpers::*;
use crate::fwcfg::GuestMemoryMut;

struct Guest {
    ctrl: NvmeController,
    mem: FakeMem,
    submitted: u16,
}

impl Guest {
    fn send(&mut self, opcode: u8, command_id: u16, nsid: u32, cdw10: u32, cdw11: u32) {
        let sqe = encode_sqe(opcode, command_id, nsid, DATA_BASE, cdw10, cdw11, 0);
        let slot = u64::from(self.submitted % QDEPTH);
        assert!(self.mem.write_bytes(ASQ_BASE + slot * SQ_ENTRY_SIZE, &sqe));
        self.submitted += 1;
        let tail = self.submitted % QDEPTH;
        self.ctrl.mmio_write(REG_DOORBELL_BASE, 4, tail.into());
        self.ctrl.process(&mut self.mem);
        self.read_completions();
    }

    fn read_completions(&mut self) {
        let tail = self.ctrl.cqs[0].as_ref().unwrap().tail;
        self.ctrl.mmio_write(REG_DOORBELL_BASE + 4, 4, tail.into());
    }

    fn data(&self) -> Vec<u8> {
        self.mem.read_bytes(DATA_BASE, PAGE_SIZE).unwrap()
    }

    /// The change's completions, as the platform posts them.
    fn raise(&mut self) -> usize {
        let mut events = Vec::new();
        self.ctrl.raise_disc_event(&mut self.mem, &mut events);
        events.len()
    }

    fn active_namespaces(&mut self) -> Vec<u32> {
        self.send(
            ADMIN_OP_IDENTIFY,
            90,
            0,
            IDENTIFY_CNS_ACTIVE_NAMESPACE_LIST,
            0,
        );
        words(&self.data())
    }

    fn changed_namespaces(&mut self) -> Vec<u32> {
        let log = u32::from(LOG_PAGE_CHANGED_NAMESPACES) | (1023 << 16);
        self.send(ADMIN_OP_GET_LOG_PAGE, 91, u32::MAX, log, 0);
        words(&self.data())
    }
}

fn words(data: &[u8]) -> Vec<u32> {
    data.chunks_exact(4)
        .map(|word| u32::from_le_bytes(word.try_into().unwrap()))
        .take_while(|&word| word != 0)
        .collect()
}

#[test]
fn the_guest_hears_of_a_disc_reads_it_and_cannot_write_it() {
    let path = temp_path("disc");
    std::fs::write(&path, vec![0xabu8; 700_000]).unwrap();
    let (ctrl, mem) = enabled_controller();
    let mut guest = Guest {
        ctrl,
        mem,
        submitted: 0,
    };
    assert_eq!(guest.active_namespaces(), [NSID]);

    guest.send(
        ADMIN_OP_SET_FEATURES,
        1,
        0,
        FEATURE_ASYNC_EVENT_CONFIGURATION.into(),
        NAMESPACE_ATTRIBUTE_NOTICES,
    );
    guest.send(ADMIN_OP_ASYNC_EVENT_REQUEST, 0x77, 0, 0, 0);
    assert_eq!(guest.raise(), 0, "nothing changed yet");

    guest.ctrl.insert_disc(&path).unwrap();
    assert_eq!(guest.raise(), 1);
    assert_eq!(guest.raise(), 0, "one event until the guest reads the log");
    // The identify and feature commands completed before it.
    let event = read_completion(&guest.mem, ACQ_BASE, 2);
    assert_eq!(event[..4], 0x0004_0002u32.to_le_bytes());
    assert_eq!(event[12..14], 0x77u16.to_le_bytes());
    assert_eq!(guest.changed_namespaces(), [11]);
    assert!(guest.changed_namespaces().is_empty(), "reading clears it");
    assert_eq!(guest.active_namespaces(), [NSID, 11]);
    guest.send(ADMIN_OP_IDENTIFY, 2, 11, IDENTIFY_CNS_NAMESPACE, 0);
    assert_eq!(guest.data()[99], 1, "write protected");

    let write = SubmissionEntry {
        opcode: NVM_OP_WRITE,
        nsid: 11,
        prp1: DATA_BASE,
        ..Default::default()
    };
    let Guest { ctrl, mem, .. } = &mut guest;
    assert_eq!(ctrl.io_write(&write, mem), SC_WRITE_PROTECTED | SC_DNR);

    // The next disc is another namespace, and a bad path leaves this one in.
    assert!(guest
        .ctrl
        .insert_disc(&path.with_extension("absent"))
        .is_err());
    assert_eq!(guest.active_namespaces(), [NSID, 11]);
    guest.ctrl.insert_disc(&path).unwrap();
    assert_eq!(guest.raise(), 0, "no request is waiting");
    guest.send(ADMIN_OP_ASYNC_EVENT_REQUEST, 0x78, 0, 0, 0);
    assert!(
        guest.ctrl.async_event_requests.is_empty(),
        "answered at once"
    );
    assert_eq!(guest.changed_namespaces(), [11, 12]);
    assert_eq!(guest.ctrl.eject_disc().as_deref(), Some(path.as_path()));
    assert_eq!(guest.active_namespaces(), [NSID]);
    std::fs::remove_file(&path).unwrap();
}
