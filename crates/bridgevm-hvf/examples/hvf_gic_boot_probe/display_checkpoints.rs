//! Framebuffer checkpoints off the platform lock. A scheduled RAMFB sample
//! (`BRIDGEVM_RAMFB_SAMPLE_MS`, three during boot by default) reads the whole
//! frame, checksums it, counts its colours and writes raw and PPM files: up to
//! 10 ms for a 1280x800 frame, for which every other vCPU's next exit waited
//! while it ran under the platform lock.
//!
//! Only its inputs are taken under the lock: which samples are due, the ramfb
//! config and the virtio-gpu scanout (copied). The frame is read from guest
//! RAM and written once the lock is released, as the ramfb display exporter
//! does (ramfb_display_thread.rs).

use crate::*;
use bridgevm_hvf::virtio_gpu::VirtioGpuScanout;

/// The platform state a pass's checkpoints read.
#[derive(Default)]
struct FrameSource {
    ramfb: Option<RamfbConfig>,
    gpu: Option<OwnedScanout>,
}

struct OwnedScanout {
    bytes: Vec<u8>,
    width: u32,
    height: u32,
    stride: u32,
    fourcc: u32,
}

impl FrameSource {
    fn take(platform: &mut VirtPlatform) -> Self {
        Self {
            ramfb: platform.ramfb_config(),
            gpu: platform.virtio_gpu_scanout().map(|scanout| OwnedScanout {
                bytes: scanout.bytes.to_vec(),
                width: scanout.width,
                height: scanout.height,
                stride: scanout.stride,
                fourcc: scanout.fourcc,
            }),
        }
    }

    fn gpu(&self) -> Option<VirtioGpuScanout<'_>> {
        self.gpu.as_ref().map(|scanout| VirtioGpuScanout {
            bytes: &scanout.bytes,
            width: scanout.width,
            height: scanout.height,
            stride: scanout.stride,
            fourcc: scanout.fourcc,
        })
    }
}

/// One automation pass's due framebuffer checkpoints.
pub(crate) struct DisplayCheckpoints {
    labels: Vec<String>,
    frame: FrameSource,
}

impl DisplayCheckpoints {
    /// Under the platform lock: the samples now due after the caller's
    /// `labels`, and the frame source they read (only when one is due).
    pub(crate) fn take(
        mut labels: Vec<String>,
        platform: &mut VirtPlatform,
        samples: &mut RamfbSampleLoop,
    ) -> Self {
        labels.extend(samples.take_due(Instant::now()));
        let frame = if labels.is_empty() {
            FrameSource::default()
        } else {
            FrameSource::take(platform)
        };
        Self { labels, frame }
    }

    /// Release `guard`, then `dump` each sample. Production dumps with `ramfb_dump::print_checkpoint`.
    pub(crate) fn emit_after<G>(
        self,
        guard: G,
        mem: &dyn GuestMemoryMut,
        mut dump: impl FnMut(
            &str,
            Option<VirtioGpuScanout<'_>>,
            Option<RamfbConfig>,
            &dyn GuestMemoryMut,
        ),
    ) {
        drop(guard);
        for label in &self.labels {
            dump(label, self.frame.gpu(), self.frame.ramfb, mem);
        }
    }
}

#[cfg(test)]
#[path = "display_checkpoints_tests.rs"]
mod tests;
