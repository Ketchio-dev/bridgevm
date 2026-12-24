//! A real vCPU0 pass after a wake, on a platform without a VM: what it leaves
//! queued for the guest must have a wake of its own.

use super::*;
use crate::probe_runtime::input_control_wake::InputControlWake;
use crate::probe_runtime::{BootSupervision, GpuQueueThread, HdaServiceTick, ProbeConfig};
use crate::xhci_hid_input::test_support as xhci;
use bridgevm_hvf::snapshot_pair::managed::runtime;
use bridgevm_hvf::xhci::{PointerInputAction, PointerPosition, SetupInputAction};
use std::time::Duration;

const TEST: &str = "probe_runtime::cpu0::automation_tick_tests::a_pass_asks_for_the_next_wake";
const CHILD: &str = "BVM_AUTOMATION_TICK_FIXTURE";

#[test]
fn a_pass_asks_for_the_next_wake() {
    // A boot reads its options from the environment and installs process-wide
    // hooks. A child has neither from other tests, and samples no framebuffer.
    if std::env::var_os(CHILD).is_none() {
        let child = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["--exact", TEST])
            .env_clear()
            .env(CHILD, "1")
            .env("BRIDGEVM_BOOT_PROBE_WATCHDOG_DISABLED", "1")
            .env("BRIDGEVM_HVF_FAKE_BATTERY", "80,0,1")
            .env("BRIDGEVM_RAMFB_SAMPLE_MS", "")
            .output()
            .unwrap();
        let passed = String::from_utf8_lossy(&child.stdout).contains("1 passed");
        assert!(child.status.success() && passed, "{child:?}");
        return;
    }
    let point = PointerPosition::center();
    let click = |platform: &mut VirtPlatform| {
        platform
            .queue_xhci_pointer_input_actions(&[PointerInputAction::Click(point)])
            .unwrap();
    };
    // The pass sends the press and asks for a wake when the release is due.
    let (due, platform) = wake_after_pass(click);
    let stats = platform.xhci_pointer_input_report_stats();
    let sent = (stats.emitted_button_reports, stats.emitted_release_reports);
    assert_eq!(sent, (1, 0));
    assert!(due.is_some(), "no wake is left for the release");
    assert_eq!(due, platform.xhci_pointer_report_deadline());

    let (due, _) = wake_after_pass(|platform| {
        platform
            .queue_xhci_setup_input_actions(&[SetupInputAction::Enter])
            .unwrap();
    });
    assert!(due.is_some(), "no wake is left for the key");

    let (due, _) = wake_after_pass(|_| {});
    assert_eq!(due, None, "an idle guest is left alone");
}

/// Queue input, run the pass that follows a wake, and return the wake it asks
/// for. Reports are an hour apart, so the test's own speed does not matter.
fn wake_after_pass(queue: impl FnOnce(&mut VirtPlatform)) -> (Option<Instant>, VirtPlatform) {
    let mut config = ProbeConfig::from_env();
    let lease = Mutex::new(runtime::acquire(&mut config.media).unwrap());
    let mut backing = vec![0u8; xhci::RAM_LEN];
    let (ram, len) = (backing.as_mut_ptr(), backing.len());

    let (mut platform, mut mem) = xhci::new_platform_and_ram();
    xhci::program_xhci_bar0(&mut platform, &mut mem);
    xhci::configure_dci3_and_dci5_interrupt_in_over_bar0(&mut platform, &mut mem);
    xhci::write_dci5_normal_trb(&mut mem, xhci::DCI5_RING, xhci::DCI5_POINTER_BUFFER);
    backing.copy_from_slice(&xhci::read_bytes(&mem, machine::RAM_BASE, len));
    platform.set_xhci_report_interval(Duration::from_secs(3600));
    queue(&mut platform);
    let platform = Arc::new(Mutex::new(platform));

    let mut services = ProbeServices::start(&config, &platform, 0);
    services.input_control_wake = InputControlWake::simulated();
    let supervision = BootSupervision {
        stall_kill_fired: None,
        reboot_plan: RebootPlan::from_env(),
        watchdog_generation: Arc::default(),
        boot_progress: Arc::default(),
        diagnostic_stop_fired: None,
    };
    let mut guest_ram = MappedRam {
        base: machine::RAM_BASE,
        ptr: ram,
        len,
    };
    let mut probe = Probe {
        config: &config,
        vcpu: 0,
        exit: std::ptr::null_mut(),
        ram,
        watch_target: 0,
        platform: &platform,
        guest_ram: &mut guest_ram,
        nvme_io_worker: &mut vcpu_nvme_io_worker(0, ram as usize, len),
        supervision: &supervision,
        services: &mut services,
        // Without HDA or a GPU these start no thread.
        hda_service_tick: &HdaServiceTick::start(&platform, ram, len),
        gpu_queue: &GpuQueueThread::start(&platform, ram, len),
        media_lease: &lease,
        fatal_vcpu_run_error: &mut false,
    };
    // SAFETY: no vCPU exists or runs, and `backing` outlives every use of `ram`.
    unsafe {
        let mut boot = BootGeneration::start(&mut probe, 1);
        boot.after_exit(&mut probe, true, true).unwrap();
    }
    let due = services.input_control_wake.asked_wake();
    drop(services);
    let platform = Arc::into_inner(platform).expect("nothing else holds the platform");
    (due, platform.into_inner().unwrap())
}
