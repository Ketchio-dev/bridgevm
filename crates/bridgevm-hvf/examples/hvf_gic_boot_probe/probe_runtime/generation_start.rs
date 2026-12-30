//! Start one guest boot against the VM and services borrowed from the probe.
//! The secondaries and watchdog start first, vCPU0's wakes last.

use super::{
    input_control_wake, BootAutomation, BootGeneration, Probe,
};
use crate::agent_console::{Port, QemuGuestAgent, SpiceClipboard};
use crate::*;

impl BootGeneration {
    pub(super) unsafe fn start(probe: &mut Probe<'_>) -> Self {
        let (config, vcpu, supervision) = (probe.config, probe.vcpu, probe.supervision);
        let secondary_vcpus = (config.smp_cpus > 1).then(|| {
            let controls = (1..config.smp_cpus).map(|index| Arc::new(VcpuControl::new(index)));
            let shared = SecondaryShared {
                nested: config.platform_cfg.fdt.nested_virtualization,
                shutdown: AtomicBool::new(false),
                terminal: OnceLock::new(),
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
        if let Some(watchdog_ms) = config.watchdog_ms {
            spawn_boot_watchdog(
                vcpu,
                watchdog_ms,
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
            drain: InterruptDrain::default(),
            exits: 0,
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
        let scripted_input = ScriptedInput::from_env();
        let ramfb_sample_loop = RamfbSampleLoop::from_env();
        let live_display_exporter = LiveDisplayExporter::from_env();
        let setup_input_host_wake = SetupInputHostWake::new();
        // On VM time, like the service's ticks: its timeouts leave VM pauses out.
        let boot_started = bridgevm_hvf::vm_clock::active_now();
        let services = &mut *probe.services;
        let resumed = probe.config.suspended().is_some();
        let agent_harness = AgentConsoleHarness::from_env(boot_started, resumed).map(|mut harness| {
            harness.share_agent_survives_battery(&services.agent_survives_battery);
            harness
        });
        let gate = AutomationGate::new(scripted_input.is_some());
        // Host-driven vCPU0 work with no wake of its own: without a steady
        // waker the main loop sleeps in hv_vcpu_run while the desktop idles
        // (ServiceWake). So it does for a guest halted at a KD breakpoint,
        // whose bridge keeps moving bytes. The agent service needs none.
        let interval = live_display_exporter
            .enabled()
            .then_some(Duration::from_millis(250))
            .or_else(|| services.kd_serial_bridge.is_some().then_some(Duration::from_millis(2)));
        if let Some(interval) = interval {
            services.agent_service_wake.ensure_started(vcpu, interval);
        }
        let wake = &mut services.agent_service_wake;
        // The agent notes the control file's end before the clipboard reads the
        // file, and neither runs yet: no switch falls between them.
        let linux = probe.config.qemu_guest_agent.then(|| {
            (QemuGuestAgent::from_env(resumed), SpiceClipboard::from_env())
        });
        let (linux_agent, clipboard) = linux.map_or((None, None), |(agent, clipboard)| (agent, Some(clipboard)));
        let agent_console = if probe.config.qemu_guest_agent {
            linux_agent.map(|agent| wake.spawn_service(vcpu, agent, probe.platform, Port::Agent))
        } else {
            agent_harness.map(|harness| wake.spawn_service(vcpu, harness, probe.platform, Port::Agent))
        };
        let clipboard = clipboard
            .map(|clipboard| wake.spawn_service(vcpu, clipboard, probe.platform, Port::Clipboard));
        services.input_control_wake.ensure_started(vcpu);
        // A finished NVMe flush completes at the next pre-run drain: run one now.
        // (vCPU0's live handle; the call only asks it to leave hv_vcpu_run.)
        let _ = bridgevm_hvf::nvme::FLUSH_DONE_HOOK.set(Box::new(move || {
            hv_vcpus_exit(&vcpu, 1);
        }));
        let _ = bridgevm_hvf::virtio_fs::ANSWER_READY_HOOK.set(Box::new(move || {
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
        // Live snapshots restore their own USB layout. If the user has
        // since disabled the camera, answer old reads with black only.
        let camera = lock_platform(probe.platform, HoldSite::Automation).xhci_camera_enabled();
        Self {
            camera: camera.then(|| super::camera_feed::CameraFeed::new(probe.config.camera_app_pid)),
            scripted_input,
            pointer_deadline_wake,
            gate,
            serial_stop_scans: SerialStopScans::default(),
            no_bootable_disk: NoBootableDisk::default(),
            ramfb_sample_loop,
            live_display_exporter,
            setup_input_host_wake,
            agent_console,
            clipboard,
        }
    }
}
