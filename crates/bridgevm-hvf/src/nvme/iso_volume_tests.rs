use super::*;
use std::process::Command;

fn run(program: &str, args: &[&str]) -> String {
    let output = Command::new(program).args(args).output().unwrap();
    assert!(output.status.success(), "{program} {args:?}: {output:?}");
    String::from_utf8_lossy(&output.stdout).into_owned()
}

/// macOS checks and mounts the generated volume, and its file is the image.
#[test]
#[cfg(target_os = "macos")]
fn macos_accepts_the_volume_and_reads_the_image_back() {
    let dir = std::env::temp_dir().join(format!("bv-iso-volume-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let image = dir.join("some disc.iso");
    let contents: Vec<u8> = (0..3 * CLUSTER as u32 / 4 + 777)
        .flat_map(u32::to_le_bytes)
        .collect();
    std::fs::write(&image, &contents[..contents.len() - 3]).unwrap();

    let disk = IsoDisk::open(&image).unwrap();
    // Reads of every alignment agree with one whole read.
    let mut whole = vec![0u8; disk.byte_len() as usize];
    disk.read_at_into(0, &mut whole).unwrap();
    for start in [
        0,
        disk.head.len() - SECTOR,
        disk.head.len(),
        whole.len() - 3 * SECTOR,
    ] {
        let mut part = vec![1u8; 3 * SECTOR];
        disk.read_at_into(start as u64, &mut part).unwrap();
        assert!(part == whole[start..start + part.len()], "read at {start}");
    }

    let raw = dir.join("disk.dmg");
    std::fs::write(&raw, &whole).unwrap();
    let raw = raw.to_str().unwrap();
    let kind = "CRawDiskImage";
    let attached = run(
        "hdiutil",
        &[
            "attach",
            "-readonly",
            "-nomount",
            "-imagekey",
            &format!("diskimage-class={kind}"),
            raw,
        ],
    );
    let whole_disk = attached.split_whitespace().next().unwrap().to_owned();
    let slice = format!("{whole_disk}s1");
    let mount = dir.join("mount");
    std::fs::create_dir(&mount).unwrap();
    let checked = Command::new("/sbin/fsck_exfat")
        .args(["-n", &slice])
        .output()
        .unwrap();
    let mounted = Command::new("/usr/sbin/diskutil")
        .args([
            "mount",
            "readOnly",
            "-mountPoint",
            mount.to_str().unwrap(),
            &slice,
        ])
        .output()
        .unwrap();
    let read = std::fs::read(mount.join(FILE_NAME));
    run("hdiutil", &["detach", "-force", &whole_disk]);
    let _ = std::fs::remove_dir_all(&dir);
    assert!(checked.status.success(), "{checked:?}");
    assert!(mounted.status.success(), "{mounted:?}");
    assert!(read.unwrap() == contents[..contents.len() - 3]);
}
