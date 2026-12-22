use super::fixtures::{pattern, Scratch, MIB};
use super::parallels::{DESCRIPTOR, HEADER_BYTES, IN_USE, MAGIC, MAGIC_EXT, TOP_GUID};
use super::*;
use std::fs;
use std::path::PathBuf;

const ROOT_GUID: &str = "{11111111-2222-3333-4444-555555555555}";
const NO_GUID: &str = "{00000000-0000-0000-0000-000000000000}";
/// The cluster size of current Parallels disks, in sectors.
const TRACKS: usize = 2048;

/// An expanding image whose clusters are stored in the order given.
fn hds(extended: bool, tracks: usize, sectors: usize, clusters: &[(usize, Vec<u8>)]) -> Vec<u8> {
    let cluster = tracks * 512;
    let entries = sectors.div_ceil(tracks);
    let data = (HEADER_BYTES as usize + entries * 4).div_ceil(cluster) * cluster;
    let mut file = vec![0u8; data];
    file[..16].copy_from_slice(if extended { MAGIC_EXT } else { MAGIC });
    for (at, value) in [
        (16, 2),
        (28, tracks),
        (32, entries),
        (36, sectors),
        (48, data / 512),
    ] {
        file[at..at + 4].copy_from_slice(&(value as u32).to_le_bytes());
    }
    file[44..48].copy_from_slice(b"pd17"); // as Parallels Desktop leaves a closed disk
    for (index, bytes) in clusters {
        let unit = if extended { cluster } else { 512 };
        let entry = (file.len() / unit) as u32;
        let slot = HEADER_BYTES as usize + index * 4;
        file[slot..slot + 4].copy_from_slice(&entry.to_le_bytes());
        file.extend_from_slice(bytes);
    }
    file
}

fn image(guid: &str, kind: &str, file: &str) -> String {
    format!("<Image><GUID>{guid}</GUID><Type>{kind}</Type><File>{file}</File></Image>")
}

fn descriptor(
    sectors: usize,
    storages: &[(usize, usize, String)],
    shots: &[(&str, &str)],
) -> String {
    let storages: String = storages
        .iter()
        .map(|(start, end, images)| {
            format!("<Storage><Start>{start}</Start><End>{end}</End><Blocksize>2048</Blocksize>{images}</Storage>")
        })
        .collect();
    let shots: String = shots
        .iter()
        .map(|(id, parent)| {
            format!("<Shot><GUID>{id}</GUID><ParentGUID>{parent}</ParentGUID></Shot>")
        })
        .collect();
    format!(
        "<?xml version='1.0' encoding='UTF-8'?>\n<Parallels_disk_image Version=\"1.0\">\
         <Disk_Parameters><Disk_size>{sectors}</Disk_size><LogicSectorSize>512</LogicSectorSize>\
         <Padding>0</Padding><Encryption><Engine>{NO_GUID}</Engine><Data></Data></Encryption>\
         </Disk_Parameters><StorageData>{storages}</StorageData><Snapshots>{shots}</Snapshots>\
         </Parallels_disk_image>\n"
    )
}

fn bundle(s: &Scratch, xml: &str, files: &[(&str, &[u8])]) -> PathBuf {
    let folder = s.path("Windows 11.hdd");
    let _ = fs::remove_dir_all(&folder);
    fs::create_dir(&folder).unwrap();
    fs::write(folder.join(DESCRIPTOR), xml).unwrap();
    for (name, bytes) in files {
        fs::write(folder.join(name), bytes).unwrap();
    }
    folder
}

/// Convert, checking that a refusal leaves nothing behind.
fn convert(s: &Scratch, src: &Path) -> std::result::Result<Vec<u8>, ConvertError> {
    let dst = s.path("out.raw");
    let _ = fs::remove_file(&dst);
    let result = convert_to_raw(src, &dst, |_| {});
    let left = fs::read_dir(&s.0)
        .unwrap()
        .filter(|entry| {
            let name = entry.as_ref().unwrap().file_name();
            name.to_string_lossy().contains("out.raw")
        })
        .count();
    assert_eq!(left, usize::from(result.is_ok()));
    result.map(|size| {
        let raw = fs::read(&dst).unwrap();
        assert_eq!(raw.len() as u64, size);
        raw
    })
}

fn refusal(s: &Scratch, src: &Path) -> Refusal {
    match convert(s, src) {
        Err(ConvertError::Refused(refusal)) => refusal,
        other => panic!("expected a refusal, got {other:?}"),
    }
}

