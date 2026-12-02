use super::{FRAME_REQUEST_MARKER, FRAME_REQUEST_MARKER_OFFSET, FRAME_REQUEST_OFFSET};
use crate::display_fb::DisplayFramebuffer;
use crate::ramfb::DRM_FORMAT_XRGB8888;
use crate::virtio_gpu::{FbSink, Rect};
use std::fs::OpenOptions;
use std::os::unix::fs::{FileExt, MetadataExt};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

fn test_path() -> PathBuf {
    static NEXT: AtomicU64 = AtomicU64::new(0);
    let dir = std::env::temp_dir().join(format!(
        "bridgevm-display-fb-requests-{}-{}",
        std::process::id(),
        NEXT.fetch_add(1, Ordering::Relaxed)
    ));
    std::fs::create_dir_all(&dir).unwrap();
    dir.join("display.fb")
}

/// What a reader does: `pwrite` the request word into the header.
fn post(path: &Path, request: u64) {
    let file = OpenOptions::new().write(true).open(path).unwrap();
    let at = FRAME_REQUEST_OFFSET as u64;
    file.write_all_at(&request.to_le_bytes(), at).unwrap();
}

fn words(path: &Path) -> (u64, u32) {
    let file = std::fs::read(path).unwrap();
    let request = &file[FRAME_REQUEST_OFFSET..FRAME_REQUEST_OFFSET + 8];
    let marker = &file[FRAME_REQUEST_MARKER_OFFSET..FRAME_REQUEST_MARKER_OFFSET + 4];
    (
        u64::from_le_bytes(request.try_into().unwrap()),
        u32::from_le_bytes(marker.try_into().unwrap()),
    )
}

#[test]
fn a_writer_marks_its_file_and_reads_the_request_word_once_mapped() {
    let path = test_path();
    let mut fb = DisplayFramebuffer::at_path(&path);
    assert!(!fb.accept_frame_requests(), "nothing is mapped yet");
    assert_eq!(fb.frame_request(), None);
    fb.publish(1, 1, 4, DRM_FORMAT_XRGB8888, &[1, 2, 3, 4])
        .unwrap();
    assert_eq!(words(&path), (0, 0), "a plain publish takes no requests");
    assert_eq!(fb.frame_request(), Some(0));
    assert!(fb.accept_frame_requests());
    assert_eq!(words(&path), (0, FRAME_REQUEST_MARKER));
    post(&path, 0x1234_5678_9abc);
    assert_eq!(fb.frame_request(), Some(0x1234_5678_9abc));
    drop(fb);
    assert_eq!(words(&path), (0x1234_5678_9abc, 0), "watch stopped");
    std::fs::remove_dir_all(path.parent().unwrap()).unwrap();
}

#[test]
fn the_marker_follows_ramfb_virtio_and_back_on_one_inode() {
    let path = test_path();
    let mut device = FbSink::at_path(path.clone());
    let mut ramfb = DisplayFramebuffer::sharing(&device);
    ramfb
        .publish(1, 1, 4, DRM_FORMAT_XRGB8888, &[1; 4])
        .unwrap();
    assert!(ramfb.accept_frame_requests());
    let inode = std::fs::metadata(&path).unwrap().ino();
    post(&path, 5);
    device.write(1, 1, 4, DRM_FORMAT_XRGB8888, &[]);
    assert_eq!(words(&path), (5, FRAME_REQUEST_MARKER), "no device frame");
    let whole = Rect {
        x: 0,
        y: 0,
        width: 1,
        height: 1,
    };
    device.write_damage(1, 1, 4, DRM_FORMAT_XRGB8888, &[2; 4], whole);
    assert_eq!(words(&path), (5, 0), "virtio owns the newest frame");
    assert!(!ramfb
        .publish_yielding(Duration::MAX, 1, 1, 4, DRM_FORMAT_XRGB8888, &[3; 4])
        .unwrap());
    assert_eq!(words(&path), (5, 0), "a held ramfb write changes nothing");
    ramfb
        .publish(1, 1, 4, DRM_FORMAT_XRGB8888, &[3; 4])
        .unwrap();
    assert_eq!(
        words(&path),
        (5, FRAME_REQUEST_MARKER),
        "ramfb owns it again"
    );
    let file = std::fs::read(&path).unwrap();
    assert_eq!(u64::from_le_bytes(file[24..32].try_into().unwrap()), 6);
    assert_eq!(&file[64..], &[3; 4]);
    assert_eq!(std::fs::metadata(&path).unwrap().ino(), inode);
    drop(ramfb);
    std::fs::remove_dir_all(path.parent().unwrap()).unwrap();
}

