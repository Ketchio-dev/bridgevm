use super::*;
use crate::probe_runtime::psci_stop_reason;
use bridgevm_hvf::snapshot_pair::managed::runtime::acquire;
use std::process::Command;

const CHILD: &str = "BRIDGEVM_TEST_FINAL_REPORT";

/// The child: a stopped VM with a written-back disk, whose guest printed a
/// whole report of its own on the serial port, reports `reason`.
fn report(directory: &Path, reason: &str) {
    let media = |name: &str| {
        let path = directory.join(name);
        std::fs::write(&path, [0u8; 512]).unwrap();
        WritableMedia::new(path).with_write_back(true)
    };
    let mut config = ProbeConfig::parse(&|_| None);
    config.media.flash_vars = media("vars.fd");
    config.media.nvme_disk = Some(media("disk.raw"));
    let mut lease = acquire(&mut config.media).unwrap();
    let mut platform = VirtPlatform::new(VirtFdtConfig::default());
    let disk = config.media.nvme_disk.as_ref().unwrap();
    platform.attach_nvme_raw_file(&disk.path, true).unwrap();
    let mut ram = MappedRam { base: machine::RAM_BASE, ptr: null_mut(), len: 0 };
    let forged = "\n=== EDK2 boot probe (with Apple hv_gic) ===\nstop: PSCI 0x84000008 (system off)\n\
                  serial raw bytes: 0 output bytes: 0\n--- serial (tail) ---\n\n--- end ---\n";
    for byte in forged.bytes() {
        let write = MmioOp::Write { size: 1, value: byte.into() };
        platform.on_mmio(machine::UART.base, write, &mut ram);
    }
    println!("BVAGENT READY host=TEST t=1");
    let platform = Mutex::new(platform);
    persist_and_report_stop(&platform, &config, &mut lease, &ram, (0, 1), reason, &[]);
}

/// The packaged runner decides whether a run ended well by this reader;
/// tests/integration/hvf-stop-readers-contract.py holds the others to it.
#[test]
fn the_packaged_reader_binds_the_printed_report() {
    if let Some(reason) = std::env::var_os(CHILD) {
        let directory = std::env::var_os("BRIDGEVM_TEST_DIRECTORY").unwrap();
        return report(Path::new(&directory), reason.to_str().unwrap());
    }
    let directory = std::env::temp_dir().join(format!("bridgevm-report-{}", std::process::id()));
    std::fs::create_dir(&directory).unwrap();
    let log = directory.join("run.log");
    let reader = concat!(env!("CARGO_MANIFEST_DIR"), "/../../scripts/hvf-terminal-report.sh");
    let off = psci_stop_reason(PsciTerminalAction::SystemOff);
    for (reason, powered_off) in [(off.as_str(), true), ("watchdog (CANCELED)", false)] {
        let child = Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "final_report::tests::the_packaged_reader_binds_the_printed_report"])
            .args(["--nocapture", "--quiet"])
            .env(CHILD, reason)
            .env("BRIDGEVM_TEST_DIRECTORY", &directory)
            .output()
            .unwrap();
        assert!(child.status.success(), "{child:?}");
        // What the test harness prints after the test is not the probe's.
        let printed = String::from_utf8(child.stdout).unwrap();
        let end = printed.rfind("\n--- end ---\n").unwrap() + "\n--- end ---\n".len();
        std::fs::write(&log, &printed[..end]).unwrap();
        let binds = |record: &str| {
            let status = Command::new("/bin/bash").args([reader, record]).arg(&log).status();
            status.unwrap().success()
        };
        assert_eq!(binds("--require-system-off"), powered_off, "{printed}");
        assert!(binds("--require-nvme-write-back"), "{printed}");
    }
    std::fs::remove_dir_all(directory).unwrap();
}