/// A disk with one expanding image, and the raw bytes it describes.
fn single(s: &Scratch) -> (PathBuf, Vec<u8>) {
    let mut raw = vec![0u8; 4 * MIB];
    raw[MIB..2 * MIB].copy_from_slice(&pattern(MIB, 1));
    let xml = descriptor(
        8192,
        &[(0, 8192, image(TOP_GUID, "Compressed", "a.hds"))],
        &[(TOP_GUID, NO_GUID)],
    );
    let file = hds(false, TRACKS, 8192, &[(1, pattern(MIB, 1))]);
    (bundle(s, &xml, &[("a.hds", &file)]), raw)
}

#[test]
fn both_expanding_formats_and_a_plain_file_convert() {
    let s = Scratch::new("prl-formats");
    // 63-sector clusters are what old versions wrote; the last cluster is partial.
    for (extended, tracks) in [(false, TRACKS), (true, TRACKS), (false, 63), (true, 63)] {
        let cluster = tracks * 512;
        let sectors = 5 * tracks - 7;
        let mut raw = vec![0u8; 5 * cluster];
        let clusters = [
            (4, pattern(cluster, 1)),
            (0, pattern(cluster, 2)),
            (1, pattern(cluster, 3)),
        ];
        for (index, bytes) in &clusters {
            raw[index * cluster..(index + 1) * cluster].copy_from_slice(bytes);
        }
        raw.truncate(sectors * 512);
        let file = hds(extended, tracks, sectors, &clusters);
        // Alone, as very old versions kept it, and in its folder.
        assert!(convert(&s, &s.write("old.hdd", &file)).unwrap() == raw);
        let xml = descriptor(
            sectors,
            &[(0, sectors, image(TOP_GUID, "Compressed", "a.hds"))],
            &[(TOP_GUID, NO_GUID)],
        );
        assert!(convert(&s, &bundle(&s, &xml, &[("a.hds", &file)])).unwrap() == raw);
        let xml = xml.replace("Compressed", "Plain");
        assert!(convert(&s, &bundle(&s, &xml, &[("a.hds", &raw)])).unwrap() == raw);
    }
}

#[test]
fn a_split_disk_with_snapshots_converts_to_its_current_state() {
    let s = Scratch::new("prl-chain");
    let (a, b) = (3 * TRACKS, 7 * TRACKS); // two parts: clusters 0-2 and 3-6
    let base = pattern(3 * MIB, 1);
    let storages = [
        // Listed out of order, and a file name that needs unescaping.
        (
            a,
            b,
            image(TOP_GUID, "Compressed", "b &amp; top.hds")
                + &image(ROOT_GUID, "Compressed", "b.hds"),
        ),
        (
            0,
            a,
            image(ROOT_GUID, "Plain", "a.hds")
                + &image(TOP_GUID.to_uppercase().as_str(), "Compressed", "a-top.hds"),
        ),
    ];
    let shots = [(ROOT_GUID, NO_GUID), (TOP_GUID, ROOT_GUID)];
    let top_a = hds(false, TRACKS, a, &[(1, pattern(MIB, 2))]);
    let top_b = hds(
        true,
        TRACKS,
        b - a,
        &[(0, pattern(MIB, 3)), (2, vec![0; MIB])],
    );
    let base_b = hds(
        true,
        TRACKS,
        b - a,
        &[
            (3, pattern(MIB, 5)),
            (2, pattern(MIB, 4)),
            (0, pattern(MIB, 9)),
        ],
    );
    let files: [(&str, &[u8]); 4] = [
        ("a.hds", &base),
        ("a-top.hds", &top_a),
        ("b.hds", &base_b),
        ("b & top.hds", &top_b),
    ];

    let mut raw = base.clone();
    raw[MIB..2 * MIB].copy_from_slice(&pattern(MIB, 2)); // rewritten after the snapshot
    raw.extend(pattern(MIB, 3)); // rewritten
    raw.extend(vec![0; MIB]); // in neither file
    raw.extend(vec![0; MIB]); // rewritten with zeros: the old data must not come back
    raw.extend(pattern(MIB, 5)); // only in the snapshot
    let folder = bundle(&s, &descriptor(b, &storages, &shots), &files);
    assert!(convert(&s, &folder).unwrap() == raw);
    // A file chooser shows the folder's contents: picking any of them means the disk.
    assert!(convert(&s, &folder.join("a.hds")).unwrap() == raw);
    assert!(convert(&s, &folder.join(DESCRIPTOR)).unwrap() == raw);

    // TopGUID replaces the predefined name of the current image.
    let xml = descriptor(b, &storages, &shots).replace(
        "<Snapshots>",
        &format!("<Snapshots><TopGUID>{ROOT_GUID}</TopGUID>"),
    );
    let old = convert(&s, &bundle(&s, &xml, &files)).unwrap();
    assert!(old[..3 * MIB] == base[..] && old[3 * MIB..4 * MIB] == pattern(MIB, 9)[..]);
}