#[test]
fn late_registration_and_old_writer_drop_do_not_change_the_newest_writers_marker() {
    let path = test_path();
    let mut device = FbSink::at_path(path.clone());
    let mut ramfb = DisplayFramebuffer::sharing(&device);
    ramfb
        .publish(1, 1, 4, DRM_FORMAT_XRGB8888, &[1; 4])
        .unwrap();
    // The device can publish between ramfb's first frame and watch registration.
    device.write(1, 1, 4, DRM_FORMAT_XRGB8888, &[2; 4]);
    assert!(
        ramfb.accept_frame_requests(),
        "registered for future frames"
    );
    assert_eq!(words(&path), (0, 0), "cannot mark a virtio frame");
    let mut next = ramfb.share();
    next.publish(1, 1, 4, DRM_FORMAT_XRGB8888, &[3; 4]).unwrap();
    assert!(next.accept_frame_requests());
    drop(ramfb);
    assert_eq!(
        words(&path),
        (0, FRAME_REQUEST_MARKER),
        "new watcher remains"
    );
    drop(next);
    assert_eq!(words(&path), (0, 0));
    std::fs::remove_dir_all(path.parent().unwrap()).unwrap();
}

#[test]
fn growth_and_an_inode_replacement_keep_the_watch_and_marker_with_the_original_file() {
    let path = test_path();
    let mut fb = DisplayFramebuffer::at_path(&path);
    fb.publish(1, 1, 4, DRM_FORMAT_XRGB8888, &[1, 2, 3, 4])
        .unwrap();
    assert!(fb.accept_frame_requests());
    post(&path, 77);
    fb.publish(1, 1, 4, DRM_FORMAT_XRGB8888, &[5, 6, 7, 8])
        .unwrap();
    assert_eq!(words(&path), (77, FRAME_REQUEST_MARKER));
    let original = path.with_file_name("original.fb");
    std::fs::rename(&path, &original).unwrap();
    let mut next = DisplayFramebuffer::at_path(&path);
    next.publish(1, 1, 4, DRM_FORMAT_XRGB8888, &[3; 4]).unwrap();
    assert!(next.accept_frame_requests());
    // Even on first mapping by a shared writer, keep the original inode.
    let mut peer = fb.share();
    peer.publish(1, 1, 4, DRM_FORMAT_XRGB8888, &[4; 4]).unwrap();
    assert_eq!(words(&original), (77, 0));
    assert_eq!(words(&path), (0, FRAME_REQUEST_MARKER));
    let watched = fb.frame_request_file().unwrap();
    assert_eq!(
        watched.metadata().unwrap().ino(),
        std::fs::metadata(&original).unwrap().ino()
    );
    fb.publish(4, 4, 16, DRM_FORMAT_XRGB8888, &[9; 64]).unwrap();
    assert_eq!(words(&original), (77, FRAME_REQUEST_MARKER));
    assert_eq!(fb.frame_request(), Some(77));
    drop(fb);
    assert_eq!(words(&original), (77, 0));
    assert_eq!(words(&path), (0, FRAME_REQUEST_MARKER));
    drop(next);
    std::fs::remove_dir_all(path.parent().unwrap()).unwrap();
}
