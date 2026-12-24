use super::super::*;
use super::helpers::*;
use crate::virtio_gpu_3d;
use crate::virtio_gpu_3d::CompletedFence;
use crate::virtio_gpu_3d::VIRTIO_GPU_CMD_CTX_DESTROY;
use crate::virtio_gpu_3d::VIRTIO_GPU_CMD_GET_CAPSET_INFO;
use crate::virtio_gpu_3d::VIRTIO_GPU_CMD_RESOURCE_CREATE_3D;
use crate::virtio_gpu_3d::VIRTIO_GPU_CMD_SUBMIT_3D;
use std::time::Duration;
use std::time::Instant;

#[test]
fn a_flush_does_not_wait_for_the_renderer() {
    let (mut dev, backend, mut mem) = rendered_scanout_dev();
    dev.gpu.scanout.fill(0xaa);
    backend.lock().unwrap().stall_scanout_reads = true;

    let resp = submit_control(&mut dev, &mut mem, &flush_res_31(), 24);
    assert_eq!(read_le_u32(&resp, 0), Some(VIRTIO_GPU_RESP_OK_NODATA));
    assert!(backend.lock().unwrap().scanout_reads.is_empty());
    assert_eq!(dev.gpu.service_scanout_readback(), None);
    assert_eq!(backend.lock().unwrap().scanout_reads, [(31, 1280, 800)]);
    assert_eq!(dev.gpu.scanout[..4], [0xaa; 4], "the renderer still works");

    backend.lock().unwrap().finish_scanout_reads();
    dev.gpu.service_scanout_readback();
    assert_eq!(dev.gpu.scanout[..8], [0, 1, 2, 3, 4, 5, 6, 7]);
    // The whole frame was swapped in, not copied.
    assert_eq!(dev.gpu.scanout_readback_scratch[..4], [0xaa; 4]);
}

#[test]
fn readbacks_are_paced_and_the_last_flush_is_never_lost() {
    let (mut dev, backend, mut mem) = rendered_scanout_dev();
    let interval = Duration::from_secs(60);
    dev.gpu.set_3d_scanout_readback_interval(interval);
    assert_eq!(dev.gpu.service_scanout_readback(), None);
    submit_control(&mut dev, &mut mem, &flush_res_31(), 24);
    assert_eq!(dev.gpu.service_scanout_readback(), None);
    dev.gpu.scanout.fill(0xaa);

    // The guest draws once more and goes idle.
    submit_control(&mut dev, &mut mem, &flush_res_31(), 24);
    let due = dev.gpu.last_3d_scanout_readback.unwrap() + interval;
    assert_eq!(dev.gpu.service_scanout_readback(), Some(due));
    assert_eq!(dev.gpu.service_scanout_readback(), Some(due));
    assert_eq!(backend.lock().unwrap().scanout_reads.len(), 1);
    dev.gpu.set_3d_scanout_readback_interval(Duration::ZERO);
    assert_eq!(dev.gpu.service_scanout_readback(), None);
    assert_eq!(dev.gpu.scanout[..4], [0, 1, 2, 3]);
    assert_eq!(backend.lock().unwrap().scanout_reads.len(), 2);
}

#[test]
fn flushes_during_a_read_become_one_next_read() {
    let (mut dev, backend, mut mem) = rendered_scanout_dev();
    backend.lock().unwrap().stall_scanout_reads = true;
    for _ in 0..50 {
        submit_control(&mut dev, &mut mem, &flush_res_31(), 24);
        dev.gpu.service_scanout_readback();
    }
    assert_eq!(backend.lock().unwrap().scanout_reads.len(), 1);
    backend.lock().unwrap().finish_scanout_reads();
    dev.gpu.service_scanout_readback();
    dev.gpu.service_scanout_readback();
    assert_eq!(backend.lock().unwrap().scanout_reads.len(), 2);
}

