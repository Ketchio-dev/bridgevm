//! SET/GET FEATURES handling, the feature-ID table, and feature capability reporting.

use super::*;
use crate::fwcfg::GuestMemoryMut;

pub(crate) fn feature_capabilities(fid: u8) -> Option<u32> {
    match fid {
        FEATURE_TEMPERATURE_THRESHOLD
        | FEATURE_VOLATILE_WRITE_CACHE
        | FEATURE_NUMBER_OF_QUEUES
        | FEATURE_WRITE_ATOMICITY_NORMAL
        | FEATURE_ASYNC_EVENT_CONFIGURATION => Some(FEATURE_CAP_CHANGEABLE),
        FEATURE_ERROR_RECOVERY => Some(FEATURE_CAP_CHANGEABLE | FEATURE_CAP_NAMESPACE_SPECIFIC),
        FEATURE_ARBITRATION
        | FEATURE_POWER_MANAGEMENT
        | FEATURE_INTERRUPT_COALESCING
        | FEATURE_INTERRUPT_VECTOR_CONFIGURATION
        | FEATURE_AUTONOMOUS_POWER_STATE_TRANSITION => Some(0),
        _ => None,
    }
}

impl NvmeController {
    /// SET FEATURES (NVMe 1.4 §5.21). Unsupported optional features remain
    /// harmless no-ops; stateful features are handled explicitly below.
    pub(crate) fn admin_set_features(&mut self, cmd: &SubmissionEntry) -> u16 {
        let fid = (cmd.cdw10 & 0xff) as u8;
        match fid {
            FEATURE_NUMBER_OF_QUEUES => {
                // NVMe 1.4 §5.21.1.7 permits allocating more than requested.
                // Our fixed allocation must match GET FEATURES and queue creation,
                // and must not change between resets. Both counts are zero-based.
                let granted = u32::from(self.max_io_queues.saturating_sub(1));
                self.last_feature_result = (granted << 16) | granted;
            }
            FEATURE_VOLATILE_WRITE_CACHE => {
                self.volatile_write_cache_enabled = (cmd.cdw11 & 1) != 0;
                if !self.volatile_write_cache_enabled {
                    let status = self.flush_all_namespaces();
                    if status != SC_SUCCESS {
                        return status;
                    }
                }
            }
            FEATURE_ASYNC_EVENT_CONFIGURATION => self.async_event_config = cmd.cdw11,
            _ => {}
        }
        SC_SUCCESS
    }

    /// GET FEATURES (NVMe 1.4 §5.14). Windows probes several optional features
    /// during setup. Return boring, disabled defaults for the generic features
    /// this tiny controller can safely expose, and report invalid-field (not
    /// invalid-opcode) for reserved/vendor-specific feature IDs.
    pub(crate) fn admin_get_features(
        &mut self,
        cmd: &SubmissionEntry,
        mem: &mut dyn GuestMemoryMut,
    ) -> u16 {
        let fid = (cmd.cdw10 & 0xff) as u8;
        let select = (cmd.cdw10 >> GET_FEATURE_SELECT_SHIFT) & 0x7;
        if select == GET_FEATURE_SELECT_CAPABILITIES {
            let Some(capabilities) = feature_capabilities(fid) else {
                return SC_INVALID_FIELD_DNR;
            };
            self.last_feature_result = capabilities;
            return SC_SUCCESS;
        }
        let wants_default = matches!(
            select,
            GET_FEATURE_SELECT_DEFAULT | GET_FEATURE_SELECT_SAVED
        );
        let value = match fid {
            FEATURE_ARBITRATION
            | FEATURE_POWER_MANAGEMENT
            | FEATURE_TEMPERATURE_THRESHOLD
            | FEATURE_ERROR_RECOVERY
            | FEATURE_INTERRUPT_COALESCING
            | FEATURE_WRITE_ATOMICITY_NORMAL => 0,
            FEATURE_VOLATILE_WRITE_CACHE => {
                if wants_default {
                    0
                } else {
                    u32::from(self.volatile_write_cache_enabled)
                }
            }
            FEATURE_NUMBER_OF_QUEUES => {
                let granted = u32::from(self.max_io_queues.saturating_sub(1));
                (granted << 16) | granted
            }
            FEATURE_INTERRUPT_VECTOR_CONFIGURATION => cmd.cdw11 & 0xffff,
            FEATURE_ASYNC_EVENT_CONFIGURATION if wants_default => 0,
            FEATURE_ASYNC_EVENT_CONFIGURATION => self.async_event_config,
            FEATURE_AUTONOMOUS_POWER_STATE_TRANSITION => {
                // The disabled, all-zero table. A command without a data
                // pointer keeps the earlier lenient success.
                if cmd.prp1 != 0 {
                    let status = self.write_admin_data(cmd, &ZERO_APST_FEATURE_DATA, mem);
                    if status != SC_SUCCESS {
                        return status;
                    }
                }
                0
            }
            _ => return SC_INVALID_FIELD_DNR,
        };
        self.last_feature_result = value;
        SC_SUCCESS
    }
}
