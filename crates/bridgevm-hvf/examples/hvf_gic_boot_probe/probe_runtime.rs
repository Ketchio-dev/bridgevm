//! The shipped VMM's run: create the VM, boot the guest (rebooting in process
//! on a guest SYSTEM_RESET), run vCPU0's exit loop on this thread, and end
//! with the stop report.
//!
//! The layers, outermost first: `run` owns the media lease; `run_vm` owns the
//! VM, vCPU0, guest RAM and vCPU0's NVMe worker; `run_boots` owns the
//! platform, the probe-lifetime services and the reboot loop. Each iteration
//! starts one `BootGeneration` (`generation_start`), runs it on this thread
//! (`cpu0`) and joins the secondaries before deciding whether to reboot.

#[path = "probe_runtime/camera_feed.rs"]
mod camera_feed;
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
#[path = "probe_runtime/stop.rs"]
mod stop;
#[path = "probe_runtime/system_reset_failure.rs"]
mod system_reset_failure;

use super::*;
use crate::agent_console::ServiceThread;
use crate::boot_media_setup::attach_boot_media;
use crate::final_report::persist_and_report_stop;
use crate::gpu_queue_thread::GpuQueueThread;
use crate::guest_ram_backing::GuestRamBacking;
use crate::hvf_setup::{create_gic, create_vm};
use crate::probe_config::ProbeConfig;
use crate::probe_setup::prepare_platform;
use crate::vars_autosave::{stop_before_final_save, VarsAutosaveThread};
use bridgevm_hvf::nvme::NvmeIoWorker;
use bridgevm_hvf::snapshot_pair::managed::runtime::{acquire, RuntimeLease};
use bridgevm_hvf::virtio_gpu::VblankWakeState;
use generation_tpm::generation_tpm;
use hda_service_tick::HdaServiceTick;
pub(crate) use stop::{Stop, StopKind};
use system_reset_failure::system_reset_failure;

/// This process's TPM, if the VM has one.
type Tpm = Option<Box<dyn Tpm2Backend>>;

/// The run's media and this process's TPM, both owned before the VM exists.
/// None, with the reason in a line, when one of them can't be had.
fn prepare() -> Option<(ProbeConfig, RuntimeLease, Tpm)> {
    let mut config = ProbeConfig::from_env();
    let lease = acquire(&mut config.media)
        .map_err(|error| {
            eprintln!("media ownership/selection refused before VM creation: {error}")
        })
        .ok()?;
    let tpm = generation_tpm(&config)
        .map_err(|error| match config.suspended() {
            Some(_) => println!("BVSUSPEND refused: the TPM did not open: {error}"),
            None => println!("BVTPM failed: {error}"),
        })
        .ok()?;
    Some((config, lease, tpm))
}

pub(crate) fn run() -> ExitCode {
    // Before any media is leased: from here TERM ends the run through persistence.
    install_host_term_handler();
    // run.log keeps room for the disk-full pause's lines (pause_gate.rs).
    crate::pause_gate::keep_log_reserve();
    let Some((config, media_lease, tpm_backend)) = prepare() else {
        return ExitCode::FAILURE;
    };
    // Shared with the UEFI vars saver until the stop-time save (vars_autosave.rs).
    let media_lease = Arc::new(Mutex::new(media_lease));
    // SAFETY: this thread becomes vCPU0; run_vm owns the VM, vCPU0 and the
    // guest RAM they use until it returns. The lease outlives all of them.
    unsafe { run_vm(config, &media_lease, tpm_backend) }.exit_code()
}