#[test]
fn disks_the_converter_cannot_read_are_refused() {
    let s = Scratch::new("prl-refused");
    let (folder, raw) = single(&s);
    assert!(convert(&s, &folder).unwrap() == raw);
    let xml = fs::read_to_string(folder.join(DESCRIPTOR)).unwrap();
    let file = fs::read(folder.join("a.hds")).unwrap();
    let missing = Refusal::Damaged("a Parallels disk file is missing");
    let snapshot = Refusal::Damaged("a Parallels snapshot is missing");
    let looped = format!("<ParentGUID>{TOP_GUID}</ParentGUID>");
    for (from, to, expected) in [
        (
            "{00000000-0000-0000-0000-000000000000}</Engine>",
            "{4fe8e0f4-0000-0000-0000-000000000000}</Engine>",
            Refusal::ParallelsEncrypted,
        ),
        (
            "<LogicSectorSize>512",
            "<LogicSectorSize>4096",
            Refusal::Sector4K,
        ),
        (
            "<Padding>0",
            "<Padding>1",
            Refusal::Unsupported("Parallels disk padding".into()),
        ),
        (">a.hds<", ">b.hds<", missing.clone()),
        (">a.hds<", "><", missing),
        (">a.hds<", ">../a.hds<", Refusal::ParallelsOutside),
        (">a.hds<", ">/etc/passwd<", Refusal::ParallelsOutside),
        (
            "<ParentGUID>{00000000-0000-0000-0000-000000000000}</ParentGUID>",
            looped.as_str(),
            snapshot.clone(),
        ),
        ("<Shot><GUID>{5", "<Shot><GUID>{6", snapshot),
        (
            "<Start>0",
            "<Start>2048",
            Refusal::Damaged("the parts do not cover the Parallels disk"),
        ),
        (
            "<End>8192",
            "<End>10240",
            Refusal::Damaged("a Parallels disk file is shorter than its part"),
        ),
        (
            "<Disk_size>8192",
            "<Disk_size>-1",
            Refusal::Damaged("Parallels disk descriptor"),
        ),
        (
            "<Disk_size>8192",
            "<Disk_size>99999999999999",
            Refusal::TooLarge,
        ),
    ] {
        assert!(xml.contains(from), "{from}");
        let folder = bundle(&s, &xml.replace(from, to), &[("a.hds", &file)]);
        assert_eq!(refusal(&s, &folder), expected, "{from} -> {to}");
    }

    let slot = HEADER_BYTES as usize + 4;
    for (at, value, expected) in [
        (44, IN_USE, Refusal::ParallelsInUse),
        (16, 3, Refusal::Unsupported("Parallels version 3".into())),
        (28, 0, Refusal::Damaged("Parallels cluster size")),
        (
            32,
            u32::MAX,
            Refusal::Damaged("Parallels cluster table is cut short"),
        ),
        (
            slot,
            1 << 20,
            Refusal::Damaged("a Parallels cluster is outside the file"),
        ),
    ] {
        let mut file = file.clone();
        file[at..at + 4].copy_from_slice(&value.to_le_bytes());
        let folder = bundle(&s, &xml, &[("a.hds", &file)]);
        assert_eq!(refusal(&s, &folder), expected, "header byte {at}");
    }

    // A link would let a downloaded disk pull any of the user's files into Windows.
    let folder = bundle(&s, &xml, &[]);
    std::os::unix::fs::symlink("/etc/passwd", folder.join("a.hds")).unwrap();
    assert_eq!(refusal(&s, &folder), Refusal::ParallelsOutside);
    // A folder that is not a disk.
    fs::remove_file(folder.join(DESCRIPTOR)).unwrap();
    assert_eq!(refusal(&s, &folder), Refusal::NotAnImage);
}