#[test]
fn repeated_set_scanout_keeps_in_flight_damage_before_a_disjoint_flush() {
    let (mut dev, backend, mut mem) = rendered_scanout_dev();
    backend.lock().unwrap().stall_scanout_reads = true;
    let first = Rect {
        x: 0,
        y: 0,
        width: 1,
        height: 1,
    };
    let second = Rect { x: 2, ..first };
    submit_control(&mut dev, &mut mem, &flush_req(31, first), 24);
    dev.gpu.service_scanout_readback();

    // Same resource, same source rectangle. The second flush doesn't cover the first.
    submit_control(&mut dev, &mut mem, &set_scanout_req(31, 1280, 800), 24);
    submit_control(&mut dev, &mut mem, &flush_req(31, second), 24);
    backend.lock().unwrap().finish_scanout_reads();
    dev.gpu.service_scanout_readback();

    let frame = dev.scanout().unwrap();
    assert_eq!(&frame.bytes[8..12], &[8, 9, 10, 11]);
    assert_eq!(&frame.bytes[..4], &[0, 1, 2, 3]);
}

#[test]
fn a_read_from_before_a_scanout_change_is_not_shown() {
    // The scanout goes off, or shows another part of the same resource.
    for change in [
        set_scanout_req(0, 1280, 800),
        set_scanout_req(31, 1024, 768),
    ] {
        let (mut dev, backend, mut mem) = rendered_scanout_dev();
        backend.lock().unwrap().stall_scanout_reads = true;
        submit_control(&mut dev, &mut mem, &flush_res_31(), 24);
        dev.gpu.service_scanout_readback();
        assert_eq!(backend.lock().unwrap().scanout_reads.len(), 1);

        submit_control(&mut dev, &mut mem, &change, 24);
        backend.lock().unwrap().finish_scanout_reads();
        dev.gpu.service_scanout_readback();
        assert!(dev.gpu.scanout.iter().all(|&byte| byte == 0));
    }
}

#[test]
fn two_d_only_rejects_three_d_and_reports_zero_capsets() {
    let mut dev = VirtioPciGpu::new(1280, 800);
    let mut mem = TestMem::new(0x4000_0000, 0x20000);
    // virtio_gpu_config: num_scanouts @8 (always 1), num_capsets @12.
    assert_eq!(
        pci_read(&mut dev, PCI_DEVICE_CFG_OFFSET + 8, 4, &mut mem),
        1
    );
    assert_eq!(
        pci_read(&mut dev, PCI_DEVICE_CFG_OFFSET + 12, 4, &mut mem),
        0
    );
    let mut info = ctrl_req(VIRTIO_GPU_CMD_GET_CAPSET_INFO);
    info.extend_from_slice(&0u32.to_le_bytes());
    info.extend_from_slice(&0u32.to_le_bytes());
    let resp = submit_control(&mut dev, &mut mem, &info, 24);
    assert_eq!(
        read_le_u32(&resp, 0),
        Some(virtio_gpu_3d::VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER)
    );
}

#[test]
fn ctx_lifecycle_and_unknown_ctx_errors() {
    let (mut dev, backend) = dev_with_mock();
    let mut mem = TestMem::new(0x4000_0000, 0x20000);
    let resp = submit_control(&mut dev, &mut mem, &ctx_create_req(7, 4, b"ctx"), 24);
    assert_eq!(read_le_u32(&resp, 0), Some(VIRTIO_GPU_RESP_OK_NODATA));
    assert_eq!(dev.stats().three_d.ctx_active, 1);
    assert_eq!(backend.lock().unwrap().created[0], (7, 4, b"ctx".to_vec()));

    let resp = submit_control(&mut dev, &mut mem, &submit_3d_req(9, &[]), 24);
    assert_eq!(
        read_le_u32(&resp, 0),
        Some(virtio_gpu_3d::VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER)
    );

    let resp = submit_control(
        &mut dev,
        &mut mem,
        &ctrl_req_ctx(VIRTIO_GPU_CMD_CTX_DESTROY, 7),
        24,
    );
    assert_eq!(read_le_u32(&resp, 0), Some(VIRTIO_GPU_RESP_OK_NODATA));
    assert_eq!(dev.stats().three_d.ctx_active, 0);
    assert_eq!(backend.lock().unwrap().destroyed, vec![7]);
}