/// Creates the VM, its GIC and platform, guest RAM and vCPU0 (this thread),
/// readies the first boot, then runs the boots. The locals drop in reverse:
/// vCPU0's NVMe worker, vCPU0, the guest RAM backing, then the VM; `config`
/// last of all.
unsafe fn run_vm(
    mut config: ProbeConfig,
    media_lease: &Arc<Mutex<RuntimeLease>>,
    tpm_backend: Tpm,
) -> StopKind {
    let ram_size = config.ram_size;
    #[cfg(feature = "venus")]
    let use_4k_ipa = config.platform_cfg.devices.virtio_gpu_present
        && config.platform_cfg.devices.virtio_gpu_pci_device_id
            == bridgevm_hvf::pcie::VIRTIO_GPU_DEVICE_ID
        && config.virtio_gpu_3d;
    #[cfg(not(feature = "venus"))]
    let use_4k_ipa = false;
    let shm_page_size = create_vm(
        use_4k_ipa,
        &mut config.platform_cfg.fdt.nested_virtualization,
    );
    let _vm_guard = HvVmGuard;
    create_gic();
    let (mut platform, boot_dtb) = prepare_platform(&config, tpm_backend);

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
    hide_sme(vcpu);
    // vCPU0 runs on this thread.
    raise_vcpu_qos();

    attach_boot_media(&mut platform, &config);
    let mut guest_ram = MappedRam {
        base: machine::RAM_BASE,
        ptr: ram,
        len: ram_size,
    };
    // vCPU0's NVMe transfer thread; dropped, and joined, before the RAM backing.
    let mut nvme_io_worker = vcpu_nvme_io_worker(0, ram as usize, ram_size);
    reset_guest_ram_for_boot(&mut guest_ram, &boot_dtb);
    let supervision = BootSupervision::start(vcpu);
    reset_primary(vcpu, config.platform_cfg.fdt.nested_virtualization);
    crate::suspend::remove_unfinished(&config);
    let resume = if config.suspended().is_some() {
        // The boot DTB goes too: the saved RAM image leaves out zero pages.
        crate::guest_ram_backing::zero_mapped_memory(ram, ram_size);
        let ram = std::slice::from_raw_parts_mut(ram, ram_size);
        match crate::suspend::load(&config, &mut platform, ram) {
            Ok(resume) => resume,
            Err(error) => {
                println!("BVSUSPEND refused: {error}");
                return StopKind::Failed;
            }
        }
    } else {
        None
    };
    if resume.is_some() {
        // Answer an already armed interrupt-IN transfer with released controls.
        platform.drain_xhci_gamepad(&mut guest_ram);
    }
    install_gpu_shm_port(&mut platform, shm_page_size);
    // The 3D device keeps its copies locked until its queue thread starts.
    platform.set_virtio_gpu_unlocked_copy(true);
    let vm = Vm {
        vcpu,
        exit,
        ram,
        platform: Arc::new(Mutex::new(platform)),
        guest_ram,
        boot_dtb,
        resume,
    };
    run_boots(
        vm,
        &config,
        &mut nvme_io_worker,
        &supervision,
        media_lease,
    )
}

/// vCPU0 at the firmware's reset vector, with the DTB's address in X0.
fn reset_primary(vcpu: HvVcpuT, nested: bool) {
    reset_vcpu(vcpu, 0x8000_0000, 0, machine::RAM_BASE, nested);
}

/// vCPU0, guest RAM and the platform as `run_vm` made them, moved into the
/// boot loop (`run_vm` keeps the HVF guards and the RAM backing).
struct Vm {
    vcpu: HvVcpuT,
    exit: *mut HvVcpuExit,
    ram: *mut u8,
    platform: Arc<Mutex<VirtPlatform>>,
    guest_ram: MappedRam,
    boot_dtb: Vec<u8>,
    /// A suspended VM loaded into RAM and the devices; the first boot's vCPUs
    /// continue it.
    resume: Option<crate::suspend::Resume>,
}

/// The run's host stop watchers (reboot_watchdog).
struct BootSupervision {
    watchdog_generation: Arc<AtomicU64>,
    /// Cleared at the terminal stop; the host stop watchers end with it.
    running: Arc<AtomicBool>,
    diagnostic_stop_fired: Option<Arc<AtomicBool>>,
}

impl BootSupervision {
    fn start(vcpu: HvVcpuT) -> Self {
        let running = Arc::new(AtomicBool::new(true));
        let diagnostic_stop_fired = start_host_diagnostic_stop_watcher(vcpu, Arc::clone(&running));
        start_host_term_watcher(vcpu, Arc::clone(&running));
        Self {
            watchdog_generation: Arc::default(),
            running,
            diagnostic_stop_fired,
        }
    }

