//! Shared vCPU lifecycle, automation, and pre-run coordination.

use crate::*;

pub(crate) struct VcpuControl {
    pub(crate) state: Mutex<PsciState>,
    pub(crate) condvar: Condvar,
    pub(crate) entry: AtomicU64,
    pub(crate) context: AtomicU64,
    /// Set for a CPU that was on when the VM was suspended (suspend.rs).
    pub(crate) resume: Mutex<Option<crate::suspend::SecondaryResume>>,
    /// Live HVF handle published by the secondary thread. The mutex is also
    /// the handle-lifetime barrier: shutdown holds it while requesting an
    /// exit, and the owner clears it before dropping `HvVcpuGuard`.
    pub(crate) vcpu: Mutex<Option<HvVcpuT>>,
    pub(crate) exits: AtomicU64,
    pub(crate) run_error: AtomicBool,
    pub(crate) mpidr: u64,
    pub(crate) index: u64,
}

impl VcpuControl {
    pub(crate) fn new(index: u64) -> Self {
        Self {
            state: Mutex::new(PsciState::Off),
            condvar: Condvar::new(),
            entry: AtomicU64::new(0),
            context: AtomicU64::new(0),
            resume: Mutex::new(None),
            vcpu: Mutex::new(None),
            exits: AtomicU64::new(0),
            run_error: AtomicBool::new(false),
            mpidr: 0x8000_0000 | machine::cpu_mpidr(index),
            index,
        }
    }
    /// Turn this CPU on with a suspended CPU's registers.
    pub(crate) fn resume_with(&self, resume: crate::suspend::SecondaryResume) {
        *self.resume.lock().expect("secondary resume mutex") = Some(resume);
        *self.state.lock().expect("secondary vCPU state mutex") = PsciState::OnPending;
        self.condvar.notify_all();
    }
    pub(crate) fn publish_vcpu(&self, vcpu: HvVcpuT) {
        let mut published = self.vcpu.lock().expect("secondary vCPU handle mutex");
        assert!(
            published.replace(vcpu).is_none(),
            "secondary vCPU{} handle published twice",
            self.index
        );
    }
    pub(crate) fn withdraw_vcpu(&self, vcpu: HvVcpuT) {
        let mut published = self.vcpu.lock().expect("secondary vCPU handle mutex");
        assert_eq!(
            *published,
            Some(vcpu),
            "secondary vCPU{} handle withdrawal mismatch",
            self.index
        );
        *published = None;
    }
    pub(crate) fn with_published_vcpu<R>(&self, action: impl FnOnce(HvVcpuT) -> R) -> Option<R> {
        // Cleanup must still join other owners if an owner poisoned this lock.
        let published = self
            .vcpu
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let vcpu = (*published)?;
        Some(action(vcpu))
    }
    pub(crate) fn request_exit_if_published(&self) {
        // Keep the publication lock held across the synchronous request. The
        // owner cannot withdraw and destroy this handle until the call returns.
        let _ = self.with_published_vcpu(|vcpu| unsafe { hv_vcpus_exit(&vcpu, 1) });
    }

    /// Wake an owner parked in PSCI Off. Shutdown is already published; taking
    /// the state lock waits until the owner has released it into
    /// `Condvar::wait`, so the wake cannot be lost. A poisoned lock still wakes
    /// the owner: every one must be joined.
    pub(crate) fn notify_shutdown(&self) {
        let _state = self
            .state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        self.condvar.notify_all();
    }

    /// Print why this vCPU stops for good, then stop the primary with it.
    /// Published before the wake, so the primary's next exit sees it.
    pub(crate) fn fail(&self, primary_vcpu: HvVcpuT, why: std::fmt::Arguments<'_>) {
        println!("secondary vCPU{} {why}", self.index);
        self.run_error.store(true, Ordering::SeqCst);
        // SAFETY: the primary owns this handle until all secondaries are joined.
        unsafe { hv_vcpus_exit(&primary_vcpu, 1) };
    }
}

/// What the primary and every secondary share during one boot.
pub(crate) struct SecondaryShared {
    pub(crate) shutdown: AtomicBool,
    pub(crate) terminal: SecondaryTerminalSignal,
    pub(crate) controls: Vec<Arc<VcpuControl>>,
    pub(crate) primary_vcpu: HvVcpuT,
    pub(crate) ram_base: usize,
    pub(crate) ram_size: usize,
    pub(crate) platform: Arc<Mutex<VirtPlatform>>,
    /// A secondary's MMIO asks for one pre-run drain.
    pub(crate) pre_run_drain_pending: AtomicBool,
    pub(crate) max_exits: u64,
}

pub(crate) struct SecondaryVcpuSet {
    pub(crate) shared: Arc<SecondaryShared>,
    pub(crate) handles: Vec<JoinHandle<()>>,
}

#[derive(Debug, Default)]
pub(crate) struct SecondaryVcpuStopResult {
    pub(crate) exit_counts: Vec<(u64, u64)>,
    pub(crate) run_error: bool,
}

/// Carries a terminal PSCI request made by any secondary vCPU back to the
/// primary run loop. PSCI permits SYSTEM_OFF/SYSTEM_RESET on any online CPU;
/// terminating only the calling secondary leaves CPU0 and the VM alive.
pub(crate) struct SecondaryTerminalSignal {
    pub(crate) function: AtomicU64,
}

