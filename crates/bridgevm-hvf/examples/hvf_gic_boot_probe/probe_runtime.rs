//! The shipped VMM's run: create the VM, boot the guest (rebooting in process
//! on a guest SYSTEM_RESET), run vCPU0's exit loop on this thread, and end
//! with the stop report.
//!
//! The layers, outermost first: `run` owns the media lease; `run_vm` owns the
//! VM, vCPU0, guest RAM and vCPU0's NVMe worker; `run_boots` owns the
//! platform, the probe-lifetime services and the 'reboot loop. Each iteration
//! starts one `BootGeneration` (`generation_start`), runs it on this thread
//! (`cpu0`) and joins the secondaries before deciding whether to reboot.

#[path = "probe_runtime/boot_env.rs"]
mod boot_env;
#[path = "probe_runtime/cpu0.rs"]
mod cpu0;
#[path = "probe_runtime/generation_start.rs"]
mod generation_start;
#[path = "probe_runtime/generation_tpm.rs"]
mod generation_tpm;
#[path = "hda_service_tick.rs"]
mod hda_service_tick;
#[path = "../hvf_gic_boot_probe/input_control_wake.rs"]
mod input_control_wake;
#[path = "probe_runtime/system_reset_failure.rs"]
mod system_reset_failure;
#[cfg(feature = "venus")]
#[path = "probe_runtime/venus_work_wake.rs"]
mod venus_work_wake;
#[path = "probe_runtime/vtimer_recovery.rs"]
pub(crate) mod vtimer_recovery;

use super::*;
use crate::agent_console::ServiceThread;
use crate::boot_media_setup::attach_boot_media;
use crate::final_report::persist_and_report_stop;
use crate::gpu_queue_thread::GpuQueueThread;
use crate::gpu_unlocked_copy::configure_gpu_unlocked_copy;
use crate::guest_ram_backing::GuestRamBacking;
use crate::hvf_setup::{create_gic, create_vm};
use crate::probe_config::ProbeConfig;
use crate::probe_setup::prepare_platform;
use crate::vars_autosave::{stop_before_final_save, VarsAutosaveThread};
use crate::wake_coordinator::ClaimTally;
use boot_env::{BootTriggers, ExitTraces};
use bridgevm_hvf::nvme::NvmeIoWorker;
use bridgevm_hvf::snapshot_pair::managed::runtime::RuntimeLease;
use bridgevm_hvf::virtio_gpu::VblankWakeState;
use generation_tpm::generation_tpm;
use hda_service_tick::HdaServiceTick;
use system_reset_failure::system_reset_failure;

mod media_lease {
    use super::*;
    use bridgevm_hvf::snapshot_pair::managed::runtime::acquire;

    type Prepared = (ProbeConfig, RuntimeLease, Option<Box<dyn Tpm2Backend>>);

    /// The run's media and this generation's TPM, both owned before the VM exists.
    pub(super) fn prepare() -> Option<Prepared> {
        let mut config = ProbeConfig::from_env();
        let lease = match acquire(&mut config.media) {
            Ok(lease) => lease,
            Err(error) => {
                eprintln!("media ownership/selection refused before VM creation: {error}");
                return None;
            }
        };
        let restoring = crate::suspend::resuming();
        let data = config.swtpm_data_socket.as_deref();
        let tpm = generation_tpm(data, config.swtpm_control_socket.as_deref(), restoring)
            .map_err(|stop| println!("{stop}"))
            .ok()?;
        Some((config, lease, tpm))
    }
}

/// How the probe process ends (`probe_exit_code`).
#[derive(Default)]
struct ProbeExit {
    fatal_vcpu_run_error: bool,
    fatal_reset_error: bool,
    exit_for_recreate: bool,
}

pub(crate) fn run() -> ExitCode {
    // Before any media is leased: from here TERM ends the run through persistence.
    install_host_term_handler();
    // run.log keeps room for the disk-full pause's lines (pause_gate.rs).
    crate::pause_gate::keep_log_reserve();
    let mut probe_exit = ProbeExit::default();
    let Some((config, media_lease, tpm_backend)) = media_lease::prepare() else {
        return ExitCode::FAILURE;
    };
    // Shared with the UEFI vars saver until the stop-time save (vars_autosave.rs).
    let media_lease = Arc::new(Mutex::new(media_lease));
    // SAFETY: this thread becomes vCPU0; run_vm owns the VM, vCPU0 and the
    // guest RAM they use until it returns. The lease outlives all of them.
    unsafe { run_vm(config, &media_lease, tpm_backend, &mut probe_exit) };
    let ProbeExit {
        fatal_vcpu_run_error,
        fatal_reset_error,
        exit_for_recreate,
    } = probe_exit;
    probe_exit_code(fatal_vcpu_run_error, fatal_reset_error, exit_for_recreate)
}