    /// The stop flags a canceled exit checks: this boot's watchdog and the run's.
    #[inline]
    fn host_stop<'a>(&'a self, watchdog_fired: &'a AtomicBool) -> HostStop<'a> {
        HostStop {
            watchdog_fired,
            diagnostic_stop_fired: self.diagnostic_stop_fired.as_ref(),
        }
    }
}

/// A host stop (TERM, a diagnostic stop or the watchdog) ends
/// a pause and the run (cancel_stop.rs).
#[derive(Clone, Copy)]
struct HostStop<'a> {
    watchdog_fired: &'a AtomicBool,
    diagnostic_stop_fired: Option<&'a Arc<AtomicBool>>,
}

impl HostStop<'_> {
    #[inline]
    fn reason(self) -> Option<&'static str> {
        cancel_stop_reason(
            self.watchdog_fired,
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
        let mut live_input = LiveInputController::from_env();
        println!("BVINPUT open"); // the app inserts the disc again now (HvfDisc.swift)
        if config.qemu_guest_agent && config.suspended().is_none() {
            live_input.linux_starts(Instant::now());
        }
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
    platform: &'a Arc<Mutex<VirtPlatform>>,
    guest_ram: &'a mut MappedRam,
    nvme_io_worker: &'a mut NvmeIoWorker,
    supervision: &'a BootSupervision,
    services: &'a mut ProbeServices,
    hda_service_tick: &'a HdaServiceTick,
    gpu_queue: &'a GpuQueueThread,
    media_lease: &'a Mutex<RuntimeLease>,
}

/// One guest boot: its secondary vCPUs, watchdog and automation, and what
/// vCPU0's exits counted and traced for the stop report. Rebuilt for every
/// in-process reboot.
struct BootGeneration {
    secondary_vcpus: Option<SecondaryVcpuSet>,
    watchdog_fired: Arc<AtomicBool>,
    automation: BootAutomation,
    drain: InterruptDrain,
    exits: u64,
    pause_requested: bool,
    suspend_requested: bool,
    save_requested: Option<PathBuf>,
    cpu0_offset_version: u64,
}

/// This boot's automation: scripted input, framebuffer samples and exports,
/// and the agent console's service thread.
struct BootAutomation {
    /// Drop the Mac connection on every reboot, even in the same process.
    camera: Option<camera_feed::CameraFeed>,
    scripted_input: Option<ScriptedInput>,
    pointer_deadline_wake: input_control_wake::PointerDeadlineWake,
    gate: AutomationGate,
    serial_stop_scans: SerialStopScans,
    no_bootable_disk: NoBootableDisk,
    ramfb_sample_loop: RamfbSampleLoop,
    live_display_exporter: LiveDisplayExporter,
    setup_input_host_wake: SetupInputHostWake,
    /// Joined on drop, when the guest reboots or after the stop report:
    /// always before the next generation's from_env.
    agent_console: Option<ServiceThread>,
    /// A Linux guest's (spice_clipboard.rs).
    clipboard: Option<ServiceThread>,
}