#[test]
fn submit_3d_gathers_split_readable_descriptors() {
    let (mut dev, backend) = dev_with_mock();
    let mut mem = TestMem::new(0x4000_0000, 0x30000);
    let _ = submit_control(&mut dev, &mut mem, &ctx_create_req(1, 4, b"ctx"), 24);
    let mut prefix = ctrl_req_ctx(VIRTIO_GPU_CMD_SUBMIT_3D, 1);
    prefix.extend_from_slice(&6u32.to_le_bytes());
    prefix.extend_from_slice(&0u32.to_le_bytes());
    let suffix = [1u8, 2, 3, 4, 5, 6];
    let (resp, used_idx) =
        submit_control_readable_descs(&mut dev, &mut mem, &[&prefix, &suffix], 24);
    assert_eq!(used_idx, 2);
    assert_eq!(read_le_u32(&resp, 0), Some(VIRTIO_GPU_RESP_OK_NODATA));
    assert_eq!(backend.lock().unwrap().submits, vec![(1, suffix.to_vec())]);
}

#[test]
fn a_common_config_write_delivers_completed_fences_and_a_read_does_not() {
    let (mut dev, backend) = dev_with_mock();
    let mut mem = TestMem::new(0x4000_0000, 0x30000);
    let _ = submit_control(&mut dev, &mut mem, &ctx_create_req(1, 4, b"ctx"), 24);
    let mut req = ctrl_req_fenced(VIRTIO_GPU_CMD_SUBMIT_3D, 1, 3, 42);
    req.extend_from_slice(&0u32.to_le_bytes());
    req.extend_from_slice(&0u32.to_le_bytes());
    let _ = submit_control_readable_descs(&mut dev, &mut mem, &[&req], 24);
    assert_eq!(dev.stats().three_d.fences_pending, 1);
    backend.lock().unwrap().completed.push(CompletedFence {
        ctx_id: 1,
        ring_idx: 3,
        fence_id: 42,
    });

    pci_read(&mut dev, COMMON_QUEUE_SELECT, 2, &mut mem);
    assert_eq!(dev.stats().three_d.fences_pending, 1);
    pci_write(&mut dev, COMMON_QUEUE_SELECT, 2, 0, &mut mem);
    assert_eq!(dev.stats().three_d.fences_pending, 0);
}