/// Creates the VM, its GIC and platform, guest RAM and vCPU0 (this thread),
/// readies the first boot, then runs the boots. The locals drop in reverse:
/// vCPU0's NVMe worker, vCPU0, the guest RAM backing, then the VM; `config`
/// last of all.
unsafe fn run_vm(
    config: ProbeConfig,
    media_lease: &Arc<Mutex<RuntimeLease>>,
    tpm_backend: Option<Box<dyn Tpm2Backend>>,
    probe_exit: &mut ProbeExit,
) {
    let (media, platform_cfg, ram_size) = (&config.media, config.platform_cfg, config.ram_size);
    #[cfg(feature = "venus")]
    let use_4k_ipa = platform_cfg.devices.virtio_gpu_present
        && platform_cfg.devices.virtio_gpu_pci_device_id
            == bridgevm_hvf::pcie::VIRTIO_GPU_DEVICE_ID
        && env_flag("BRIDGEVM_VIRTIO_GPU_3D")
        && matches!(
            bridgevm_hvf::venus_backend::VirtioGpuRendererProtocol::from_env(),
            Ok(bridgevm_hvf::venus_backend::VirtioGpuRendererProtocol::Venus)
        );
    #[cfg(not(feature = "venus"))]
    let use_4k_ipa = false;
    let shm_page_size = create_vm(use_4k_ipa);
    let _vm_guard = HvVmGuard;
    create_gic();
    let (mut platform, boot_dtb) = prepare_platform(media, platform_cfg, tpm_backend);

    let ram_backing = GuestRamBacking::allocate_and_map(machine::RAM_BASE, ram_size);
    let ram = ram_backing.pointer();
    assert!(boot_dtb.len() < ram_size, "DTB must fit in guest RAM");

    let mut vcpu: HvVcpuT = 0;
    let mut exit: *mut HvVcpuExit = null_mut();
    assert_eq!(
        hv_vcpu_create(&mut vcpu, &mut exit, null_mut()),
        0,
        "hv_vcpu_create"
    );
    let _vcpu_guard = HvVcpuGuard { vcpu };
    // vCPU0 runs on this thread.
    raise_vcpu_qos();

    let (watch_addr, watch_target) = watchpoint_config();
    attach_boot_media(&mut platform, media, platform_cfg, ram_size);
    let mut guest_ram = MappedRam {
        base: machine::RAM_BASE,
        ptr: ram,
        len: ram_size,
    };
    // vCPU0's NVMe transfer thread; dropped, and joined, before the RAM backing.
    let mut nvme_io_worker = vcpu_nvme_io_worker(0, ram as usize, ram_size);
    reset_guest_ram_for_boot(&mut guest_ram, &boot_dtb);
    let supervision = BootSupervision::start(vcpu, config.watchdog_enabled);
    reset_vcpu_for_boot(vcpu);
    arm_watchpoint_for_boot(vcpu, watch_addr);
    crate::suspend::remove_unfinished();
    let resume = if crate::suspend::resuming() {
        // The boot DTB goes too: the saved RAM image leaves out zero pages.
        crate::guest_ram_backing::zero_mapped_memory(ram, ram_size);
        let ram = std::slice::from_raw_parts_mut(ram, ram_size);
        match crate::suspend::load(&config, &mut platform, ram) {
            Ok(resume) => resume,
            Err(error) => {
                println!("BVSUSPEND refused: {error}");
                probe_exit.fatal_vcpu_run_error = true;
                return;
            }
        }
    } else {
        None
    };
    install_gpu_shm_port(&mut platform, shm_page_size);
    configure_gpu_unlocked_copy(&mut platform);
    #[cfg(feature = "venus")]
    let venus_work_wake = (matches!(shm_page_size, GpuShmPageSize::KiB4)
        && env_flag("BRIDGEVM_VIRTIO_GPU_DIRECT_RENDERER"))
    .then(|| venus_work_wake::Worker::start(vcpu, &mut platform))
    .flatten();
    let vm = Vm {
        #[cfg(feature = "venus")]
        venus_work_wake,
        vcpu,
        exit,
        ram,
        platform: Arc::new(Mutex::new(platform)),
        guest_ram,
        boot_dtb,
        watch_addr,
        watch_target,
        resume,
    };
    run_boots(
        vm,
        &config,
        &mut nvme_io_worker,
        &supervision,
        media_lease,
        probe_exit,
    );
}