impl SecondaryTerminalSignal {
    pub(crate) const fn new() -> Self {
        Self {
            function: AtomicU64::new(0),
        }
    }
    pub(crate) fn record(&self, function: u64) -> bool {
        let function = function & 0xffff_ffff;
        debug_assert!(psci_terminal_action(function).is_some());
        self.function
            .compare_exchange(0, function, Ordering::SeqCst, Ordering::SeqCst)
            .is_ok()
    }
    pub(crate) fn action(&self) -> Option<PsciTerminalAction> {
        psci_terminal_action(self.function.load(Ordering::SeqCst))
    }
}

pub(crate) struct AutomationGate {
    pub(crate) always_check: bool,
    pub(crate) serial_dirty: bool,
}

impl AutomationGate {
    pub(crate) const fn new(always_check: bool) -> Self {
        Self {
            always_check,
            serial_dirty: true,
        }
    }
    pub(crate) fn mark_serial_output_dirty(&mut self) {
        self.serial_dirty = true;
    }
    pub(crate) fn should_check(&self, automation_tick_canceled: bool) -> bool {
        self.always_check || automation_tick_canceled || self.serial_dirty
    }
    pub(crate) fn note_checked(&mut self) {
        if !self.always_check {
            self.serial_dirty = false;
        }
    }
}

impl SecondaryVcpuSet {
    pub(crate) fn spawn(shared: SecondaryShared) -> Self {
        // Own each handle as soon as it is spawned: a later spawn failure
        // unwinds through this set and joins the already-started owners.
        let mut set = Self {
            shared: Arc::new(shared),
            handles: Vec::new(),
        };
        for control in &set.shared.controls {
            let control = Arc::clone(control);
            let shared = Arc::clone(&set.shared);
            let handle = thread::Builder::new()
                .name(format!("bridgevm-hvf-vcpu{}", control.index))
                .spawn(move || {
                    raise_vcpu_qos();
                    let _membership = crate::frame_workgroup::join();
                    secondary_vcpu_thread(&control, &shared)
                })
                .expect("spawn secondary vCPU thread");
            set.handles.push(handle);
        }
        set
    }

    /// The secondary, if any, that failed; the primary stops with it.
    pub(crate) fn failed_cpu(&self) -> Option<u64> {
        let mut controls = self.shared.controls.iter();
        let failed = controls.find(|control| control.run_error.load(Ordering::SeqCst))?;
        Some(failed.index)
    }

    fn join_owners(&mut self) -> thread::Result<()> {
        if self.handles.is_empty() {
            return Ok(());
        }
        self.shared.shutdown.store(true, Ordering::SeqCst);
        for control in &self.shared.controls {
            control.notify_shutdown();
        }
        for control in &self.shared.controls {
            control.request_exit_if_published();
        }
        // Interpret failures only after every owner is joined. An early panic
        // must not detach later owners while the caller tears down guest RAM.
        let mut outcome = Ok(());
        for handle in std::mem::take(&mut self.handles) {
            outcome = outcome.and(handle.join());
        }
        outcome
    }

    /// A panicked owner is a fatal run error like any other, not a panic of
    /// the stop path: the stop save (UEFI vars, final F_FULLFSYNC) still runs.
    pub(crate) fn shutdown_and_join(mut self) -> SecondaryVcpuStopResult {
        let panicked = self.join_owners().is_err();
        if panicked {
            // The panic hook already logged the message.
            println!("secondary vCPU thread panicked; stopping the VM");
        }
        let controls = self.shared.controls.iter();
        SecondaryVcpuStopResult {
            exit_counts: controls
                .map(|control| (control.index, control.exits.load(Ordering::SeqCst)))
                .collect(),
            run_error: panicked || self.failed_cpu().is_some(),
        }
    }
}

impl Drop for SecondaryVcpuSet {
    fn drop(&mut self) {
        // A primary panic may already be unwinding. Join every owner, but leave
        // panic reporting to the explicit stop path rather than double-panicking.
        let _ = self.join_owners();
    }
}

impl SecondaryVcpuStopResult {
    /// A failure may be published after CPU0 accepted PSCI SYSTEM_RESET, so the
    /// joined result decides before any reboot. A primary error already chosen
    /// stays the stop reason.
    pub(crate) fn merge_run_error(
        &self,
        fatal_run_error: &mut bool,
        requested_reset: &mut bool,
        stop_reason: &mut String,
    ) {
        if self.run_error && !*fatal_run_error {
            *stop_reason = "secondary vCPU fatal run error".into();
        }
        *fatal_run_error |= self.run_error;
        *requested_reset &= !*fatal_run_error;
    }
}

#[cfg(test)]
#[path = "vcpu_coordination_tests.rs"]
pub(crate) mod tests;

/// User-initiated QoS for a vCPU thread: the guest's own work, which the user
/// is waiting on, still below the Mac's own interface (user-interactive). QoS
/// alone does not keep light load off the efficiency cores; a 3D VM's threads
/// also join its frame work interval (frame_workgroup.rs). A failure leaves
/// the default.
pub(crate) fn raise_vcpu_qos() {
    use libc::qos_class_t::QOS_CLASS_USER_INITIATED;
    // SAFETY: sets only the calling thread's own QoS class; no pointers.
    let status = unsafe { libc::pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0) };
    if status != 0 {
        eprintln!("vCPU thread: QoS not raised: {status}");
    }
}
