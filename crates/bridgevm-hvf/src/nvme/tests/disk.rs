//! The raw-file backing store on its own.

use super::super::*;
use super::helpers::temp_path;
use std::io::{ErrorKind, Seek, SeekFrom};

fn raw(disk: &mut DiskBackend) -> &mut RawFileDisk {
    let DiskBackend::RawFile(raw) = disk else {
        panic!("expected a raw-file disk");
    };
    raw
}

/// Every written chunk of a read-only disk stays in RAM, so a guest walking a
/// large image must meet an error, not the host an out-of-memory.
#[test]
fn the_overlay_quota_refuses_new_chunks_and_keeps_the_ones_it_has() {
    let path = temp_path("overlay-quota");
    std::fs::write(&path, vec![0x3c; 65536]).unwrap();
    let mut disk = DiskBackend::raw_file(&path, false).unwrap();
    raw(&mut disk).overlay_quota_bytes = 2 * FILE_OVERLAY_CHUNK_SIZE;
    disk.write_at(1024, &[0xcd; 64]).unwrap();
    assert_eq!(raw(&mut disk).overlay_backing_reads, 1);
    // A whole new chunk needs nothing from the file.
    disk.write_at(FILE_OVERLAY_CHUNK_SIZE, &[0xef; 4096])
        .unwrap();
    assert_eq!(raw(&mut disk).overlay_backing_reads, 1);
    let refused = disk.write_at(3 * FILE_OVERLAY_CHUNK_SIZE, &[1; 16]);
    assert_eq!(refused.unwrap_err().kind(), ErrorKind::OutOfMemory);
    disk.write_at(2048, &[0xab; 64]).unwrap();
    assert_eq!(disk.read_at(1024, 64).unwrap(), [0xcd; 64]);
    assert_eq!(disk.read_at(2048, 64).unwrap(), [0xab; 64]);
    assert_eq!(
        disk.read_at(3 * FILE_OVERLAY_CHUNK_SIZE, 16).unwrap(),
        [0x3c; 16]
    );
    let _ = std::fs::remove_file(path);
}

/// Clones of a `File` share one offset, so seek-based I/O would race between
/// the vCPUs and the flush worker.
#[test]
fn disk_io_leaves_the_shared_file_offset_alone() {
    for write_back in [true, false] {
        let path = temp_path("shared-offset");
        std::fs::write(&path, vec![0x3c; 8192]).unwrap();
        let mut disk = DiskBackend::raw_file(&path, write_back).unwrap();
        (&*raw(&mut disk).file).seek(SeekFrom::Start(4096)).unwrap();
        disk.write_at(1024, &[0xab; 512]).unwrap();
        assert_eq!(disk.read_at(1024, 512).unwrap(), [0xab; 512]);
        assert_eq!((&*raw(&mut disk).file).stream_position().unwrap(), 4096);
        let _ = std::fs::remove_file(path);
    }
}