/// vCPU0, guest RAM and the platform as `run_vm` made them, moved into the
/// boot loop (`run_vm` keeps the HVF guards and the RAM backing).
struct Vm {
    #[cfg(feature = "venus")]
    venus_work_wake: Option<venus_work_wake::Worker>,
    vcpu: HvVcpuT,
    exit: *mut HvVcpuExit,
    ram: *mut u8,
    platform: Arc<Mutex<VirtPlatform>>,
    guest_ram: MappedRam,
    boot_dtb: Vec<u8>,
    watch_addr: Option<u64>,
    watch_target: u64,
    /// A suspended VM loaded into RAM and the devices; the first boot's vCPUs
    /// continue it.
    resume: Option<crate::suspend::Resume>,
}

/// The run's boot-progress watchdog and host stop watchers (reboot_watchdog).
struct BootSupervision {
    stall_kill_fired: Option<Arc<AtomicBool>>,
    reboot_plan: RebootPlan,
    watchdog_generation: Arc<AtomicU64>,
    boot_progress: Arc<BootProgressWatchdog>,
    diagnostic_stop_fired: Option<Arc<AtomicBool>>,
}

impl BootSupervision {
    fn start(vcpu: HvVcpuT, watchdog_enabled: bool) -> Self {
        // Read in the run loop: waking the vCPU is not the same as stopping it.
        let boot_progress_kill = boot_progress_kill_for(vcpu);
        let stall_kill_fired = boot_progress_kill
            .as_ref()
            .map(|kill| Arc::clone(&kill.fired));
        let (reboot_plan, watchdog_generation, boot_progress) =
            setup_boot_supervision(watchdog_enabled, boot_progress_kill);
        let diagnostic_stop_fired =
            start_host_diagnostic_stop_watcher(vcpu, Arc::clone(&boot_progress));
        start_host_term_watcher(vcpu, Arc::clone(&boot_progress));
        Self {
            stall_kill_fired,
            reboot_plan,
            watchdog_generation,
            boot_progress,
            diagnostic_stop_fired,
        }
    }

    /// The stop flags a canceled exit checks: this boot's watchdog and the run's.
    #[inline]
    fn host_stop<'a>(&'a self, watchdog_fired: &'a AtomicBool) -> HostStop<'a> {
        HostStop {
            watchdog_fired,
            stall_kill_fired: self.stall_kill_fired.as_ref(),
            diagnostic_stop_fired: self.diagnostic_stop_fired.as_ref(),
        }
    }
}

/// A host stop (TERM, a diagnostic stop, the watchdog or a stall kill) ends
/// a pause and the run (wake_coordinator/cancel_stop.rs).
#[derive(Clone, Copy)]
struct HostStop<'a> {
    watchdog_fired: &'a AtomicBool,
    stall_kill_fired: Option<&'a Arc<AtomicBool>>,
    diagnostic_stop_fired: Option<&'a Arc<AtomicBool>>,
}

impl HostStop<'_> {
    #[inline]
    fn reason(self) -> Option<&'static str> {
        cancel_stop_reason(
            self.watchdog_fired,
            self.stall_kill_fired,
            self.diagnostic_stop_fired,
            &HOST_TERM_REQUESTED,
        )
    }
}

/// vCPU0's probe-lifetime wakes, host input and KD serial bridge: each one
/// lives across guest reboots. The fields drop in declaration order, the
/// reverse of `start`'s, and before the platform they serve.
struct ProbeServices {
    live_input: LiveInputController,
    kd_serial_bridge: Option<kd_serial_bridge::KdSerialBridge>,
    nvme_storage_full: Arc<AtomicBool>,
    gpu_vblank_wake_state: Option<Arc<VblankWakeState>>,
    gpu_vblank_wake: vblank_wake::VblankWake,
    input_control_wake: input_control_wake::InputControlWake,
    agent_service_wake: agent_console::ServiceWake,
    agent_survives_battery: Arc<AtomicBool>,
}

