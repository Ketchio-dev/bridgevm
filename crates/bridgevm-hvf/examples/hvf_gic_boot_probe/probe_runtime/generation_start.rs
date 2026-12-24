//! Start one guest boot against the VM and services borrowed from the probe.
//! The secondaries and watchdog start first, vCPU0's wakes last.

use super::{
    input_control_wake, BootAutomation, BootGeneration, Probe,
};
use crate::*;

impl BootGeneration {
    pub(super) unsafe fn start(probe: &mut Probe<'_>) -> Self {
        let (config, vcpu, supervision) = (probe.config, probe.vcpu, probe.supervision);
        let secondary_vcpus = (config.smp_cpus > 1).then(|| {
            let controls = (1..config.smp_cpus).map(|index| Arc::new(VcpuControl::new(index)));
            let shared = SecondaryShared {
                shutdown: AtomicBool::new(false),
                terminal: SecondaryTerminalSignal::new(),
                controls: controls.collect(),
                primary_vcpu: vcpu,
                ram_base: probe.ram as usize,
                ram_size: config.ram_size,
                platform: Arc::clone(probe.platform),
                pre_run_drain_pending: AtomicBool::new(true),
                max_exits: config.max_exits,
            };
            SecondaryVcpuSet::spawn(shared)
        });
        let watchdog_generation = &supervision.watchdog_generation;
        let boot_generation = begin_watchdog_generation(watchdog_generation);
        let pointer_deadline_wake = input_control_wake::PointerDeadlineWake::new(
            vcpu,
            (watchdog_generation, boot_generation),
        );
        let watchdog_fired = Arc::new(AtomicBool::new(false));
        if config.watchdog_enabled {
            spawn_boot_watchdog(
                vcpu,
                config.watchdog_ms,
                Arc::clone(watchdog_generation),
                boot_generation,
                Arc::clone(&watchdog_fired),
            );
        }
        let automation = BootAutomation::start(probe, pointer_deadline_wake);
        Self {
            secondary_vcpus,
            watchdog_fired,
            automation,
            unimpl: BTreeMap::new(),
            drain: InterruptDrain::default(),
            exits: 0,
            vtimer_exits: 0,
            surplus_canceled_exits: 0,
            psci_calls: 0,
            last_pc: 0,
            requested_system_reset: false,
            pause_requested: false,
            suspend_requested: false,
            save_requested: None,
            cpu0_offset_version: 0,
        }
    }
}

impl BootAutomation {
    /// The rest of the boot's setup, vCPU0's wakes last.
    unsafe fn start(
        probe: &mut Probe<'_>,
        pointer_deadline_wake: input_control_wake::PointerDeadlineWake,
    ) -> Self {
        let vcpu = probe.vcpu;
        let scripted_input = ScriptedInput::all_from_env();
        let ramfb_sample_loop = RamfbSampleLoop::from_env();
        let live_display_exporter = LiveDisplayExporter::from_env();
        let setup_input_host_wake = SetupInputHostWake::new();
        // The agent console runs on VM time, from this boot's start (boot_clocks).
        let boot_started = crate::boot_clocks::agent_origin(&crate::boot_clocks::Live);
        let boot_timer = BootTimer::from_env();
        let services = &mut *probe.services;
        let agent_harness = AgentConsoleHarness::from_env(boot_started).map(|mut harness| {
            harness.share_agent_survives_battery(&services.agent_survives_battery);
            harness
        });
        let automation_always_check = !scripted_input.is_empty()
            || agent_harness
                .as_ref()
                .is_some_and(AgentConsoleHarness::per_exit_tick_needed);
        let gate = AutomationGate::new(automation_always_check);
        // Host-driven vCPU0 work with no wake of its own: without a steady
        // waker the main loop sleeps in hv_vcpu_run while the desktop idles
        // and its tick starves (see ServiceWake docs). BOOT_TIMER uses a
        // wake no slower than 250 ms and honors a shorter requested RAMFB
        // interval. These sources deliberately do not force the automation
        // block's platform mutex on every CPU0 exit. ensure_started is
        // idempotent, so re-entering here after a guest reboot is fine.
        // The agent service ticks on its own thread and needs none.
        // A guest halted at a KD breakpoint makes no exits, so the bridge needs
        // a wake to keep its bytes moving.
        let interval = boot_timer
            .service_wake_interval()
            .or_else(|| live_display_exporter.enabled().then_some(Duration::from_millis(250)))
            .or_else(|| services.kd_serial_bridge.is_some().then_some(Duration::from_millis(2)));
        if let Some(interval) = interval {
            services.agent_service_wake.ensure_started(vcpu, interval);
        }
        let agent_console = agent_harness.map(|harness| {
            services
                .agent_service_wake
                .spawn_service(vcpu, harness, probe.platform)
        });
        services.input_control_wake.ensure_started(vcpu);
        // A finished NVMe flush completes at the next pre-run drain: run one now.
        // (vCPU0's live handle; the call only asks it to leave hv_vcpu_run.)
        let _ = bridgevm_hvf::nvme::FLUSH_DONE_HOOK.set(Box::new(move || {
            hv_vcpus_exit(&vcpu, 1);
        }));
        // A NAT host socket has data for the guest: vCPU0's drain polls it.
        let _ = bridgevm_hvf::net_nat::NET_RX_HOOK.set(Box::new(move || {
            hv_vcpus_exit(&vcpu, 1);
        }));
        if let Some(state) = services.gpu_vblank_wake_state.as_ref() {
            services
                .gpu_vblank_wake
                .ensure_started(vcpu, Arc::clone(state));
        }
        Self {
            scripted_input,
            pointer_deadline_wake,
            gate,
            serial_stop_scans: SerialStopScans::default(),
            no_bootable_disk: NoBootableDisk::default(),
            ramfb_sample_loop,
            live_display_exporter,
            setup_input_host_wake,
            boot_timer,
            agent_console,
        }
    }
}
