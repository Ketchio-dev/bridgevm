//! The platform TX interrupt/reset fixture starts from a driver-ready device.
use super::super::*;
use super::helpers::*;
use crate::fwcfg::GuestMemoryMut;
use crate::machine;
use crate::pcie::PcieMmioTarget;
use crate::virtio_net::NetBackend;

#[test]
fn cable_controls_require_a_network_device() {
    let mut p = platform_with_devices(VirtPlatformDeviceConfig::default());
    assert!(!p.set_virtio_net_connected(false));
    assert!(!p.set_virtio_net_connected(true));
}

#[test]
fn manual_unplug_wins_over_resume_and_discards_waiting_frames() {
    let mut p = platform_with_devices(VirtPlatformDeviceConfig {
        virtio_net_present: true,
        virtio_net_backend: VirtioNetBackendKind::Loopback,
        ..VirtPlatformDeviceConfig::default()
    });
    let mut mem = FlatGuestRam::new(machine::RAM_BASE, 0x20000);
    let bar = machine::PCIE_MMIO_32.base + 0x4_0000;
    let link = bar + crate::virtio_pci::PCI_DEVICE_CFG_OFFSET + 6;
    program_virtio_net_bar(&mut p, &mut mem, 4, bar);
    write(
        &mut p,
        &mut mem,
        bar + crate::virtio_pci::COMMON_DEVICE_STATUS,
        1,
        0x0f,
    );
    let PlatformNetBackend::Loopback(backend) = p.virtio_net.as_mut().unwrap().backend_mut() else {
        unreachable!()
    };
    backend.push_receive(b"pending");
    backend.push_receive(b"queued");
    assert!(!p.poll_virtio_net(&mut mem));
    assert!(p.virtio_net_stats().unwrap().pending_rx_frame);

    p.set_virtio_net_link(false);
    assert!(p.set_virtio_net_connected(false));
    assert!(p.set_virtio_net_connected(false));
    p.set_virtio_net_link(true); // suspend.rs's delayed replug
    assert_eq!(read(&mut p, &mut mem, link, 2), 0);
    assert!(p.set_virtio_net_connected(true));
    assert!(p.set_virtio_net_connected(true));
    assert_eq!(read(&mut p, &mut mem, link, 2), 1);
    assert!(!p.poll_virtio_net(&mut mem));
    assert!(!p.virtio_net_stats().unwrap().pending_rx_frame);
}

#[test]
fn pcie_virtio_net_opt_in_routes_tx_msix_and_reset_clears_runtime_state() {
    const MSI_ADDRESS: u64 = machine::GIC_ITS.base + 0x80;
    const MSI_DATA: u32 = 0x61;

    let mut p = platform_with_devices(VirtPlatformDeviceConfig {
        virtio_net_present: true,
        virtio_net_backend: VirtioNetBackendKind::Loopback,
        ..VirtPlatformDeviceConfig::default()
    });
    let mut mem = FlatGuestRam::new(machine::RAM_BASE, 0x20000);
    let bar4 = machine::PCIE_MMIO_32.base + 0x4_0000;
    let bar1 = machine::PCIE_MMIO_32.base + 0x5_0000;

    assert_eq!(
        read(
            &mut p,
            &mut mem,
            cfg_gpa(crate::pcie::VIRTIO_NET_BDF, crate::pcie::REG_VENDOR_DEVICE,),
            4
        ),
        0x1041_1af4
    );
    program_virtio_net_bar(&mut p, &mut mem, 4, bar4);
    program_virtio_net_bar(&mut p, &mut mem, 1, bar1);
    assert_eq!(
        p.pcie_mmio_target(bar4),
        Some(PcieMmioTarget {
            bdf: crate::pcie::VIRTIO_NET_BDF,
            bar_index: 4,
            offset: 0,
        })
    );
    assert_eq!(
        p.pcie_mmio_target(bar1),
        Some(PcieMmioTarget {
            bdf: crate::pcie::VIRTIO_NET_BDF,
            bar_index: 1,
            offset: 0,
        })
    );

    let desc = machine::RAM_BASE + 0x10000;
    let avail = machine::RAM_BASE + 0x11000;
    let used = machine::RAM_BASE + 0x12000;
    let hdr = machine::RAM_BASE + 0x13000;
    let payload = machine::RAM_BASE + 0x14000;
    let frame = b"\x02\x00\x00\x00\x00\x01\x52\x54\x00\x42\x56\x01\x08\x00platform";

    setup_virtio_net_queue(
        &mut p,
        &mut mem,
        bar4,
        NET_TX_QUEUE,
        TestVirtQueue { desc, avail, used },
        NET_TX_QUEUE,
    );
    write(&mut p, &mut mem, bar4 + 0x14, 1, 0x0f);
    enable_virtio_net_msix_vector(&mut p, &mut mem, bar1, NET_TX_QUEUE, MSI_ADDRESS, MSI_DATA);
    assert!(mem.write_bytes(hdr, &[0; NET_VIRTIO_HDR_LEN]));
    assert!(mem.write_bytes(payload, frame));
    write_vring_desc(
        &mut mem,
        desc,
        0,
        hdr,
        NET_VIRTIO_HDR_LEN as u32,
        NET_DESC_F_NEXT,
        1,
    );
    write_vring_desc(&mut mem, desc, 1, payload, frame.len() as u32, 0, 0);
    assert!(mem.write_bytes(avail + 2, &1u16.to_le_bytes()));
    assert!(mem.write_bytes(avail + 4, &0u16.to_le_bytes()));

    write(
        &mut p,
        &mut mem,
        bar4 + NET_NOTIFY_CFG_OFFSET + u64::from(NET_TX_QUEUE) * 4,
        4,
        0,
    );

    let net = p.virtio_net.as_ref().expect("virtio-net device present");
    assert_eq!(
        net.backend().test_transmitted_frames(),
        Some(&[frame.to_vec()][..])
    );
    assert_eq!(
        p.pending_msix,
        vec![crate::msix::MsixMessage {
            vector: NET_TX_QUEUE,
            address: MSI_ADDRESS,
            data: MSI_DATA,
        }]
    );
    let stats = p.virtio_net_stats().unwrap();
    assert_eq!(stats.tx_count, 1);
    assert_eq!(stats.queues[usize::from(NET_TX_QUEUE)].last_avail_idx, 1);

    p.reset().unwrap();

    assert_eq!(
        p.take_pending_msix(),
        Vec::<crate::msix::MsixMessage>::new()
    );
    assert_eq!(p.pcie_mmio_target(bar4), None);
    let stats = p.virtio_net_stats().unwrap();
    assert_eq!(stats.tx_count, 0);
    assert_eq!(stats.notify_count, 0);
    assert!(!stats.queues[usize::from(NET_TX_QUEUE)].ready);
    assert_eq!(stats.status, 0);

    assert_eq!(
        read(
            &mut p,
            &mut mem,
            cfg_gpa(crate::pcie::VIRTIO_NET_BDF, crate::pcie::REG_VENDOR_DEVICE,),
            4
        ),
        0x1041_1af4
    );
    program_virtio_net_bar(&mut p, &mut mem, 1, bar1);
    assert_eq!(read(&mut p, &mut mem, bar1 + 12, 4), 1);
}