impl ProbeServices {
    fn start(config: &ProbeConfig, platform: &Arc<Mutex<VirtPlatform>>, vcpu: HvVcpuT) -> Self {
        // Probe-lifetime: follows the Mac's battery off the vCPUs and ends
        // with the platform (host_power.rs). Each boot's agent console says
        // whether the running agent's task survives battery.
        let agent_survives_battery = Arc::new(AtomicBool::new(false));
        if let Some(shown) = config.platform_cfg.devices.host_power {
            crate::host_power::start_monitor(
                config.power_source.clone(),
                shown,
                Arc::clone(&agent_survives_battery),
                Arc::downgrade(platform),
                vcpu,
            );
        }
        // Probe-lifetime instance, deliberately OUTSIDE the reboot loop: its
        // ticker thread keeps firing across guest reboots, and the SAME fired
        // flag must be the one each boot generation's exit dispatcher consumes.
        // (A per-boot instance turned the first post-reset EXIT_CANCELED from
        // the previous generation's ticker into a bogus "watchdog (CANCELED)"
        // stop — live-observed as the reboot loop dying at reboot 1/8.)
        let agent_service_wake = agent_console::ServiceWake::new();
        let input_control_wake = input_control_wake::InputControlWake::new();
        // Same probe-lifetime rule as ServiceWake above; the wake-state Arc is
        // shared with the virtio-gpu device and survives platform resets. So
        // does the flag the NVMe controller raises while it holds guest writes
        // because the Mac's disk is full: vCPU0 then pauses the VM.
        let gpu_vblank_wake = vblank_wake::VblankWake::new();
        let (gpu_vblank_wake_state, nvme_storage_full) = {
            let platform = platform
                .lock()
                .expect("platform mutex for vblank wake state");
            (
                platform.virtio_gpu_vblank_wake(),
                platform.nvme_storage_full_flag(),
            )
        };
        // KD (kernel-debug) serial bridge, probe-lifetime like the wakers: it
        // owns the PL011 for the run when BRIDGEVM_KD_SERIAL_SOCKET is set, so
        // a WinDbg peer can attach to the guest's KDCOM stream. None otherwise,
        // leaving the serial to the boot scanner unchanged.
        let kd_serial_bridge = kd_serial_bridge::KdSerialBridge::from_env();
        // Keep the file offset and pending queue across guest SYSTEM_RESET.
        // Recreating the controller per boot generation replays every command
        // already consumed from an append-only control file, which can repeat
        // destructive guest actions such as a TPM-clear reboot request.
        let live_input = LiveInputController::from_env();
        Self {
            live_input,
            kd_serial_bridge,
            nvme_storage_full,
            gpu_vblank_wake_state,
            gpu_vblank_wake,
            input_control_wake,
            agent_service_wake,
            agent_survives_battery,
        }
    }
}

/// What each boot generation borrows from the probe for vCPU0's exit loop.
struct Probe<'a> {
    config: &'a ProbeConfig,
    vcpu: HvVcpuT,
    exit: *mut HvVcpuExit,
    ram: *mut u8,
    watch_target: u64,
    platform: &'a Arc<Mutex<VirtPlatform>>,
    guest_ram: &'a mut MappedRam,
    nvme_io_worker: &'a mut NvmeIoWorker,
    supervision: &'a BootSupervision,
    services: &'a mut ProbeServices,
    hda_service_tick: &'a HdaServiceTick,
    gpu_queue: &'a GpuQueueThread,
    media_lease: &'a Mutex<RuntimeLease>,
    fatal_vcpu_run_error: &'a mut bool,
}

/// BRIDGEVM_UART_RX: serial input queued before the boot's first instruction.
fn preload_uart(platform: &Arc<Mutex<VirtPlatform>>, smp_trace: Option<&SmpTrace>) {
    let mut platform_guard = lock_platform(platform, smp_trace, 0, HoldSite::UartPreload);
    let platform = &mut *platform_guard;
    if let Ok(input) = std::env::var("BRIDGEVM_UART_RX") {
        platform.push_uart_input(input.as_bytes());
        println!("UART RX preloaded: {} bytes", input.len());
    }
}

