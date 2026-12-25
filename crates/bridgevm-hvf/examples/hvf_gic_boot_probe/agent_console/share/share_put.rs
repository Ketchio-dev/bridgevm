//! Host-to-guest shared-file PUT state machine, retry, and reply correlation.

use super::*;

pub(in crate::agent_console) fn share_put_req(
    name: String,
    bytes: Vec<u8>,
    hash: u64,
    mtime_ms: Option<u128>,
) -> ServiceReq {
    let phase = if bytes.len() <= SHARE_PUT_CHUNK_BYTES {
        SharePutPhase::Legacy
    } else {
        SharePutPhase::Beg
    };
    ServiceReq::SharePut {
        name,
        bytes,
        hash,
        mtime_ms,
        next_chunk: 0,
        phase,
    }
}

/// One file chunk on the wire: PUTDATA (as a drop's chunk: the agent reads
/// the payload line with BvDropReader) for an agent whose READY carried
/// `putdata`, else PUTCHUNK. Both are answered `OK PUTCHUNK <seq>`.
pub(in crate::agent_console) fn put_chunk_line_into(
    out: &mut String,
    put_data: bool,
    seq: usize,
    chunk: &[u8],
) {
    if put_data {
        let _ = writeln!(out, "PUTDATA {seq} {}", chunk.len().div_ceil(3) * 4);
    } else {
        let _ = write!(out, "PUTCHUNK {seq} ");
    }
    base64_encode_into(chunk, out);
    out.push('\n');
}

pub(in crate::agent_console) fn rewind_share_put_for_retransmit(mut req: ServiceReq) -> ServiceReq {
    if let ServiceReq::SharePut {
        next_chunk, phase, ..
    } = &mut req
    {
        if *phase != SharePutPhase::Legacy {
            *next_chunk = 0;
            *phase = SharePutPhase::Beg;
        }
    }
    req
}

pub(in crate::agent_console) fn share_put_reply_matches_phase(
    req: &ServiceReq,
    line: &str,
) -> bool {
    let ServiceReq::SharePut { phase, .. } = req else {
        return false;
    };
    match phase {
        SharePutPhase::Legacy => {
            line == "ERR PUT" || line.starts_with("ERR PUT ") || line.starts_with("PUTOK ")
        }
        SharePutPhase::Beg => {
            line == "OK PUTBEG" || line == "ERR PUTBEG" || line.starts_with("ERR PUTBEG ")
        }
        SharePutPhase::Chunk => {
            line.starts_with("OK PUTCHUNK ")
                || line == "ERR PUTCHUNK"
                || line.starts_with("ERR PUTCHUNK ")
        }
        SharePutPhase::End => {
            line.starts_with("PUTOK ") || line == "ERR PUTEND" || line.starts_with("ERR PUTEND ")
        }
    }
}

#[cfg(test)]
#[path = "share_put_tests.rs"]
mod tests;

