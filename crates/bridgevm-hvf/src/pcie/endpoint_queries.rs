//! Host-side queries about endpoint programming state.

use super::*;

impl PcieEcam {
    /// Function-level MSI-X control of the endpoint at `bdf`.
    pub fn msix_control(&self, bdf: (u8, u8, u8)) -> MsixFunctionControl {
        self.function_at(bdf)
            .and_then(Function::msix_control)
            .unwrap_or_default()
    }

    /// Standard MSI programming for the opt-in HDA endpoint.
    pub fn hda_msi_config(&self) -> HdaMsiConfig {
        self.function_at(HDA_BDF)
            .and_then(Function::msi_config)
            .unwrap_or_default()
    }

    pub fn virtio_gpu_host_visible_bar_base(&self) -> Option<u64> {
        let func = self.function_at(VIRTIO_GPU_BDF)?;
        func.memory64_assigned_base(2)
    }

    pub fn virtio_gpu_host_visible_bar_size(&self) -> Option<u64> {
        self.function_at(VIRTIO_GPU_BDF)
            .map(|func| func.bars[2].size())
            .filter(|size| *size != 0)
    }
}
