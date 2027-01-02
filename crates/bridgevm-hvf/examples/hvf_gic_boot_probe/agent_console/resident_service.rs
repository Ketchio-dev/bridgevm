//! Resident clipboard, control, and shared-folder service scheduling.

use super::*;

/// Share intervals a listing may wait behind Mac changes (12 s at the default 3 s).
const LISTING_OVERDUE_INTERVALS: u32 = 4;

/// `BVNETFORWARD <HOST:GUEST,...>` (HvfPortForwards.swift): the whole set of port forwards, empty for none.
pub(super) fn net_forward_spec(command: &str) -> Option<&str> {
    let rest = command.strip_prefix("BVNETFORWARD")?;
    (rest.is_empty() || rest.starts_with(' ')).then(|| rest.trim())
}

fn is_switch(req: &ServiceReq) -> bool {
    matches!(req, ServiceReq::Ctl(c) if super::desktop_switch::is_desktop_switch_command(c))
}

fn is_scale(req: &ServiceReq) -> bool {
    matches!(req, ServiceReq::Ctl(c) if super::desktop_scale::is_desktop_scale_command(c))
}

impl AgentConsoleHarness {
    // --- Service mode -------------------------------------------------------
    pub(super) fn service_tick_with_sender(&mut self, now: Instant, send: &mut dyn FnMut(&[u8])) {
        // 30s liveness heartbeat in the log: distinguishes "service quiet, all
        // healthy" from "ticks starved" (live-diagnosed once: an idle guest
        // stopped producing vCPU exits and the whole service froze silently).
        let due = self
            .last_alive
            .is_none_or(|t| now.duration_since(t) >= Duration::from_secs(30));
        if due {
            self.last_alive = Some(now);
            println!("BVAGENT SERVICE alive t={}", self.t_ms(now));
            if let Some(line) = self.share.as_mut().and_then(|share| share.listing_same.report()) {
                println!("{line} t={}", self.t_ms(now));
            }
        }
        self.service_enqueue(now);
        self.service_pump_with_sender(now, send);
    }
    /// Steps 1-4 of the service loop: fold host/guest/control-file activity into
    /// the request queue. None of this touches the wire, so it needs no platform
    /// handle (and is unit-testable on its own).
    pub(super) fn service_enqueue(&mut self, now: Instant) {
        // 0. A requested desktop mode switch, then the display scale, a clock
        //    resync after the host slept, and a DNS cache flush after the
        //    Mac's resolver changed.
        self.prune_fetch_guards();
        self.clip_files_stage.trim_published(now);
        self.enqueue_desktop_switch();
        self.enqueue_desktop_scale();
        self.enqueue_time_resync();
        self.enqueue_dns_flush();

        // 1. Host pasteboard changes collapse to a single latest-wins ClipPush.
        //    Draining every pending change and keeping only the last means a
        //    burst of copies syncs the final value, not each intermediate one.
        self.enqueue_host_clip_change(now);

        // 2. Control-file lines become Ctl commands (a BVDROP line becomes a drop job), and
        //    an active drop queues its next step.
        self.drain_ctl(now);
        self.enqueue_file_drop(now);
        self.enqueue_file_out();

        // 3. Periodic guest clipboard poll. With clipsync on this doubles as the
        //    keepalive, so step 4 stays quiet. An agent that sends CLIPCHANGED
        //    is polled on each notice, and otherwise as often as the heartbeat.
        if self.clipsync {
            let interval = if self.clip_push {
                HEARTBEAT_INTERVAL
            } else {
                self.clip_interval
            };
            let due = self
                .last_clip_poll
                .is_none_or(|t| now.duration_since(t) >= interval);
            if due && !self.any_pending(|r| matches!(r, ServiceReq::ClipPoll)) {
                self.queue.push_back(ServiceReq::ClipPoll);
            }
        }

        // 4. Heartbeat only when clipsync is off. Gate on "no ping already
        //    pending": last_send is stamped at SEND time, so a queued-but-unsent
        //    ping wouldn't move it and pings would otherwise pile up behind a
        //    long in-flight request.
        if !self.clipsync {
            let due = self
                .last_send
                .is_none_or(|t| now.duration_since(t) >= HEARTBEAT_INTERVAL);
            if due && !self.any_pending(|r| matches!(r, ServiceReq::Ping)) {
                self.queue.push_back(ServiceReq::Ping);
            }
        }

        // 5. Shared-folder sync is also lockstep: one LS/GET/PUT at a time.
        //    The engine compares guest mtimes as strings because the frozen
        //    PowerShell agent already emits a stable ISO form and the host does
        //    not need to understand Windows timestamp semantics.
        // A PUT whose marks are now on disk, then a large copy's writer answers and its next
        // range (share_big.rs).
        self.release_held_share_put(now);
        self.advance_big_share(now);
        // An unchanged copy folder needs no request, so no reply will
        // wake us to serve the next one. Keep going until there is work
        // on the wire or every folder has had its turn.
        for _ in 0..=self.waiting_shares.len() {
            if self.share_pending() {
                break;
            }
            self.select_due_share(now);
            let Some(share) = self.share.as_ref().filter(|s| s.poll_due(now)) else {
                break;
            };
            // A constantly changing Mac file must not starve Windows
            // edits. Once overdue, list after finishing the current plan.
            let overdue = share.last_poll.is_some_and(|listed| {
                now.duration_since(listed) >= share.interval * LISTING_OVERDUE_INTERVALS
                    && share.host_actions.is_empty()
                    && share.host_actions_at.is_some_and(|scanned| scanned > listed)
            });
            // Scan a new Mac folder before fetching anything. After a
            // restart the agent needs to learn its root before a PUT.
            let restarted = share.last_poll.is_none() && share.host_actions_at.is_some();
            if !restarted && !overdue && self.enqueue_one_share_host_change(now) {
                break;
            }
            self.request_share_listing(now);
        }

        // 6. A guest tools update, after the boot traffic and before any stop.
        self.enqueue_agent_update(now);
    }
    /// Keep at most one pending desktop switch, for the latest requested size:
    /// a queued one is replaced, and one already running gets a single
    /// follow-up once its reply arrives.
    pub(super) fn enqueue_desktop_switch(&mut self) {
        if !super::desktop_switch::has_requested_mode()
            || self
                .in_flight
                .as_ref()
                .is_some_and(|(req, _)| is_switch(req))
        {
            return;
        }
        let Some(command) = super::desktop_switch::take_desktop_switch_command() else {
            return;
        };
        self.queue_latest_ctl(is_switch, command);
        // The new mode brings a new monitor, whose scale Windows keeps apart:
        // a scale still queued would run first, so it goes after the switch.
        self.queue.retain(|req| !is_scale(req));
        super::desktop_scale::reapply_desktop_scale();
    }
    /// Keep at most one pending scale, for the latest request, queued only
    /// when no desktop switch is requested, queued or running: a queued one is
    /// replaced, and one already running gets a single follow-up.
    pub(super) fn enqueue_desktop_scale(&mut self) {
        use super::desktop_scale::{has_requested_scale, take_desktop_scale_command};
        if !has_requested_scale()
            || super::desktop_switch::has_requested_mode()
            || self.queue.iter().any(is_switch)
            || self
                .in_flight
                .as_ref()
                .is_some_and(|(req, _)| is_switch(req) || is_scale(req))
        {
            return;
        }
        let Some(command) = take_desktop_scale_command() else {
            return;
        };
        self.queue_latest_ctl(is_scale, command);
    }
    /// `command` in place of the queued one of its kind, else at the end.
    fn queue_latest_ctl(&mut self, kind: fn(&ServiceReq) -> bool, command: String) {
        match self.queue.iter_mut().find(|req| kind(req)) {
            Some(queued) => *queued = ServiceReq::Ctl(command),
            None => self.queue.push_back(ServiceReq::Ctl(command)),
        }
    }
    /// Whether exactly `command` waits in the queue.
    pub(super) fn ctl_queued(&self, command: &str) -> bool {
        self.queue
            .iter()
            .any(|req| matches!(req, ServiceReq::Ctl(queued) if queued == command))
    }
    /// Report an overdue in-flight request without abandoning its wire slot,
    /// then — only when the wire is truly idle — send one queued request.
    pub(super) fn service_pump_with_sender(&mut self, now: Instant, send: &mut dyn FnMut(&[u8])) {
        if let Some(kind) = self.note_service_overdue(now) {
            println!(
                "BVAGENT SERVICE overdue {kind} awaiting-reply=true t={}",
                now.duration_since(self.start).as_millis()
            );
            // Lockstep with no retransmit wedged every long session: one
            // lost console line (agent restart, guest hiccup) held
            // in_flight forever and starved ctl/share/ping behind it.
            // After 3 overdue beats the reply is not coming; drop the wire
            // slot and re-queue the request at the front. LS/GET/PUT are
            // idempotent snapshots and ping/clip polls are reads. A Cmd is
            // EXCLUDED: the single-threaded guest agent goes silent for the
            // whole runtime of a long command (gates run for minutes), so an
            // overdue Cmd usually IS still running and a resend would run it
            // twice.
            // The update's Prepare and Arm are commands too: they lock and
            // clear the folders, then rename and register.
            let cmd_in_flight = matches!(
                self.in_flight.as_ref(),
                Some((
                    ServiceReq::Ctl(_)
                        | ServiceReq::AgentUpdate(UpdateStep::Prepare | UpdateStep::Arm),
                    _
                ))
            );
            if !cmd_in_flight {
                self.overdue_beats += 1;
                if self.overdue_beats >= 3 {
                    if let Some((req, _)) = self.in_flight.take() {
                        let kind = req_kind(&req);
                        let action = self.end_or_requeue_stalled(req, now);
                        println!("BVAGENT SERVICE {action} {kind} t={}", self.t_ms(now));
                    }
                    self.overdue_beats = 0;
                }
            }
        }
        if self.in_flight.is_some() {
            return;
        }
        self.overdue_beats = 0;
        let hold_images = self.agent_update_holds_images();
        let switching_agent = self.agent_update.as_ref().is_some_and(|update| {
            matches!(update.phase, UpdatePhase::Armed { late: false, .. })
        });
        // During a large copy only its own steps go out of the shared-folder requests.
        let hold_share = self.big_share_active();
        // The agent has one large PUT: a shared-folder file's and a clipboard copy's take turns.
        let clip_large_put = self.clip_large_put_open();
        let share_large_put = matches!(
            self.share.as_ref().and_then(|share| share.big.as_ref()),
            Some(BigTransfer::Put(_))
        );
        let held = |req: &ServiceReq| {
            (switching_agent && super::agent_update::waits_for_replacement_agent(req))
                || (hold_images && super::agent_update::is_clip_image_req(req))
                || (hold_share
                    && is_share_req(req)
                    && !matches!(req, ServiceReq::ShareRange { .. } | ServiceReq::ShareBigPut(_)))
                || (clip_large_put && matches!(req, ServiceReq::ShareBigPut(_)))
                || (share_large_put
                    && matches!(req, ServiceReq::ClipFilesPush(push) if push.large && push.phase == ClipImagePhase::Beg))
        };
        // A deletion waits for an unplugged drive, not for a Mac file that is back.
        // Keep the share's ordering, but let independent transfers use the wire.
        let mut share_unavailable = false;
        let req = loop {
            let Some(req) = super::service_queue::pop_next_request(&mut self.queue, |r| {
                held(r) || (share_unavailable && is_share_req(r))
            }) else {
                return;
            };
            if self.write_service_req_line(&req, now) {
                break req;
            }
            if matches!(req, ServiceReq::ShareDel { direction: ShareDelDirection::HostToGuest, .. })
                && self.share.as_mut().is_some_and(|share| !share.root_matches())
            {
                self.queue.push_front(req);
                share_unavailable = true;
                continue;
            }
            // Done on the Mac alone: no reply will wake the next request.
            if !self.queue.is_empty() {
                std::thread::current().unpark();
            }
            return;
        };
        send(self.service_line_scratch.as_bytes());
        self.last_send = Some(now);
        self.in_flight = Some((req, now));
    }
    /// A request whose reply is not coming: queued again in front, unless it continues work a
    /// second copy could spoil, which then ends. Says which.
    fn end_or_requeue_stalled(&mut self, req: ServiceReq, now: Instant) -> &'static str {
        // A large copy's range continues one already written: the copy starts over (its first
        // GET is resent; a later range is not).
        if self.is_big_share_step(&req) {
            self.abort_big_share("stalled", now);
        }
        match req {
            ServiceReq::ShareRange { .. } | ServiceReq::ShareBigPut(_) => {}
            // A large clipboard copy's step continues one already sent.
            req if is_large_clip_files_req(&req) => self.stalled_large_clip_files(req, now),
            // A drop step creates guest files; resending could duplicate one.
            ServiceReq::Drop(_) => self.fail_drop("stalled", now),
            // The button may be up by now, and a range continues one written.
            ServiceReq::FileOut(out) => self.abort_file_out(Some(out), "stalled"),
            ServiceReq::PrintRange => self.fail_print_job("stalled"),
            req => {
                if let ServiceReq::ShareDel { name, direction: ShareDelDirection::HostToGuest } = &req {
                    if let Some(share) = self.share.as_mut() {
                        share.engine.on_guest_delete_unanswered(name);
                    }
                }
                let req = rewind_agent_update_put(rewind_share_put_for_retransmit(req));
                self.queue.push_front(rewind_clip_image_push(req));
                return "retransmit";
            }
        }
        "dropped"
    }
    pub(super) fn note_service_overdue(&mut self, now: Instant) -> Option<&'static str> {
        let (req, sent_at) = self.in_flight.as_mut()?;
        if now.duration_since(*sent_at) < SERVICE_OVERDUE_INTERVAL {
            return None;
        }
        // Re-anchor the reporting interval while retaining the request. This
        // is an overdue heartbeat, not permission to violate lockstep.
        *sent_at = now;
        Some(req_kind(req))
    }
    #[cfg(test)]
    pub(super) fn service_req_line(&mut self, req: &ServiceReq, now: Instant) -> Option<&str> {
        self.write_service_req_line(req, now)
            .then_some(self.service_line_scratch.as_str())
    }
    pub(super) fn write_service_req_line(&mut self, req: &ServiceReq, now: Instant) -> bool {
        self.service_line_scratch.clear();
        match req {
            ServiceReq::ClipPoll => {
                self.last_clip_poll = Some(now);
                let verb = if self.clip_files {
                    "CLIPXF\n"
                } else if self.clip_html {
                    "CLIPXH\n"
                } else if self.clip_images.is_some() {
                    "CLIPX\n"
                } else {
                    "CLIPGET\n"
                };
                self.service_line_scratch.push_str(verb);
                true
            }
            ServiceReq::ClipCaps => {
                self.service_line_scratch.push_str("CLIPCAPS PUSH\n");
                true
            }
            ServiceReq::ClipImagePush(_) | ServiceReq::ClipImagePull { .. } => {
                self.write_clip_image_line(req)
            }
            ServiceReq::ClipFilesPull { .. } => self.write_clip_files_line(),
            ServiceReq::ClipFilesPush(push) => self.write_clip_files_push_line(push, now),
            ServiceReq::ClipFilesAbort => {
                self.service_line_scratch.push_str("LPUTABORT\n");
                true
            }
            ServiceReq::ClipPush(text, html) => {
                let verb = if html.is_some() { "CLIPSETH " } else { "CLIPSET " };
                self.service_line_scratch.push_str(verb);
                to_guest_crlf_into(text, &mut self.clip_crlf_scratch);
                base64_encode_into(
                    self.clip_crlf_scratch.as_bytes(),
                    &mut self.service_line_scratch,
                );
                if let Some(html) = html {
                    self.service_line_scratch.push(' ');
                    self.service_line_scratch.push_str(html);
                }
                self.service_line_scratch.push('\n');
                true
            }
            ServiceReq::Ctl(command) => self.write_ctl_wire_line(command),
            ServiceReq::Ping => {
                self.service_line_scratch.push_str("PING\n");
                true
            }
            ServiceReq::ShareLs => {
                let Some(share) = self.share.as_mut() else {
                    return false;
                };
                share.last_poll = Some(now);
                if let Some(number) = share.copy_number {
                    let _ = write!(self.service_line_scratch, "LSCOPY {number} ");
                    base64_encode_into(share.guest_dir.as_bytes(), &mut self.service_line_scratch);
                    self.service_line_scratch.push('\n');
                    return true;
                }
                self.service_line_scratch.push_str("LSR ");
                base64_encode_into(share.guest_dir.as_bytes(), &mut self.service_line_scratch);
                share.listing_same.write_lsr_gen(&mut self.service_line_scratch);
                if share.engine.to_windows_only() {
                    self.service_line_scratch.push_str(" keepcopy");
                } else if share.guest_notices {
                    self.service_line_scratch.push_str(" notify");
                    share.guest_changed = false;
                }
                self.service_line_scratch.push('\n');
                true
            }
            ServiceReq::ShareGet { name } => {
                // A file the listing shows larger than a range needs room on the Mac first.
                let listed = self.share.as_ref().and_then(|share| share.engine.listed_file(name));
                if let Some((size, _)) = listed.filter(|(size, _)| *size > SHARE_RANGE_BYTES) {
                    if self.share_space_refuses(name, size) {
                        return false;
                    }
                }
                self.write_share_range_line(name, 0)
            }
            ServiceReq::ShareRange { name, offset } => self.write_share_range_line(name, *offset),
            ServiceReq::ShareBigPut(step) => self.write_big_put_line(step),
            ServiceReq::SharePut {
                name,
                bytes,
                phase,
                mtime_ms,
                ..
            } => {
                let Some(share) = self.share.as_ref() else {
                    return false;
                };
                write_share_guest_path_into(
                    share,
                    name,
                    &mut self.share_guest_path_scratch,
                );
                let verb = match phase {
                    SharePutPhase::Legacy => "PUT ",
                    SharePutPhase::Beg => "PUTBEG ",
                    SharePutPhase::Chunk | SharePutPhase::End => return false,
                };
                let chunk = SHARE_PUT_DATA_CHUNK_BYTES;
                let line = &mut self.service_line_scratch;
                line.push_str(verb);
                base64_encode_into(self.share_guest_path_scratch.as_bytes(), line);
                if *phase == SharePutPhase::Legacy {
                    line.push(' ');
                    base64_encode_into(bytes, line);
                } else {
                    let _ = write!(line, " {} {}", bytes.len(), bytes.len().div_ceil(chunk));
                }
                if let Some(mtime_ms) = mtime_ms {
                    let _ = write!(line, " {mtime_ms}");
                    write_put_guest_version(share, name, line);
                }
                line.push('\n');
                true
            }
            ServiceReq::ShareDel { name, direction } => match direction {
                ShareDelDirection::HostToGuest => self.write_share_delete_wire(name),
                ShareDelDirection::GuestToHost => {
                    self.handle_share_delete(name, *direction, now);
                    false
                }
            },
            ServiceReq::TimeSync => {
                self.write_time_resync_line(now);
                true
            }
            ServiceReq::Drop(req) => {
                write_drop_wire_line(req, &mut self.service_line_scratch);
                true
            }
            ServiceReq::FileOut(req) => self.write_file_out_line(req),
            ServiceReq::AgentUpdate(step) => self.write_agent_update_line(step),
            ServiceReq::PrintRange => self.write_print_range_line(),
            ServiceReq::PrintDel { path } => self.write_print_del_line(path),
        }
    }
    /// Retain the original Mac stat across publish retries. A fresh stat would take a
    /// concurrent Mac save for the version a failed GET was supposed to replace.
    pub(super) fn prune_fetch_guards(&mut self) {
        let mut live = HashSet::new();
        for req in self.queue.iter().chain(self.in_flight.iter().map(|(req, _)| req)) {
            if let ServiceReq::ShareGet { name } | ServiceReq::ShareRange { name, .. } = req {
                live.insert(name.clone());
            }
        }
        if let Some(share) = self.share.as_mut() {
            if let Some(BigTransfer::Get(get)) = share.big.as_ref() { live.insert(get.name.clone()); }
            share.fetch_mac.retain(|name, _| live.contains(name) || share.engine.host_write_pending(name));
        }
    }

    /// Whether any queued OR in-flight request satisfies `pred`.
    pub(super) fn any_pending(&self, pred: impl Fn(&ServiceReq) -> bool) -> bool {
        if let Some((req, _)) = self.in_flight.as_ref() {
            if pred(req) {
                return true;
            }
        }
        self.queue.iter().any(pred)
    }
    pub(super) fn share_pending(&self) -> bool {
        self.any_pending(is_share_req) || self.big_share_active()
    }
    pub(super) fn complete_in_flight(&mut self) {
        self.in_flight = None;
        self.prune_fetch_guards();
    }
    /// Poll the control file (throttled) and turn appended lines into Ctl
    /// requests. A missing file means no commands yet (silent retry).
    pub(super) fn drain_ctl(&mut self, now: Instant) {
        let due = super::ctl_wake::take_ctl_changed()
            || self
                .ctl_last_poll
                .is_none_or(|t| now.duration_since(t) >= CTL_POLL_INTERVAL);
        if self.ctl_path.is_none() || !due {
            return;
        }
        self.ctl_last_poll = Some(now);
        self.ingest_ctl();
    }
    /// Read newly-appended control-file bytes from the saved offset and frame
    /// them into Ctl commands. A shrunk file (truncation/rewrite) resets the
    /// offset to 0 so fresh content isn't skipped. Split from the poll cadence
    /// so it is unit-testable without a clock.
    pub(super) fn ingest_ctl(&mut self) {
        let Some(path) = self.ctl_path.as_deref() else {
            return;
        };
        match std::fs::metadata(path) {
            Ok(meta) if meta.len() < self.ctl_offset => {
                self.ctl_offset = 0;
                self.ctl_framer = LineFramer::new();
            }
            Ok(_) => {}
            // Missing/unreadable: no commands yet. Silent retry, no error spam.
            Err(_) => return,
        }
        if !read_ctl_appended_into(path, self.ctl_offset, &mut self.ctl_read_scratch)
            || self.ctl_read_scratch.is_empty()
        {
            return;
        }
        self.ctl_offset += self.ctl_read_scratch.len() as u64;
        self.ctl_line_scratch.clear();
        let oversized = self.ctl_framer.push_bounded_into(
            &self.ctl_read_scratch,
            &mut self.ctl_line_scratch,
            MAX_CTL_COMMAND_BYTES,
        );
        if oversized > 0 {
            eprintln!("BVAGENT CTL rejected reason=command_too_long count={oversized}");
        }
        self.ctl_read_scratch.clear();
        let mut stopping = false;
        let mut clip_switch = None;
        let mut file_outs = Vec::new();
        for line in self.ctl_line_scratch.drain(..) {
            let command = line.trim();
            if let Some(request) = command.strip_prefix("BVDROP ") {
                self.drops.submit(request);
            } else if command == "BVUPDATE STARTAPPS" {
                // Local startup hint only. Never forward a launch to the old agent.
                if let Some(update) = self.agent_update.as_mut() {
                    update.app_waiting = true;
                }
            } else if let Some(request) = command.strip_prefix("BVDRAGOUT ") {
                file_outs.push(request.to_owned());
            } else if let Some(on) = super::clip_switch::clip_switch(command) {
                // The app's "Share clipboard" while Windows runs; the last one read counts.
                clip_switch = Some(on);
            } else if let Some(spec) = net_forward_spec(command) {
                // The NAT's, not Windows': the forwards the app set while Windows runs.
                bridgevm_hvf::net_nat::request_forwards(bridgevm_hvf::net_nat::parse_forwards(spec));
            } else if !command.is_empty()
                && super::service_queue::has_foreground_capacity(&self.queue)
            {
                stopping |= self.agent_update.as_mut().is_some_and(|update| {
                    update.note_ctl_command(command);
                    update.stop_requested
                });
                self.queue.push_back(ServiceReq::Ctl(command.to_string()));
            } else if !command.is_empty() {
                eprintln!("BVAGENT CTL rejected reason=queue_full");
            }
        }
        for request in file_outs {
            self.submit_file_out(&request);
        }
        if let Some(on) = clip_switch {
            self.switch_clipsync(on);
        }
        if stopping {
            self.stop_agent_update(Instant::now());
        }
    }
    /// Route a guest reply in service mode by the in-flight request kind. Only
    /// the in-flight request is completed; unrelated lines are ignored and the
    /// request stays in-flight until its matching reply. A re-emitted READY is
    /// the explicit agent-restart resynchronization point.
    pub(super) fn handle_service_reply_with_sender(
        &mut self,
        line: &str,
        now: Instant,
        send: &mut dyn FnMut(&[u8]),
    ) {
        if let Some(hostname) = line.strip_prefix("READY ") {
            self.resync_after_agent_restart(hostname, now);
            return;
        }
        // A notice can arrive between replies while a different folder is
        // active. Ask for the usual listing, including its conflict checks.
        if line == "SHARECHANGED" {
            for share in self.share.iter_mut().chain(&mut self.waiting_shares) {
                if share.guest_notices {
                    share.guest_changed = true;
                }
            }
            return;
        }
        // The guest clipboard changed (CLIPCAPS PUSH). The agent writes this only
        // between replies, before it reads our next request, so a poll already
        // queued or on the wire sees the change.
        if line == "CLIPCHANGED" {
            // A file copy that failed reads the same when copied again: a new copy.
            let failed = self.last_synced.files_failed.take();
            if failed.is_some() && failed == self.last_synced.files {
                self.last_synced.files = None;
                self.last_synced.guest_reply = None;
            }
            if self.clipsync && !self.any_pending(|req| matches!(req, ServiceReq::ClipPoll)) {
                self.queue.push_back(ServiceReq::ClipPoll);
            }
            return;
        }
        if let Some(line) = super::guest_link::pointer_line(line) {
            println!("{line}");
            return;
        }
        // A Windows link for the Mac browser (guest_link.rs), a finished print job
        // (print_jobs.rs) and a window change (window_protocol.rs), written like CLIPCHANGED.
        if self.guest_link(line) || self.print_job_announced(line) || self.windows_changed(line) {
            return;
        }
        // The print job under way comes in GETRANGE replies of its own.
        if self.handle_print_line(line) {
            return;
        }
        // A large shared-folder copy takes its own GETBEG/GETCHUNK/GETEND (share_big.rs), as
        // does a large clipboard file copy (clip_files.rs).
        if self.handle_file_out_line(line, now) || self.handle_big_get_line(line, now) || self.handle_clip_files_range_line(line, now) {
            return;
        }
        if matches!(
            self.in_flight.as_ref().map(|(req, _)| req),
            Some(
                ServiceReq::Ctl(_)
                    | ServiceReq::ShareGet { .. }
                    | ServiceReq::ClipImagePull { .. }
                    | ServiceReq::ClipFilesPull { .. }
            )
        ) && self.take_get_fragment(line)
        {
            return;
        }

        let Some((req, sent)) = self.in_flight.as_ref() else {
            return;
        };
        // Windows kept an unsynced edit beside the original. This is not a PUT acknowledgement.
        if let Some(leaf) = line.strip_prefix("SHARECOPY ") {
            if matches!(
                req,
                ServiceReq::SharePut { phase: SharePutPhase::Legacy | SharePutPhase::End, .. }
                    | ServiceReq::ShareBigPut(BigPutStep::End { .. })
            ) && leaf.len() <= 1024 && base64_decode(leaf).is_ok() {
                if let Some(copy) = self.share.as_ref().filter(|s| s.copy_number.is_some()) {
                    println!("BVAGENT SHARE guest-copy {leaf} root={}", copy.guest_dir);
                } else {
                    println!("BVAGENT SHARE guest-copy {leaf}");
                }
            }
            return;
        }
        match req {
            ServiceReq::ClipPoll => self.handle_clip_poll_reply(line, now),
            ServiceReq::ClipPush(text, _) => {
                let guest_bytes = to_guest_crlf_len(text);
                self.handle_clip_push_reply(line, guest_bytes, now);
            }
            ServiceReq::ClipCaps => self.handle_clip_caps_reply(line, now),
            ServiceReq::ClipImagePush(_) => self.handle_clip_image_push_reply(line, now, send),
            ServiceReq::ClipImagePull { .. } => self.handle_clip_image_pull_reply(line, now),
            ServiceReq::ClipFilesPull { .. } => self.handle_clip_files_pull_reply(line, now),
            ServiceReq::ClipFilesPush(_) => self.handle_clip_files_push_reply(line, now, send),
            ServiceReq::ClipFilesAbort => self.handle_clip_files_abort_reply(line),
            ServiceReq::Ctl(command) => {
                let command = command.clone();
                if self.display_verb_refused(line, &command, now)
                    || self.handle_clip_paste_reply(&command, line, send)
                {
                    return;
                }
                if let ReplyProgress::Complete = self.handle_reply_line(line, &command) {
                    self.complete_in_flight();
                }
            }
            ServiceReq::Ping => {
                if line == "PONG" {
                    self.complete_in_flight();
                }
            }
            ServiceReq::ShareLs => {
                if let Some(share) = self.share.as_mut().filter(|s| s.guest_notices) {
                    share.last_listing_cost = now.duration_since(*sent);
                }
                self.handle_share_listing_reply(line);
            }
            ServiceReq::ShareGet { name } | ServiceReq::ShareRange { name, .. } => {
                let name = name.clone();
                self.handle_share_get_reply(&name, line, now);
            }
            ServiceReq::SharePut { .. } => self.handle_share_put_reply_with_sender(line, now, send),
            ServiceReq::ShareBigPut(_) => self.handle_big_put_reply(line, now),
            ServiceReq::ShareDel { name, direction } => {
                let (name, direction) = (name.clone(), *direction);
                self.handle_share_delete_reply(&name, direction, line, now);
            }
            ServiceReq::TimeSync => self.handle_time_resync_reply(line),
            ServiceReq::Drop(_) => self.handle_drop_reply(line, now),
            ServiceReq::AgentUpdate(_) => self.handle_agent_update_reply_with_sender(line, now, send),
            // Their replies were taken above.
            ServiceReq::PrintRange | ServiceReq::FileOut(_) => {}
            ServiceReq::PrintDel { .. } => self.handle_print_del_reply(line),
        }
    }

    fn handle_share_delete_reply(
        &mut self,
        name: &str,
        direction: ShareDelDirection,
        line: &str,
        now: Instant,
    ) {
        if line == "OK DEL changed" {
            if let Some(share) = self.share.as_mut() {
                share.engine.on_guest_delete_changed(name);
                share.listing_same.forget();
                share.forget_host_walk();
            }
            println!("BVAGENT SHARE del-skipped {name} guest-changed");
        } else if line.starts_with("OK DEL") {
            if direction == ShareDelDirection::HostToGuest {
                if let Some(share) = self.share.as_mut() {
                    share.engine.on_guest_deleted(name);
                }
                println!("BVAGENT SHARE del host->guest {name} t={}", self.t_ms(now));
            }
        } else if line.starts_with("ERR") {
            println!("BVAGENT SHARE del-error {name} {line}");
        } else {
            return;
        }
        self.complete_in_flight();
    }
}