impl AgentConsoleHarness {
    pub(in crate::agent_console) fn handle_share_put_reply_with_sender(
        &mut self,
        line: &str,
        now: Instant,
        send: &mut dyn FnMut(&[u8]),
    ) {
        if !self
            .in_flight
            .as_ref()
            .is_some_and(|(req, _)| share_put_reply_matches_phase(req, line))
        {
            return;
        }
        if line == "OK PUTBEG" {
            self.send_next_share_put_chunk_with_sender(now, send);
            return;
        }

        if let Some(seq) = line
            .strip_prefix("OK PUTCHUNK ")
            .and_then(|s| s.parse::<usize>().ok())
        {
            self.advance_share_put_after_chunk_with_sender(seq, now, send);
            return;
        }

        if let Some(rest) = line.strip_prefix("PUTOK ") {
            // A PUT sent again after a stall is answered twice: the second reply is not the next file's.
            if !self.putok_is_ours(rest) {
                return;
            }
            let Some((
                ServiceReq::SharePut {
                    name, bytes, hash, mtime_ms, ..
                },
                _,
            )) = self.in_flight.take()
            else {
                return;
            };
            let len = bytes.len();
            println!(
                "BVAGENT SHARE host->guest {name} bytes={len} t={}",
                self.t_ms(now)
            );
            if let Some(share) = self.share.as_mut() {
                share.engine.put_confirmed(&name, len as u64, mtime_ms, now);
                share.engine.on_put_ok_with_mtime(name, len as u64, hash, mtime_ms);
            }
            return;
        }

        if line.starts_with("ERR") {
            let Some((ServiceReq::SharePut { name, .. }, _)) = self.in_flight.take() else {
                return;
            };
            println!("BVAGENT SHARE put-error {name} {line}");
            if let Some(share) = self.share.as_mut() {
                share.engine.on_put_rejected(&name, now);
            }
        }
    }
    /// `<b64(path)> <bytes>` of the PUT in flight.
    fn putok_is_ours(&mut self, rest: &str) -> bool {
        let (Some((ServiceReq::SharePut { name, bytes, .. }, _)), Some(share)) = (self.in_flight.as_ref(), self.share.as_ref())
        else {
            return false;
        };
        write_share_guest_path_into(share, name, &mut self.share_guest_path_scratch);
        rest == format!("{} {}", base64_encode(self.share_guest_path_scratch.as_bytes()), bytes.len())
    }
    pub(in crate::agent_console) fn send_next_share_put_chunk_with_sender(
        &mut self,
        now: Instant,
        send: &mut dyn FnMut(&[u8]),
    ) {
        let Some((seq, start, end)) = self.prepare_next_share_put_chunk_payload(now) else {
            return;
        };
        if !self.write_share_put_chunk_line(seq, start, end) {
            return;
        }
        self.last_send = Some(now);
        send(self.service_line_scratch.as_bytes());
    }
    pub(in crate::agent_console) fn prepare_next_share_put_chunk_payload(
        &mut self,
        now: Instant,
    ) -> Option<(usize, usize, usize)> {
        let chunk = self.share_put_chunk_bytes();
        let Some((
            ServiceReq::SharePut {
                bytes,
                next_chunk,
                phase,
                ..
            },
            sent_at,
        )) = self.in_flight.as_mut()
        else {
            return None;
        };
        if *phase != SharePutPhase::Beg {
            return None;
        }
        let seq = *next_chunk;
        let start = seq.saturating_mul(chunk);
        let end = (start + chunk).min(bytes.len());
        if start > end || start >= bytes.len() {
            return None;
        }
        *next_chunk = seq + 1;
        *phase = SharePutPhase::Chunk;
        *sent_at = now;
        Some((seq, start, end))
    }
    pub(in crate::agent_console) fn advance_share_put_after_chunk_with_sender(
        &mut self,
        seq: usize,
        now: Instant,
        send: &mut dyn FnMut(&[u8]),
    ) {
        let Some(line) = self.prepare_share_put_line_after_chunk(seq, now) else {
            return;
        };
        if !self.write_share_put_wire_line(line) {
            return;
        }
        self.last_send = Some(now);
        send(self.service_line_scratch.as_bytes());
    }
    pub(in crate::agent_console) fn prepare_share_put_line_after_chunk(
        &mut self,
        seq: usize,
        now: Instant,
    ) -> Option<SharePutWireLine> {
        let chunk = self.share_put_chunk_bytes();
        let Some((
            ServiceReq::SharePut {
                bytes,
                next_chunk,
                phase,
                ..
            },
            sent_at,
        )) = self.in_flight.as_mut()
        else {
            return None;
        };
        if *phase != SharePutPhase::Chunk || seq.checked_add(1) != Some(*next_chunk) {
            return None;
        }
        let nchunks = bytes.len().div_ceil(chunk);
        let line = if *next_chunk < nchunks {
            let send_seq = *next_chunk;
            let start = send_seq * chunk;
            let end = (start + chunk).min(bytes.len());
            *next_chunk = send_seq + 1;
            *phase = SharePutPhase::Chunk;
            SharePutWireLine::Chunk {
                seq: send_seq,
                start,
                end,
            }
        } else {
            *phase = SharePutPhase::End;
            SharePutWireLine::End { nchunks }
        };
        *sent_at = now;
        Some(line)
    }
    pub(in crate::agent_console) fn write_share_put_wire_line(
        &mut self,
        line: SharePutWireLine,
    ) -> bool {
        match line {
            SharePutWireLine::Chunk { seq, start, end } => {
                self.write_share_put_chunk_line(seq, start, end)
            }
            SharePutWireLine::End { nchunks } => {
                self.service_line_scratch.clear();
                let _ = writeln!(&mut self.service_line_scratch, "PUTEND {nchunks}");
                true
            }
        }
    }
    pub(in crate::agent_console) fn write_share_put_chunk_line(
        &mut self,
        seq: usize,
        start: usize,
        end: usize,
    ) -> bool {
        let Some((ServiceReq::SharePut { bytes, .. }, _)) = self.in_flight.as_ref() else {
            return false;
        };
        if start > end || end > bytes.len() {
            return false;
        }
        self.service_line_scratch.clear();
        put_chunk_line_into(&mut self.service_line_scratch, self.put_data, seq, &bytes[start..end]);
        true
    }

    /// PUTCHUNK lines go through the agent's PowerShell line reader and
    /// Convert.FromBase64String, about 140 ms per MiB in a guest; PUTDATA
    /// payloads are decoded as they arrive.
    pub(in crate::agent_console) fn share_put_chunk_bytes(&self) -> usize {
        if self.put_data {
            SHARE_PUT_DATA_CHUNK_BYTES
        } else {
            SHARE_PUT_CHUNK_BYTES
        }
    }
}