#[test]
fn fence_defers_used_ring_until_mock_signals_with_ring_idx() {
    let (mut dev, backend) = dev_with_mock();
    let mut mem = TestMem::new(0x4000_0000, 0x30000);
    let _ = submit_control(&mut dev, &mut mem, &ctx_create_req(1, 4, b"ctx"), 24);
    let mut req = ctrl_req_fenced(VIRTIO_GPU_CMD_SUBMIT_3D, 1, 3, 42);
    req.extend_from_slice(&0u32.to_le_bytes());
    req.extend_from_slice(&0u32.to_le_bytes());
    let (_resp, used_idx) = submit_control_readable_descs(&mut dev, &mut mem, &[&req], 24);
    assert_eq!(used_idx, 1);
    assert_eq!(dev.stats().three_d.fences_pending, 1);
    let pending_capacity = dev.gpu.pending_fenced.capacity();
    let parked_desc_capacity = dev.gpu.pending_fenced[0].descs.capacity();
    let parked_response_capacity = dev.gpu.pending_fenced[0].response.capacity();
    assert!(pending_capacity >= 1);
    assert!(parked_desc_capacity >= 2);
    assert!(parked_response_capacity >= 24);
    assert_eq!(
        backend.lock().unwrap().fences,
        vec![CompletedFence {
            ctx_id: 1,
            ring_idx: 3,
            fence_id: 42
        }]
    );

    backend.lock().unwrap().completed.push(CompletedFence {
        ctx_id: 1,
        ring_idx: 2,
        fence_id: 42,
    });
    dev.drain_completed_fences(&mut mem);
    assert_eq!(dev.stats().three_d.fences_pending, 1);
    assert_eq!(dev.gpu.pending_fenced.capacity(), pending_capacity);
    let completed_capacity = dev.gpu.completed_fences_scratch.capacity();
    let completed_ptr = dev.gpu.completed_fences_scratch.as_ptr();
    assert!(completed_capacity >= 1);

    backend.lock().unwrap().completed.push(CompletedFence {
        ctx_id: 1,
        ring_idx: 3,
        fence_id: 42,
    });
    dev.drain_completed_fences(&mut mem);
    assert_eq!(dev.stats().three_d.fences_pending, 0);
    assert_eq!(dev.gpu.pending_fenced.capacity(), pending_capacity);
    assert_eq!(
        dev.gpu.completed_fences_scratch.capacity(),
        completed_capacity
    );
    assert_eq!(dev.gpu.completed_fences_scratch.as_ptr(), completed_ptr);
    assert!(dev.gpu.descriptor_scratch.capacity() >= parked_desc_capacity);
    assert!(dev.gpu.response_scratch.capacity() >= parked_response_capacity);
    assert!(dev.gpu.response_scratch.is_empty());
    assert_eq!(
        u16::from_le_bytes(mem.read(0x4000_3000 + 2, 2).try_into().unwrap()),
        2
    );
}

#[test]
fn rejected_fence_completes_immediately_without_pending_response() {
    let (mut dev, backend) = dev_with_mock();
    backend.lock().unwrap().reject_fence_ring = Some(3);
    let mut mem = TestMem::new(0x4000_0000, 0x30000);
    let _ = submit_control(&mut dev, &mut mem, &ctx_create_req(1, 4, b"ctx"), 24);
    let mut req = ctrl_req_fenced(VIRTIO_GPU_CMD_SUBMIT_3D, 1, 3, 43);
    req.extend_from_slice(&0u32.to_le_bytes());
    req.extend_from_slice(&0u32.to_le_bytes());

    let (resp, used_idx) = submit_control_readable_descs(&mut dev, &mut mem, &[&req], 24);

    assert_eq!(used_idx, 2);
    assert_eq!(dev.stats().three_d.fences_pending, 0);
    assert_eq!(read_le_u32(&resp, 0), Some(VIRTIO_GPU_RESP_OK_NODATA));
    assert_eq!(
        backend.lock().unwrap().fences,
        vec![CompletedFence {
            ctx_id: 1,
            ring_idx: 3,
            fence_id: 43,
        }]
    );
}

#[test]
fn reset_drops_parked_fences_without_stale_used_write() {
    let (mut dev, _backend) = dev_with_mock();
    let mut mem = TestMem::new(0x4000_0000, 0x30000);
    let _ = submit_control(&mut dev, &mut mem, &ctx_create_req(1, 4, b"ctx"), 24);
    let mut req = ctrl_req_fenced(VIRTIO_GPU_CMD_SUBMIT_3D, 1, 0, 9);
    req.extend_from_slice(&0u32.to_le_bytes());
    req.extend_from_slice(&0u32.to_le_bytes());
    let (_resp, used_idx) = submit_control_readable_descs(&mut dev, &mut mem, &[&req], 24);
    assert_eq!(used_idx, 1);
    assert_eq!(dev.stats().three_d.fences_pending, 1);
    pci_write(&mut dev, COMMON_DEVICE_STATUS, 1, 0, &mut mem);
    assert_eq!(dev.stats().three_d.fences_pending, 0);
    assert_eq!(
        u16::from_le_bytes(mem.read(0x4000_3000 + 2, 2).try_into().unwrap()),
        1
    );
}