impl BootGeneration {
    /// After vCPU0's loop: mark a guest power-off, end the watchdog generation
    /// and join the secondaries, one of which may turn the stop into a failure.
    fn stop_vcpus(&mut self, supervision: &BootSupervision, stop: Stop) -> Stop {
        if stop.kind == StopKind::PowerOff {
            // The guest's shutdown ends here; vm_bench times it to this line.
            println!("guest powered off; host teardown follows");
            if let Some(agent) = self.automation.agent_console.as_mut() {
                agent.guest_powered_off();
            }
        }
        invalidate_watchdog_generation(&supervision.watchdog_generation);
        let secondaries = self.secondary_vcpus.take();
        stop.after_secondaries(secondaries.is_some_and(SecondaryVcpuSet::shutdown_and_join))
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
) -> StopKind {
    let Vm {
        vcpu,
        exit,
        ram,
        platform,
        mut guest_ram,
        boot_dtb,
        mut resume,
    } = vm;
    let ram_size = config.ram_size;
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
    // A resumed VM's stream already runs: no HDA tick (its first is due 5 ms after the start) or
    // GPU queue pass before the GIC is back, which would forget their interrupts.
    let mut until_resumed = resume
        .is_some()
        .then(|| (hda_service_tick.quiesce(), gpu_queue.quiesce()));
    // Saves the guest's UEFI variable changes during the run, across reboots.
    let vars_autosave = config
        .media
        .flash_vars
        .write_back
        .then(|| VarsAutosaveThread::start(&platform, media_lease))
        .flatten();
    let mut reboot_count = 0u64;

    loop {
        // Secondary vCPUs are intentionally scoped to one boot generation in
        // Stage 1. SYSTEM_RESET joins them before resetting CPU0/platform
        // state; the next loop iteration respawns a fresh parked set.
        let mut probe = Probe {
            config,
            vcpu,
            exit,
            ram,
            platform: &platform,
            guest_ram: &mut guest_ram,
            nvme_io_worker: &mut *nvme_io_worker,
            supervision,
            services: &mut services,
            hda_service_tick: &hda_service_tick,
            gpu_queue: &gpu_queue,
            media_lease,
        };
        let mut generation = BootGeneration::start(&mut probe);
        let resumed = match resume.take() {
            Some(resume) => resume.finish(vcpu, generation.secondary_vcpus.as_ref(), &platform),
            None => Ok(()),
        };
        drop(until_resumed.take());
        let stop = match resumed {
            Ok(()) => generation.run_cpu0(&mut probe),
            Err(error) => {
                println!("BVSUSPEND refused: {error}");
                Stop::failed("the suspended VM could not be continued")
            }
        };
        let mut stop = generation.stop_vcpus(supervision, stop);
        if stop.kind == StopKind::Reset {
            match config.reboot_plan {
                RebootPlan::Recreate => {
                    let reason = format!(
                        "PSCI {PSCI_SYSTEM_RESET:#x} exiting for process recreation (exit {RESET_EXIT_CODE})"
                    );
                    stop = Stop::new(StopKind::Recreate, reason);
                }
                RebootPlan::InProcess { max_reboots } if reboot_count >= max_reboots => {
                    stop.reason =
                        format!("PSCI {PSCI_SYSTEM_RESET:#x} max reboot count {max_reboots} reached");
                }
                RebootPlan::InProcess { max_reboots } => {
                    // No HDA tick or GPU queue pass polls or sends an MSI
                    // across these resets.
                    let _hda_quiesced = hda_service_tick.quiesce();
                    let _gpu_quiesced = gpu_queue.quiesce();
                    reboot_count += 1;
                    println!("PSCI SYSTEM_RESET: reboot {reboot_count}/{max_reboots}");
                    // All secondary vCPUs have stopped and joined above, and CPU0
                    // is outside hv_vcpu_run. Apple documents hv_gic_reset as the
                    // VM-reset operation for the distributor, redistributors, and
                    // the GIC device's internal state.
                    let gic_reset_status = hv_gic_reset();
                    println!("hv_gic_reset = {gic_reset_status:#x}");
                    let Some(reason) = system_reset_failure(gic_reset_status, &platform) else {
                        reset_guest_ram_for_boot(&mut guest_ram, &boot_dtb);
                        reset_primary(vcpu, config.platform_cfg.fdt.nested_virtualization);
                        continue;
                    };
                    stop = Stop::failed(reason);
                }
            }
        }

        // Terminal runs only; the export's stop record must precede the report footer.
        supervision.running.store(false, Ordering::SeqCst);
        drop(ramfb_display);
        drop(until_resumed);
        drop(gpu_queue);
        drop(hda_service_tick);
        // No background vars save overlaps the stop-time one, which always runs.
        let mut media_lease = stop_before_final_save(vars_autosave, media_lease);
        // The agent console stays in `generation`, joined after the report.
        persist_and_report_stop(
            &platform,
            config,
            &mut media_lease,
            &guest_ram,
            (vcpu, generation.exits),
            &stop.reason,
            generation.automation.scripted_input.as_ref(),
        );
        return stop.kind;
    }
}
