//! Checkpoint save and restore of device, queue and resource state.

use super::*;

mod geometry;
use geometry::*;

impl VirtioPciGpu {
    pub fn snapshot_state(&mut self) -> Vec<u8> {
        self.gpu.sync_scanout_lag();
        let gpu = &self.gpu;
        let mut out = crate::checkpoint::StateWriter::new();
        out.write_u32(3);
        write_geometry(&mut out, gpu);
        out.write_u32(gpu.pci.device_features_sel);
        out.write_u32(gpu.pci.driver_features_sel);
        out.write_u32(gpu.pci.driver_features[0]);
        out.write_u32(gpu.pci.driver_features[1]);
        out.write_u16(gpu.pci.config_msix_vector);
        out.write_u16(0);
        out.write_u32(gpu.pci.queue_sel);
        out.write_u8(gpu.pci.pending_msix_queue_bits);
        out.write_u8(0);
        out.write_u16(0);
        out.write_u32(gpu.pci.status);
        out.write_u32(gpu.pci.interrupt_status);
        out.write_u32(gpu.events_clear);

        for queue in &gpu.pci.queues {
            out.write_u16(queue.size);
            out.write_bool(queue.ready);
            out.write_bool(queue.pending_msix);
            out.write_u64(queue.desc);
            out.write_u64(queue.driver);
            out.write_u64(queue.device);
            out.write_u16(queue.msix_vector);
            out.write_u16(queue.notify_off);
            out.write_u16(queue.last_avail_idx);
            out.write_u16(0);
        }

        out.write_u32(gpu.resources.len() as u32);
        for (&resource_id, resource) in &gpu.resources {
            out.write_u32(resource_id);
            out.write_u32(resource.format);
            out.write_u32(resource.width);
            out.write_u32(resource.height);
            out.write_blob(&resource.host_pixels);
            out.write_u32(resource.backing.len() as u32);
            for backing in &resource.backing {
                out.write_u64(backing.addr);
                out.write_u32(backing.len);
                out.write_u32(0);
            }
        }

        out.write_bool(gpu.scanout_resource.is_some());
        if let Some(resource_id) = gpu.scanout_resource {
            out.write_u32(resource_id);
        }
        out.write_blob(&gpu.scanout);
        out.write_blob(&self.msix.snapshot_state());
        gpu.cursor.save(&mut out);
        out.into_inner()
    }

    pub fn restore_state(&mut self, data: &[u8]) {
        let mut input = crate::checkpoint::StateReader::new(data);
        let version = input.read_u32();
        assert!(
            (1..=3).contains(&version),
            "unsupported virtio-gpu snapshot version"
        );

        restore_geometry(&mut input, &mut self.gpu, version);

        self.gpu.pci.device_features_sel = input.read_u32();
        self.gpu.pci.driver_features_sel = input.read_u32();
        self.gpu.pci.driver_features = [input.read_u32(), input.read_u32()];
        self.gpu.pci.config_msix_vector = input.read_u16();
        assert_eq!(input.read_u16(), 0, "invalid virtio-gpu snapshot");
        self.gpu.pci.queue_sel = input.read_u32();
        self.gpu.pci.pending_msix_queue_bits = input.read_u8();
        assert_eq!(input.read_u8(), 0, "invalid virtio-gpu snapshot");
        assert_eq!(input.read_u16(), 0, "invalid virtio-gpu snapshot");
        self.gpu.pci.status = input.read_u32();
        self.gpu.pci.interrupt_status = input.read_u32();
        self.gpu.events_clear = input.read_u32();

        for queue in &mut self.gpu.pci.queues {
            queue.size = input.read_u16();
            queue.ready = input.read_bool();
            queue.pending_msix = input.read_bool();
            queue.desc = input.read_u64();
            queue.driver = input.read_u64();
            queue.device = input.read_u64();
            queue.msix_vector = input.read_u16();
            queue.notify_off = input.read_u16();
            queue.last_avail_idx = input.read_u16();
            assert_eq!(input.read_u16(), 0, "invalid virtio-gpu queue snapshot");
        }

        self.gpu.resources.clear();
        let resource_count = input.read_u32() as usize;
        for _ in 0..resource_count {
            let resource_id = input.read_u32();
            let format = input.read_u32();
            let width = input.read_u32();
            let height = input.read_u32();
            let host_pixels = input.read_blob();

            let backing_count = input.read_u32() as usize;
            let mut backing = Vec::with_capacity(backing_count);
            let mut backing_len = 0u64;
            for _ in 0..backing_count {
                let addr = input.read_u64();
                let len = input.read_u32();
                backing.push(BackingEntry { addr, len });
                backing_len += u64::from(len);
                assert_eq!(input.read_u32(), 0, "invalid GPU backing snapshot");
            }

            self.gpu.resources.insert(
                resource_id,
                GpuResource {
                    format,
                    width,
                    height,
                    host_pixels,
                    backing,
                    backing_len,
                },
            );
        }

        // Checkpoints don't encode a view. Never apply a pre-restore crop to restored pixels.
        self.gpu.last_set_scanout_rect = None;
        self.gpu.scanout_resource = if input.read_bool() {
            Some(input.read_u32())
        } else {
            None
        };
        if let Some(resource_id) = self.gpu.scanout_resource {
            if !self.gpu.resources.contains_key(&resource_id) {
                // The active desktop scanout is normally backed by a 3D/blob resource
                // whose pixels live in the (non-serializable) virglrenderer host
                // context, so it is absent from the restored 2D resource map. Drop the
                // dangling reference rather than panicking; on resume the guest WDDM
                // driver detects the lost adapter, TDR-resets, and re-establishes the
                // scanout (the documented "3D contexts lost on restore" behavior).
                self.gpu.scanout_resource = None;
            }
        }
        self.gpu.scanout = input.read_blob();

        // The restored pixels replace whatever a blob flush left to catch up.
        self.gpu.scanout_lag = None;
        self.gpu.unbind_blob_scanout();
        self.gpu.three_d.reset();
        self.gpu.pending_fenced.clear();
        self.gpu.pending_vblank.clear();
        self.gpu.completed_fences_scratch.clear();
        self.gpu.descriptor_scratch.clear();
        self.gpu.parked_descriptor_scratch.clear();
        self.gpu.request_scratch.clear();
        self.gpu.response_scratch.clear();
        self.gpu.parked_response_scratch.clear();
        self.gpu.last_vblank = None;
        self.gpu.last_3d_scanout_readback = None;
        self.gpu.publish_vblank_wake();
        self.gpu.publish_scanout_fb_unconditionally();

        self.msix.restore_state(&input.read_blob());
        if version >= 3 {
            self.gpu.cursor.restore(&mut input);
        }
        input.finish();
    }
}