#[test]
fn controlq_drains_when_driver_never_writes_queue_size_with_3d_backend() {
    // Reproduces the EDK2 VirtioGpuDxe boot hang: firmware programs the rings
    // and enables the control queue but never writes COMMON_QUEUE_SIZE, so the
    // device's stored size stays at its reset value of 0 even though it reports
    // QUEUE_MAX on read. The control queue must still drain at the advertised
    // maximum; otherwise GET_DISPLAY_INFO never completes and the guest hangs.
    let (mut dev, _backend) = dev_with_mock();
    let mut mem = TestMem::new(0x4000_0000, 0x20000);

    let desc = 0x4000_1000;
    let avail = 0x4000_2000;
    let used = 0x4000_3000;
    let req = 0x4000_4000;
    let resp = 0x4000_5000;

    // Enable the queue the way firmware does: rings + enable, no size write.
    pci_write(&mut dev, COMMON_QUEUE_SELECT, 2, 0, &mut mem);
    pci_write(&mut dev, COMMON_QUEUE_DESC, 8, desc, &mut mem);
    pci_write(&mut dev, COMMON_QUEUE_DRIVER, 8, avail, &mut mem);
    pci_write(&mut dev, COMMON_QUEUE_DEVICE, 8, used, &mut mem);
    pci_write(&mut dev, COMMON_QUEUE_ENABLE, 2, 1, &mut mem);

    // The device advertises the max size but has recorded nothing internally.
    assert_eq!(
        pci_read(&mut dev, COMMON_QUEUE_SIZE, 2, &mut mem),
        u64::from(QUEUE_MAX)
    );
    assert_eq!(dev.stats().queues[0].size, 0);

    // GET_DISPLAY_INFO: readable request desc chained to a writable response.
    let request = ctrl_req(VIRTIO_GPU_CMD_GET_DISPLAY_INFO);
    let display_info_len = 24 + 16 * 24;
    mem.write(req, &request);
    write_desc(&mut mem, desc, 0, req, request.len() as u32, DESC_F_NEXT, 1);
    write_desc(&mut mem, desc, 1, resp, display_info_len, DESC_F_WRITE, 0);
    mem.write(avail + 2, &1u16.to_le_bytes());
    mem.write(avail + 4, &0u16.to_le_bytes());
    pci_write(&mut dev, PCI_NOTIFY_CFG_OFFSET, 4, 0, &mut mem);

    // Used ring advanced, response written, and the used-buffer interrupt set.
    assert_eq!(
        u16::from_le_bytes(mem.read(used + 2, 2).try_into().unwrap()),
        1
    );
    let response = mem.read(resp, 24);
    assert_eq!(
        read_le_u32(&response, 0),
        Some(VIRTIO_GPU_RESP_OK_DISPLAY_INFO)
    );
    assert!(dev.interrupt_line_level());

    // A second bring-up command on the same queue also completes.
    let mut create = ctrl_req(VIRTIO_GPU_CMD_RESOURCE_CREATE_2D);
    create.extend_from_slice(&1u32.to_le_bytes());
    create.extend_from_slice(&FORMAT_B8G8R8X8_UNORM.to_le_bytes());
    create.extend_from_slice(&64u32.to_le_bytes());
    create.extend_from_slice(&64u32.to_le_bytes());
    mem.write(req, &create);
    write_desc(&mut mem, desc, 2, req, create.len() as u32, DESC_F_NEXT, 3);
    write_desc(&mut mem, desc, 3, resp, 24, DESC_F_WRITE, 0);
    mem.write(avail + 2, &2u16.to_le_bytes());
    mem.write(avail + 4 + 2, &2u16.to_le_bytes());
    pci_write(&mut dev, PCI_NOTIFY_CFG_OFFSET, 4, 0, &mut mem);

    assert_eq!(
        u16::from_le_bytes(mem.read(used + 2, 2).try_into().unwrap()),
        2
    );
    let response = mem.read(resp, 24);
    assert_eq!(read_le_u32(&response, 0), Some(VIRTIO_GPU_RESP_OK_NODATA));
    assert_eq!(dev.stats().resources, 1);
}

