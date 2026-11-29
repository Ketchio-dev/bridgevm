//! A 3D device's control-queue kick runs no command in the exit: it wakes
//! the queue thread, whose pass runs the chain, writes the used ring and
//! raises the queue's MSI-X. A reset before the pass leaves it nothing to post.

use super::super::*;
use super::helpers::*;
use crate::msix::MsixMessage;
use std::sync::Arc;

const DESC: u64 = 0x4000_1000;
const AVAIL: u64 = 0x4000_2000;
const USED: u64 = 0x4000_3000;
const REQUEST: u64 = 0x4000_4000;
const RESPONSE: u64 = 0x4000_5000;
const VECTOR: u16 = 1;
const MESSAGE: MsixMessage = MsixMessage {
    vector: VECTOR,
    address: 0xfee0_2000,
    data: 0x52,
};

/// Offer GET_DISPLAY_INFO as the control queue's next chain and kick it.
fn kick_display_info(dev: &mut VirtioPciGpu, mem: &mut TestMem) {
    let request = ctrl_req(VIRTIO_GPU_CMD_GET_DISPLAY_INFO);
    let avail_idx = u16::from_le_bytes(mem.read(AVAIL + 2, 2).try_into().unwrap());
    mem.write(REQUEST, &request);
    write_desc(mem, DESC, 0, REQUEST, request.len() as u32, DESC_F_NEXT, 1);
    write_desc(mem, DESC, 1, RESPONSE, 408, DESC_F_WRITE, 0);
    mem.write(
        AVAIL + 4 + u64::from(avail_idx % 16) * 2,
        &0u16.to_le_bytes(),
    );
    mem.write(AVAIL + 2, &avail_idx.wrapping_add(1).to_le_bytes());
    pci_write(dev, PCI_NOTIFY_CFG_OFFSET, 4, 0, mem);
}

fn used_idx(mem: &TestMem) -> u16 {
    u16::from_le_bytes(mem.read(USED + 2, 2).try_into().unwrap())
}

#[test]
fn a_3d_control_kick_only_wakes_the_queue_thread_whose_pass_completes_it() {
    let wake = Arc::new(VirtioGpuQueueWake::default());
    let mut two_d = VirtioPciGpu::new(1280, 800);
    assert!(
        !two_d.set_queue_wake(Arc::clone(&wake)),
        "2D runs kicks inline"
    );
    let (mut dev, _backend) = dev_with_mock();
    let mut mem = TestMem::new(0x4000_0000, 0x10000);
    assert!(dev.set_queue_wake(Arc::clone(&wake)));
    program_msix_vector(&mut dev, VECTOR, MESSAGE.address, MESSAGE.data);
    setup_queue(&mut dev, &mut mem, 0, DESC, AVAIL, USED, VECTOR);

    kick_display_info(&mut dev, &mut mem);
    assert_eq!(used_idx(&mem), 0, "the kick ran the command in the exit");
    assert!(dev.drain_pending_msix(true, false).is_empty());
    assert!(wake.take(), "the kick did not wake the queue thread");

    dev.service_queue(&mut mem);
    assert_eq!(used_idx(&mem), 1);
    assert_eq!(
        read_le_u32(&mem.read(RESPONSE, 4), 0),
        Some(VIRTIO_GPU_RESP_OK_DISPLAY_INFO)
    );
    assert_eq!(dev.drain_pending_msix(true, false), vec![MESSAGE]);

    // A device reset between a kick and its pass: the pass posts nothing.
    kick_display_info(&mut dev, &mut mem);
    pci_write(&mut dev, COMMON_DEVICE_STATUS, 1, 0, &mut mem);
    assert!(wake.take());
    dev.service_queue(&mut mem);
    assert_eq!(used_idx(&mem), 1);
    assert!(dev.drain_pending_msix(true, false).is_empty());
}