/// Crash-survivable snapshot: capture regs + full RAM BEFORE the reboot arm
/// wipes guest RAM / resets the vCPU. Gated on BRIDGEVM_DUMP_ON_RESET;
/// defaults to only the first reset so a gen1 bugcheck (venus StartDevice)
/// is caught, not later gens.
fn dump_on_reset(
    resets_dumped: &mut u64,
    reboot_count: u64,
    vcpu: HvVcpuT,
    ram: *mut u8,
    ram_size: usize,
) {
    if let Some(dir) = dump_on_reset_dir() {
        if *resets_dumped < dump_on_reset_max() {
            println!(
                "DUMP_ON_RESET: capturing reset #{resets_dumped} (reboot_count={reboot_count})"
            );
            dump_guest_state_on_reset(&dir, *resets_dumped, vcpu, ram, ram_size);
            *resets_dumped += 1;
        }
    }
}

/// One guest boot: its secondary vCPUs, watchdog and automation, and what
/// vCPU0's exits counted and traced for the stop report. Rebuilt for every
/// in-process reboot.
struct BootGeneration {
    drain_trace: DrainTrace,
    smp_trace: Option<Arc<SmpTrace>>,
    secondary_vcpus: Option<SecondaryVcpuSet>,
    watchdog_fired: Arc<AtomicBool>,
    wake_coordinator: Arc<WakeCoordinator>,
    wake_cancel_claims: ClaimTally,
    automation: BootAutomation,
    traces: ExitTraces,
    drain_stats: RunLoopDrainStats,
    exits: u64,
    vtimer_exits: u64,
    surplus_canceled_exits: u64,
    psci_calls: u64,
    last_pc: u64,
    last_pre_run_pc: u64,
    watch_hits: u32,
    last_watch_pc: u64,
    last_watch_lr: u64,
    stop_reason_code: Option<u32>,
    requested_system_reset: bool,
    pause_requested: bool,
    suspend_requested: bool,
    save_requested: Option<PathBuf>,
    cpu0_offset_version: u64,
}

/// This boot's automation: scripted input, framebuffer samples and exports,
/// BOOT_TIMER telemetry and the agent console's service thread.
struct BootAutomation {
    triggers: BootTriggers,
    pointer_deadline_wake: input_control_wake::PointerDeadlineWake,
    gate: AutomationGate,
    serial_stop_scans: SerialStopScans,
    no_bootable_disk: NoBootableDisk,
    ramfb_sample_loop: RamfbSampleLoop,
    live_display_exporter: LiveDisplayExporter,
    setup_input_host_wake: SetupInputHostWake,
    boot_timer: BootTimer,
    /// Joined on drop, at `continue 'reboot` or after the stop report:
    /// always before the next generation's from_env.
    agent_console: Option<ServiceThread>,
}

/// The guest stop records used by vCPU0 and the shutdown boundary below.
fn psci_stop_reason(action: PsciTerminalAction) -> String {
    match action {
        PsciTerminalAction::SystemOff => format!("PSCI {PSCI_SYSTEM_OFF:#x} (system off)"),
        PsciTerminalAction::SystemReset => format!("PSCI {PSCI_SYSTEM_RESET:#x} (system reset)"),
    }
}

impl BootGeneration {
    /// After vCPU0's loop: freeze BOOT_TIMER, mark a guest power-off, end the
    /// watchdog generation and join the secondaries, whose fatal run error
    /// becomes the stop.
    fn stop_vcpus(
        &mut self,
        supervision: &BootSupervision,
        stop_reason: &mut String,
        fatal_vcpu_run_error: &mut bool,
    ) -> (Duration, SecondaryVcpuStopResult) {
        // Freeze the measured duration at the VM stop boundary. Media
        // persistence and diagnostic dumps after this are evidence work, not
        // guest boot time.
        let boot_timer_elapsed = self.automation.boot_timer.elapsed();
        if *stop_reason == psci_stop_reason(PsciTerminalAction::SystemOff) {
            // The guest's shutdown ends here; vm_bench times it to this line.
            println!("guest powered off; host teardown follows");
            if let Some(agent) = self.automation.agent_console.as_mut() {
                agent.guest_powered_off();
            }
        }
        invalidate_watchdog_generation(&supervision.watchdog_generation);
        let secondary_stop = self
            .secondary_vcpus
            .take()
            .map(SecondaryVcpuSet::shutdown_and_join)
            .unwrap_or_default();
        secondary_stop.merge_run_error(
            fatal_vcpu_run_error,
            &mut self.requested_system_reset,
            stop_reason,
        );
        (boot_timer_elapsed, secondary_stop)
    }
}