#[test]
fn fenced_2d_bringup_command_completes_immediately_with_3d_backend() {
    let (mut dev, backend) = dev_with_mock();
    let mut mem = TestMem::new(0x4000_0000, 0x20000);
    let req = ctrl_req_fenced(VIRTIO_GPU_CMD_GET_DISPLAY_INFO, 0, 0, 7);
    let (resp, used_idx) = submit_control_readable_descs(&mut dev, &mut mem, &[&req], 24 + 16 * 24);
    assert_eq!(used_idx, 1);
    assert_eq!(read_le_u32(&resp, 0), Some(VIRTIO_GPU_RESP_OK_DISPLAY_INFO));
    assert_eq!(dev.stats().three_d.fences_pending, 0);
    assert!(backend.lock().unwrap().fences.is_empty());
}

#[test]
fn fenced_resource_create_3d_completes_without_context_zero_fence() {
    let (mut dev, backend) = dev_with_mock();
    let mut mem = TestMem::new(0x4000_0000, 0x20000);
    let mut req = ctrl_req_fenced(VIRTIO_GPU_CMD_RESOURCE_CREATE_3D, 0, 0, 8);
    for field in [41u32, 2, 1, 0x402, 640, 480, 1, 1, 0, 0, 0, 0] {
        req.extend_from_slice(&field.to_le_bytes());
    }
    let (resp, used_idx) = submit_control_readable_descs(&mut dev, &mut mem, &[&req], 24);

    assert_eq!(used_idx, 1);
    assert_eq!(read_le_u32(&resp, 0), Some(VIRTIO_GPU_RESP_OK_NODATA));
    assert_eq!(
        (
            dev.stats().three_d.fences_pending,
            dev.stats().resource_create_3d_count
        ),
        (0, 1)
    );
    assert!(backend.lock().unwrap().fences.is_empty());
}

#[test]
fn fenced_pre_context_local_copy_completes_without_renderer_fence() {
    let (mut dev, backend) = dev_with_mock();
    let mut mem = TestMem::new(0x4000_0000, 0x30000);

    for resource_id in [51u32, 52] {
        let mut create = ctrl_req_ctx(VIRTIO_GPU_CMD_RESOURCE_CREATE_3D, 0);
        for field in [
            resource_id,
            2,
            FORMAT_B8G8R8A8_UNORM,
            0x40080,
            2,
            2,
            1,
            1,
            0,
            0,
            0,
            0,
        ] {
            create.extend_from_slice(&field.to_le_bytes());
        }
        assert_eq!(
            read_le_u32(&submit_control(&mut dev, &mut mem, &create, 24), 0),
            Some(VIRTIO_GPU_RESP_OK_NODATA)
        );

        let backing_addr = 0x4002_0000 + u64::from(resource_id - 51) * 0x100;
        let mut attach = ctrl_req(VIRTIO_GPU_CMD_RESOURCE_ATTACH_BACKING);
        attach.extend_from_slice(&resource_id.to_le_bytes());
        attach.extend_from_slice(&1u32.to_le_bytes());
        attach.extend_from_slice(&backing_addr.to_le_bytes());
        attach.extend_from_slice(&16u32.to_le_bytes());
        attach.extend_from_slice(&0u32.to_le_bytes());
        assert_eq!(
            read_le_u32(&submit_control(&mut dev, &mut mem, &attach, 24), 0),
            Some(VIRTIO_GPU_RESP_OK_NODATA)
        );
    }
    let src_pixels = [1u8, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16];
    mem.write(0x4002_0100, &src_pixels);

    let mut command = Vec::new();
    for dword in [17u32 | (13 << 16), 51, 0, 0, 0, 0, 52, 0, 0, 0, 0, 2, 2, 1] {
        command.extend_from_slice(&dword.to_le_bytes());
    }
    let mut submit = ctrl_req_fenced(VIRTIO_GPU_CMD_SUBMIT_3D, 4, 0, 91);
    submit.extend_from_slice(&(command.len() as u32).to_le_bytes());
    submit.extend_from_slice(&0u32.to_le_bytes());
    submit.extend_from_slice(&command);

    let (response, used_idx) = submit_control_readable_descs(&mut dev, &mut mem, &[&submit], 24);
    assert_eq!(used_idx, 5);
    assert_eq!(read_le_u32(&response, 0), Some(VIRTIO_GPU_RESP_OK_NODATA));
    assert_eq!(mem.read(0x4002_0000, 16), src_pixels);
    assert_eq!(dev.stats().three_d.fences_pending, 0);
    let backend = backend.lock().unwrap();
    assert!(backend.fences.is_empty());
    assert!(backend.submits.is_empty());
}

