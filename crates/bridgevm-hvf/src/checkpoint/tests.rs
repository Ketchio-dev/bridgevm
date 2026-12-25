use super::*;
use std::fs;
use std::path::PathBuf;

const PAGE: usize = 64 * 1024;

struct Dir(PathBuf);

impl Dir {
    fn new(label: &str) -> Self {
        let path = std::env::temp_dir().join(format!("bv-suspend-{label}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&path);
        fs::create_dir_all(&path).unwrap();
        Self(path)
    }
}

impl Drop for Dir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn vcpu(pc: u64) -> VcpuRegisterBundle {
    VcpuRegisterBundle {
        x: std::array::from_fn(|index| pc + index as u64),
        pc,
        fpcr: 1,
        fpsr: 2,
        cpsr: 0x3c5,
        sys_regs: vec![(0xc080, 1)],
        simd: [[7; 16]; 32],
        gic_icc_regs: vec![(0xc230, 1)],
        vtimer_offset: 7,
        vtimer_masked: true,
    }
}

fn saved() -> SavedVm {
    SavedVm {
        shape: "4 CPUs".into(),
        disks: vec![DiskStamp {
            len: 512,
            modified_s: -1,
            modified_ns: 999,
        }],
        disc: Some("/discs/é.iso".into()),
        vars: [4; 32],
        guest_count: 0x1234_5678_9abc,
        vcpus: vec![Some(vcpu(0x4000_1000)), None, Some(vcpu(0x4000_2000))],
        gic: vec![5, 6, 7],
        devices: vec![9; 100],
    }
}

/// RAM with data at both ends and in the middle, and zeros between.
fn ram() -> Vec<u8> {
    let mut ram = vec![0u8; 1024 * PAGE + 4096]; // APFS keeps small files whole
    ram[0] = 1;
    ram[517 * PAGE + 5] = 2;
    *ram.last_mut().unwrap() = 3;
    ram
}

#[test]
fn a_saved_vm_reads_back_the_same_and_its_zero_pages_take_no_space() {
    use std::os::unix::fs::MetadataExt;
    let dir = Dir::new("round-trip");
    let path = dir.0.join("suspend.state");
    let ram = ram();
    saved().save(&path, &ram).unwrap();
    let meta = fs::metadata(&path).unwrap();
    assert_eq!(meta.mode() & 0o777, 0o600);
    assert!(
        meta.blocks() * 512 < meta.len() / 2,
        "zero pages were written"
    );

    let file = SavedVmFile::open(&path).unwrap();
    let mut read = vec![0u8; ram.len()];
    file.read_ram(&mut read).unwrap();
    assert!(read == ram);
    assert!(
        file.read_ram(&mut vec![0u8; PAGE]).is_err(),
        "another RAM size"
    );
    let (state, expected) = (&file.state, saved());
    assert_eq!(state.shape, expected.shape);
    assert_eq!(state.disks, expected.disks);
    assert_eq!((state.vars, &state.disc), (expected.vars, &expected.disc));
    assert_eq!(state.guest_count, expected.guest_count);
    assert_eq!(
        (&state.gic, &state.devices),
        (&expected.gic, &expected.devices)
    );
    let pcs: Vec<_> = state
        .vcpus
        .iter()
        .map(|cpu| cpu.as_ref().map(|cpu| (cpu.pc, cpu.x[30])))
        .collect();
    assert_eq!(
        pcs,
        [
            Some((0x4000_1000, 0x4000_101e)),
            None,
            Some((0x4000_2000, 0x4000_201e))
        ]
    );

    discard(&path).unwrap();
    assert!(!path.exists());
    discard(&path).unwrap();
}

#[test]
fn a_failed_or_cut_short_save_never_looks_like_a_suspended_vm() {
    let dir = Dir::new("cut");
    let path = dir.0.join("suspend.state");
    saved().save(&path, &ram()).unwrap();
    // A killed save left its staged file; the next one replaces it.
    fs::write(path.with_extension("saving"), b"half").unwrap();
    saved().save(&path, &ram()).unwrap();
    assert_eq!(fs::read_dir(&dir.0).unwrap().count(), 1);

    let whole = fs::read(&path).unwrap();
    for len in [0, 10, 24, whole.len() / 2, whole.len() - 1] {
        fs::write(&path, &whole[..len]).unwrap();
        assert!(SavedVmFile::open(&path).is_err(), "accepted {len} bytes");
    }
    let mut unfinished = whole;
    unfinished[..24].fill(0); // the header is written last
    fs::write(&path, unfinished).unwrap();
    assert!(SavedVmFile::open(&path).is_err());
    assert!(saved()
        .save(&dir.0.join("absent/suspend.state"), &ram())
        .is_err());
}

/// The guest runs on after a failed save, so nothing may be left that looks like
/// a suspended VM: also when only the directory's sync after the rename failed.
#[test]
fn a_save_whose_name_is_not_durable_leaves_no_suspended_vm() {
    use std::os::unix::fs::PermissionsExt;
    let dir = Dir::new("unsynced");
    let mode = |mode| fs::set_permissions(&dir.0, fs::Permissions::from_mode(mode)).unwrap();
    // Files can be made and renamed here, but the directory can't be opened to sync it.
    mode(0o300);
    let result = saved().save(&dir.0.join("suspend.state"), &ram());
    mode(0o700);
    assert!(result.is_err());
    assert_eq!(fs::read_dir(&dir.0).unwrap().count(), 0);
}

#[test]
fn a_disk_written_since_the_suspend_has_another_stamp() {
    let dir = Dir::new("stamp");
    let disk = dir.0.join("disk.raw");
    fs::write(&disk, [0u8; 4096]).unwrap();
    let stamp = DiskStamp::of(&disk).unwrap();
    assert_eq!(DiskStamp::of(&disk).unwrap(), stamp);
    std::thread::sleep(std::time::Duration::from_millis(5));
    std::os::unix::fs::FileExt::write_all_at(
        &fs::OpenOptions::new().write(true).open(&disk).unwrap(),
        &[1],
        9,
    )
    .unwrap();
    assert_ne!(DiskStamp::of(&disk).unwrap(), stamp);
}