/// Starts the probe's services and its display and HDA threads, then boots
/// the guest until a boot stops the probe. A SYSTEM_RESET reboots in process
/// (fresh secondaries, the same vCPU0 and platform); every other stop ends in
/// the stop report, which takes `media_lease` back from the UEFI vars saver.
unsafe fn run_boots(
    vm: Vm,
    config: &ProbeConfig,
    nvme_io_worker: &mut NvmeIoWorker,
    supervision: &BootSupervision,
    media_lease: &Arc<Mutex<RuntimeLease>>,
    probe_exit: &mut ProbeExit,
) {
    let Vm {
        #[cfg(feature = "venus")]
        venus_work_wake,
        vcpu,
        exit,
        ram,
        platform,
        mut guest_ram,
        boot_dtb,
        watch_addr,
        watch_target,
        mut resume,
    } = vm;
    let (media, ram_size) = (&config.media, config.ram_size);
    let mut services = ProbeServices::start(config, &platform, vcpu);
    // Off vCPU0; joined on drop, before the guest RAM backing is unmapped.
    let ramfb_display = RamfbDisplayThread::start(&platform, ram, ram_size);
    // Runs a 3D device's control queue off the kicking vCPU; same lifetime.
    let gpu_queue = GpuQueueThread::start(&platform, ram, ram_size);
    let _membership = crate::frame_workgroup::join();
    // The threaded renderer forwarded retired fences: the queue thread
    // delivers their parked responses at once (or, without it, vCPU0's drain).
    let _ = bridgevm_hvf::virtio_gpu_3d::FENCE_DONE_HOOK.set(gpu_queue.fence_done_hook(vcpu));
    // Polls HDA DMA every 5 ms while the guest's stream runs; same lifetime.
    let hda_service_tick = HdaServiceTick::start(&platform, ram, ram_size);
    // Saves the guest's UEFI variable changes during the run, across reboots.
    let vars_autosave = media
        .flash_vars
        .write_back
        .then(|| VarsAutosaveThread::start(&platform, media_lease))
        .flatten();
    let mut reboot_count = 0u64;
    let mut resets_dumped = 0u64;

    'reboot: loop {
        // Secondary vCPUs are intentionally scoped to one boot generation in
        // Stage 1. SYSTEM_RESET joins them before resetting CPU0/platform
        // state; the next loop iteration respawns a fresh parked set.
        let diagnostic_generation = reboot_count.wrapping_add(1);
        let mut probe = Probe {
            config,
            vcpu,
            exit,
            ram,
            watch_target,
            platform: &platform,
            guest_ram: &mut guest_ram,
            nvme_io_worker: &mut *nvme_io_worker,
            supervision,
            services: &mut services,
            hda_service_tick: &hda_service_tick,
            gpu_queue: &gpu_queue,
            media_lease,
            fatal_vcpu_run_error: &mut probe_exit.fatal_vcpu_run_error,
        };
        let mut generation = BootGeneration::start(&mut probe, diagnostic_generation);
        let resumed = match resume.take() {
            Some(resume) => {
                // No HDA tick or GPU queue pass before the GIC is back.
                let _hda_quiesced = hda_service_tick.quiesce();
                let _gpu_quiesced = gpu_queue.quiesce();
                resume.finish(vcpu, generation.secondary_vcpus.as_ref(), &platform)
            }
            None => Ok(()),
        };
        let mut stop_reason = match resumed {
            Ok(()) => generation.run_cpu0(&mut probe),
            Err(error) => {
                println!("BVSUSPEND refused: {error}");
                *probe.fatal_vcpu_run_error = true;
                "the suspended VM could not be continued".into()
            }
        };
        let (boot_timer_elapsed, secondary_stop) = generation.stop_vcpus(
            supervision,
            &mut stop_reason,
            &mut probe_exit.fatal_vcpu_run_error,
        );
        if generation.requested_system_reset {
            #[cfg(feature = "venus")]
            if let Some(wake) = &venus_work_wake {
                wake.clear();
            }
            dump_on_reset(&mut resets_dumped, reboot_count, vcpu, ram, ram_size);
            match decide_system_reset(reboot_count, supervision.reboot_plan) {
                SystemResetDecision::Reboot { next_reboot_count } => {
                    // No HDA tick or GPU queue pass polls or sends an MSI
                    // across these resets.
                    let _hda_quiesced = hda_service_tick.quiesce();
                    let _gpu_quiesced = gpu_queue.quiesce();
                    reboot_count = next_reboot_count;
                    supervision.boot_progress.record_reboot();
                    println!(
                        "PSCI SYSTEM_RESET: reboot {reboot_count}/{}",
                        supervision.reboot_plan.max_reboots
                    );
                    // All secondary vCPUs have stopped and joined above, and CPU0
                    // is outside hv_vcpu_run. Apple documents hv_gic_reset as the
                    // VM-reset operation for the distributor, redistributors, and
                    // the GIC device's internal state.
                    let gic_reset_status = hv_gic_reset();
                    println!("hv_gic_reset = {gic_reset_status:#x}");
                    if let Some(reason) = system_reset_failure(gic_reset_status, &platform) {
                        probe_exit.fatal_reset_error = true;
                        stop_reason = reason;
                    } else {
                        reset_guest_ram_for_boot(&mut guest_ram, &boot_dtb);
                        reset_vcpu_for_boot(vcpu);
                        arm_watchpoint_for_boot(vcpu, watch_addr);
                        continue 'reboot;
                    }
                }
                SystemResetDecision::Stop { reason } => {
                    supervision.boot_progress.disarm();
                    stop_reason = reason;
                }
                SystemResetDecision::ExitForRecreate => {
                    supervision.boot_progress.disarm();
                    probe_exit.exit_for_recreate = true;
                    stop_reason = format!(
                        "PSCI {PSCI_SYSTEM_RESET:#x} exiting for process recreation (exit {RESET_EXIT_CODE})"
                    );
                }
            }
        }

        // Terminal runs only; the export's stop record must precede the report footer.
        supervision.boot_progress.disarm();
        #[cfg(feature = "venus")]
        drop(venus_work_wake);
        drop(ramfb_display);
        drop(gpu_queue);
        drop(hda_service_tick);
        // No background vars save overlaps the stop-time one, which always runs.
        let mut media_lease = stop_before_final_save(vars_autosave, media_lease);
        // The report's names; the agent console stays in `generation` and is
        // joined when this iteration ends, after the report.
        let BootGeneration {
            smp_trace,
            wake_coordinator,
            wake_cancel_claims,
            automation:
                BootAutomation {
                    triggers,
                    boot_timer,
                    ..
                },
            traces,
            drain_stats,
            exits,
            vtimer_exits,
            surplus_canceled_exits,
            psci_calls,
            last_pc,
            last_pre_run_pc,
            last_watch_pc,
            last_watch_lr,
            stop_reason_code,
            ..
        } = generation;
        let ExitTraces {
            mmio_traces,
            recent_pcie_mmio,
            recent_pcie_pio,
            recent_pcie_ecam,
            recent_xhci,
            unimpl,
            redist_lo,
            redist_hi,
            ..
        } = traces;
        let BootTriggers {
            uart: uart_triggers,
            xhci_hid_boot_key: xhci_hid_boot_key_triggers,
            xhci_setup_input: xhci_setup_input_triggers,
            xhci_pointer_input: xhci_pointer_input_triggers,
        } = triggers;
        persist_and_report_stop!(
            platform,
            (media, media_lease),
            vcpu,
            guest_ram,
            last_pc,
            last_pre_run_pc,
            last_watch_pc,
            last_watch_lr,
            stop_reason,
            stop_reason_code,
            exits,
            vtimer_exits,
            psci_calls,
            surplus_canceled_exits,
            wake_coordinator,
            wake_cancel_claims,
            boot_timer,
            boot_timer_elapsed,
            diagnostic_generation,
            secondary_stop,
            drain_stats,
            unimpl,
            mmio_traces,
            recent_pcie_ecam,
            recent_pcie_mmio,
            recent_pcie_pio,
            recent_xhci,
            uart_triggers,
            xhci_hid_boot_key_triggers,
            xhci_setup_input_triggers,
            xhci_pointer_input_triggers,
            redist_lo,
            redist_hi,
            smp_trace,
        );
        break 'reboot;
    }
}