#[test]
fn host_vblank_pacing_parks_empty_context_zero_submits_and_retires_one_per_interval() {
    let (mut dev, backend) = dev_with_mock();
    let interval = Duration::from_millis(8);
    dev.set_vblank_interval(interval);
    let mut mem = TestMem::new(0x4000_0000, 0x20000);
    let request = submit_3d_req(0, &[]);

    let (_, used_idx) = submit_control_readable_descs_at(
        &mut dev,
        &mut mem,
        &[&request],
        24,
        0x4000_1000,
        0x4000_4000,
        0x4000_9000,
    );
    assert_eq!(used_idx, 0);
    let (_, used_idx) = submit_control_readable_descs_at(
        &mut dev,
        &mut mem,
        &[&request],
        24,
        0x4000_1400,
        0x4000_6000,
        0x4000_a000,
    );
    assert_eq!(used_idx, 0);
    let (_, used_idx) = submit_control_readable_descs_at(
        &mut dev,
        &mut mem,
        &[&request],
        24,
        0x4000_1800,
        0x4000_8000,
        0x4000_b000,
    );
    assert_eq!(used_idx, 0);
    assert_eq!(dev.gpu.pending_vblank.len(), 3);
    assert!(backend.lock().unwrap().submits.is_empty());

    let base = Instant::now();
    dev.gpu.drain_host_vblank_at(&mut mem, base);
    assert_eq!(
        u16::from_le_bytes(mem.read(0x4000_3000 + 2, 2).try_into().unwrap()),
        1
    );
    assert_eq!(dev.stats().vblank_paced_count, 1);
    assert_eq!(
        read_le_u32(&mem.read(0x4000_9000, 24), 0),
        Some(VIRTIO_GPU_RESP_OK_NODATA)
    );

    // A late poll may retire one missed interval, but never catch up in a
    // burst. A second poll at the same host time remains held off.
    let late = base + interval * 10;
    dev.gpu.drain_host_vblank_at(&mut mem, late);
    dev.gpu.drain_host_vblank_at(&mut mem, late);
    assert_eq!(
        u16::from_le_bytes(mem.read(0x4000_3000 + 2, 2).try_into().unwrap()),
        2
    );
    assert_eq!(dev.stats().vblank_paced_count, 2);
    assert_eq!(dev.gpu.pending_vblank.len(), 1);

    dev.gpu.drain_host_vblank_at(&mut mem, late + interval);
    assert_eq!(
        u16::from_le_bytes(mem.read(0x4000_3000 + 2, 2).try_into().unwrap()),
        3
    );
    assert_eq!(dev.stats().vblank_paced_count, 3);
    assert!(dev.gpu.pending_vblank.is_empty());
}

