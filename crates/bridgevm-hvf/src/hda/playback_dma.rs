//! Playback DMA and guest descriptor failures.

use super::*;

impl HdaController {
    pub(crate) fn consume_stream(&mut self, mem: &mut dyn GuestMemoryMut, mut budget: usize) {
        if budget == 0 || self.stream.cbl == 0 || self.stream.bdl == 0 {
            return;
        }
        let Some((rate, channels, bits)) = stream_pcm_format(self.stream.fmt) else {
            self.stream.sts |= SDSTS_DESE;
            return;
        };
        while budget > 0 && self.stream.ctl & SDCTL_RUN != 0 {
            let Some(raw) = self.read_playback_descriptor(mem) else {
                self.halt_stream_dma();
                break;
            };
            let address = u64::from_le_bytes(raw[..8].try_into().unwrap());
            let length = u32::from_le_bytes(raw[8..12].try_into().unwrap());
            let flags = u32::from_le_bytes(raw[12..16].try_into().unwrap());
            if length == 0 {
                self.halt_stream_dma();
                break;
            }
            if self.stream.bdl_offset >= length {
                self.complete_bdl_entry(flags);
                continue;
            }
            let remaining_entry = (length - self.stream.bdl_offset) as usize;
            let remaining_cbl = (self.stream.cbl - self.stream.lpib.min(self.stream.cbl)) as usize;
            let chunk_len = budget.min(remaining_entry).min(remaining_cbl);
            if chunk_len == 0 {
                self.wrap_cyclic_buffer();
                self.write_position_buffer(mem);
                continue;
            }
            self.pcm_scratch.resize(chunk_len, 0);
            let dma_address = address.checked_add(u64::from(self.stream.bdl_offset));
            if !dma_address.is_some_and(|address| mem.read_into(address, &mut self.pcm_scratch)) {
                self.halt_stream_dma();
                break;
            }
            self.emit_pcm_chunk((rate, channels, bits));
            self.stream.bdl_offset += chunk_len as u32;
            self.stream.lpib += chunk_len as u32;
            budget -= chunk_len;
            self.write_position_buffer(mem);
            if self.stream.bdl_offset == length {
                self.complete_bdl_entry(flags);
            }
            if self.stream.lpib >= self.stream.cbl {
                self.wrap_cyclic_buffer();
                self.write_position_buffer(mem);
            }
        }
    }

    /// A timer can land one sample before an interrupt. Only a hint for the
    /// next poll. DMA still reads and validates the descriptor at that time.
    pub(crate) fn playback_ioc_near(&self, mem: &dyn GuestMemoryMut, within: Duration) -> bool {
        let enabled = SDCTL_RUN | SDCTL_IOCE;
        if self.stream.ctl & enabled != enabled || self.stream.bdl_offset == 0 {
            return false;
        }
        let Some(raw) = self.read_playback_descriptor(mem) else {
            return false;
        };
        let length = u32::from_le_bytes(raw[8..12].try_into().unwrap());
        let flags = u32::from_le_bytes(raw[12..16].try_into().unwrap());
        let left = length.saturating_sub(self.stream.bdl_offset);
        let rate = stream_bytes_per_second(self.stream.fmt).unwrap_or(0);
        flags & BDL_IOC != 0
            && left != 0
            && u128::from(left) * 1_000_000_000 <= u128::from(rate) * within.as_nanos()
    }

    /// The saved descriptor index against the BDL base the guest set since.
    pub(crate) fn read_playback_descriptor(&self, mem: &dyn GuestMemoryMut) -> Option<[u8; 16]> {
        let offset = u64::from(self.stream.bdl_index) * 16;
        let address = self.stream.bdl.checked_add(offset)?;
        let mut raw = [0u8; 16];
        mem.read_into(address, &mut raw).then_some(raw)
    }
}
