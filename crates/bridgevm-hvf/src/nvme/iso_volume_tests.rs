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
    let image_key = "diskimage-class=CRawDiskImage";
    let attached = run(
        "hdiutil",
        &[
            "attach",
            "-readonly",
            "-nomount",
            "-imagekey",
            image_key,
            raw,
        ],
    );
    let whole_disk = attached.split_whitespace().next().unwrap();
    let slice = format!("{whole_disk}s1");
    let checked = Command::new("/sbin/fsck_exfat")
        .args(["-n", &slice])
        .output();
    run("hdiutil", &["detach", "-force", whole_disk]);

    // diskutil mount can hang on macOS 27. Like the setup media builder, use
    // hdiutil and an owned mountpoint even when TMPDIR ignores ownership.
    let host = run("getconf", &["DARWIN_USER_TEMP_DIR"]);
    let template = format!("{}/bv-iso-mount.XXXXXX", host.trim_end());
    let mount = run("mktemp", &["-d", &template]);
    let mount = mount.trim_end();
    let mounted = Command::new("hdiutil")
        .args([
            "attach",
            "-readonly",
            "-nobrowse",
            "-mountpoint",
            mount,
            "-imagekey",
            image_key,
            raw,
        ])
        .output()
        .unwrap();
    let read = std::fs::read(Path::new(mount).join(FILE_NAME));
    if mounted.status.success() {
        run("hdiutil", &["detach", "-force", mount]);
    }
    let _ = std::fs::remove_dir(mount);
    let _ = std::fs::remove_dir_all(&dir);
    let checked = checked.unwrap();
    assert!(checked.status.success(), "{checked:?}");
    assert!(mounted.status.success(), "{mounted:?}");
    assert!(read.unwrap() == contents[..contents.len() - 3]);
}