#[test]
fn host_vblank_wake_state_tracks_parking_and_the_absolute_schedule() {
    let (mut dev, _backend) = dev_with_mock();
    let interval = Duration::from_millis(8);
    dev.set_vblank_interval(interval);
    let wake = std::sync::Arc::new(VblankWakeState::new());
    dev.set_vblank_wake(std::sync::Arc::clone(&wake));
    assert!(!wake.parked());
    assert_eq!(wake.time_to_deadline(Instant::now()), None);

    let mut mem = TestMem::new(0x4000_0000, 0x20000);
    let request = submit_3d_req(0, &[]);
    let (_, used_idx) = submit_control_readable_descs_at(
        &mut dev,
        &mut mem,
        &[&request],
        24,
        0x4000_1000,
        0x4000_4000,
        0x4000_9000,
    );
    assert_eq!(used_idx, 0);
    let (_, used_idx) = submit_control_readable_descs_at(
        &mut dev,
        &mut mem,
        &[&request],
        24,
        0x4000_1400,
        0x4000_6000,
        0x4000_a000,
    );
    assert_eq!(used_idx, 0);

    // Parked with no schedule anchor yet: due immediately so the waker
    // fires and the first retire establishes the anchor.
    assert!(wake.parked());
    assert_eq!(wake.time_to_deadline(Instant::now()), Some(Duration::ZERO));

    let base = Instant::now();
    dev.gpu.drain_host_vblank_at(&mut mem, base);
    assert!(wake.parked());
    assert_eq!(wake.time_to_deadline(base), Some(interval));

    // Retire the second NOP half an interval LATE: the next deadline must
    // come from the absolute schedule (base + 2*interval), not from the
    // late retire time, so wake/drain latency cannot lower the long-run
    // pacing rate.
    let late = base + interval + interval / 2;
    dev.gpu.drain_host_vblank_at(&mut mem, late);
    assert!(!wake.parked());
    assert_eq!(wake.time_to_deadline(late), None);

    // The two earlier retires advanced the used index to 2; the third NOP
    // parks again without adding a used entry.
    let (_, used_idx) = submit_control_readable_descs_at(
        &mut dev,
        &mut mem,
        &[&request],
        24,
        0x4000_1800,
        0x4000_8000,
        0x4000_b000,
    );
    assert_eq!(used_idx, 2);
    assert_eq!(dev.gpu.pending_vblank.len(), 1);
    assert!(wake.parked());
    assert_eq!(
        wake.time_to_deadline(base + interval * 2),
        Some(Duration::ZERO)
    );
    assert_eq!(
        wake.time_to_deadline(base + interval + interval * 3 / 4),
        Some(interval / 4)
    );

    // Device reset drops parked NOPs and must quiesce the waker.
    dev.reset_runtime_state();
    assert!(!wake.parked());
    assert_eq!(wake.time_to_deadline(Instant::now()), None);
}

#[test]
fn fenced_empty_context_zero_submit_completes_without_backend_fence() {
    let (mut dev, backend) = dev_with_mock();
    let mut mem = TestMem::new(0x4000_0000, 0x20000);
    let mut req = ctrl_req_fenced(VIRTIO_GPU_CMD_SUBMIT_3D, 0, 0, 9);
    req.extend_from_slice(&0u32.to_le_bytes());
    req.extend_from_slice(&0u32.to_le_bytes());

    let (resp, used_idx) = submit_control_readable_descs(&mut dev, &mut mem, &[&req], 24);

    assert_eq!(used_idx, 1);
    assert_eq!(read_le_u32(&resp, 0), Some(VIRTIO_GPU_RESP_OK_NODATA));
    assert_eq!(dev.stats().three_d.fences_pending, 0);
    assert!(backend.lock().unwrap().fences.is_empty());
}
