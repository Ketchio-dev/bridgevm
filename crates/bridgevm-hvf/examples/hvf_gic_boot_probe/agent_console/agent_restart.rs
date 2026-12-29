//! A re-emitted READY is the agent-restart resynchronization point.

use super::*;

fn reapplied_after_restart(command: &str) -> bool {
    command == super::dns_flush::DNS_FLUSH_COMMAND
        || super::desktop_switch::is_desktop_switch_command(command)
        || super::desktop_scale::is_desktop_scale_command(command)
}

impl AgentConsoleHarness {
    pub(super) fn resync_after_agent_restart(&mut self, hostname: &str, now: Instant) {
        println!("BVAGENT re-READY {hostname} t={}", self.t_ms(now));
        // A fresh guest agent cannot complete the previous process's
        // request. READY is therefore the only honest resynchronization
        // point at which the old wire slot may be released.
        match self.in_flight.take() {
            // An unconfirmed push may not have landed, so the guest's text is
            // re-learned.
            Some((push @ ServiceReq::ClipPush(..), _)) => {
                self.last_synced.rebaseline = true;
                let is_push = |req: &ServiceReq| matches!(req, ServiceReq::ClipPush(..));
                if !self.queue.iter().any(is_push) {
                    self.queue.push_front(push);
                }
            }
            // The old agent may have truncated the file before it stopped.
            // Resend it, so that copy ends as a write or a refusal and is
            // never taken for a guest edit.
            Some((put @ ServiceReq::SharePut { .. }, _)) => {
                self.queue.push_front(rewind_share_put_for_retransmit(put));
            }
            // Like a text push: re-learn the guest, resend from the first PUTBEG
            // unless a newer copy waits.
            Some((push @ (ServiceReq::ClipImagePush(_) | ServiceReq::ClipFilesPush(_)), _)) => {
                self.last_synced.rebaseline = true;
                if !self.clip_push_pending() {
                    self.queue.push_front(rewind_clip_image_push(push));
                }
            }
            // The next CLIPX announces the image again; fetch it then.
            Some((ServiceReq::ClipImagePull { .. }, _)) => self.last_synced.image = None,
            Some((ServiceReq::TimeSync, _)) => self.requeue_time_resync(),
            // A desktop mode, a scale or a DNS flush is safe to apply twice,
            // and a lost one leaves the guest wrong until the next change.
            Some((ServiceReq::Ctl(command), _)) if reapplied_after_restart(&command) => {
                if !self.ctl_queued(&command) {
                    self.queue.push_front(ServiceReq::Ctl(command));
                }
            }
            Some((ServiceReq::AgentUpdate(step), _)) => self.agent_update_interrupted(step, now),
            Some((ServiceReq::FileOut(req), _)) => self.abort_file_out(Some(req), "agent-restarted"),
            _ => {}
        }
        // A large file push between its steps starts over too; the new agent holds no
        // temporary, so no LPUTABORT is owed.
        self.queue.retain(|req| !matches!(req, ServiceReq::ClipFilesAbort));
        for req in self.queue.iter_mut() {
            if let ServiceReq::ClipFilesPush(push) = req {
                self.last_synced.rebaseline |= push.holds_guest_file();
                push.rewind();
            }
        }
        // A guest file copy starts over: the next CLIPXF announces it again.
        if self.clip_files_stage.pull.is_some() {
            self.abandon_files_pull();
            self.last_synced.files = None;
        }
        // The new agent holds no open drop file; end the job instead of guessing its state.
        self.fail_drop("agent-restarted", now);
        self.queue.retain(|req| !matches!(req, ServiceReq::FileOut(_)));
        self.abort_file_out(None, "agent-restarted");
        // Nor a large shared-folder copy's place (share_big.rs). A print job under way is announced
        // again by the new agent (print_jobs.rs).
        self.abort_big_share("agent-restarted", now);
        self.print_agent_restarted();
        self.get_accum = None;
        // The shared folder may have been renamed or replaced while no agent looked. First a listing,
        // which also tells the new agent the folder (a PUT makes any other missing one). It and the
        // next scan plan again what the old folder's listing did.
        for share in &mut self.waiting_shares {
            share.engine.for_pass().note_guest_root_lost();
            share.host_actions.clear();
            share.last_poll = None;
        }
        if let Some(share) = self.share.as_mut() {
            share.engine.for_pass().note_guest_root_lost();
            share.host_actions.clear();
            if share.engine.to_windows_only() {
                // Replan the upload after the new agent confirms it can keep a Windows copy.
                share.held_put = None;
                self.queue.retain(|req| !is_share_req(req));
            }
            self.queue
                .retain(|req| !matches!(req, ServiceReq::ShareLs | ServiceReq::ShareGet { .. } | ServiceReq::ShareDel { .. }));
            self.queue.push_front(ServiceReq::ShareLs);
        }
        self.prune_fetch_guards();
        self.out_accum = None;
        self.note_agent_ready(hostname, now);
        // The new agent answers CLIPCAPS before any other request, and sends no
        // change notices until it has.
        self.clip_push = false;
        if self.clipsync {
            // A Windows sign-out ends the agent and empties the clipboard. Start over as
            // at startup: nothing is known of the guest's, and the Mac's copy goes again.
            self.restart_clip_sync();
        }
        self.resume_link_watch();
        self.resume_app_windows();
        self.resume_print_watch();
    }
}
