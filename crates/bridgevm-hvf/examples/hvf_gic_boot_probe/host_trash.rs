//! A Mac file deleted in Windows goes to the Mac's Trash.

use super::{msg_send_i64, msg_send_id, msg_send_id_id, ns_string, objc_getClass, objc_msgSend, sel, with_autorelease_pool, ObjcId, Sel};
use std::io;
use std::path::Path;

/// NSFeatureUnsupportedError: the volume has no Trash (some network volumes).
const NO_TRASH: i64 = 3328;

#[cfg(test)]
thread_local! {
    /// Where tests' files go instead of the user's Trash; None is a volume without one.
    pub(crate) static TEST_TRASH: std::cell::RefCell<Option<std::path::PathBuf>> = const { std::cell::RefCell::new(None) };
}

#[cfg(test)]
pub(crate) fn move_to_trash(path: &Path) -> io::Result<()> {
    TEST_TRASH.with(|dir| match &*dir.borrow() {
        Some(dir) => std::fs::rename(path, dir.join(path.file_name().unwrap())),
        None => Err(io::ErrorKind::Unsupported.into()),
    })
}

/// Move the file at `path` to its volume's Trash; `Unsupported` when that has none.
#[cfg(not(test))]
pub(crate) use trash_item as move_to_trash;

pub(crate) fn trash_item(path: &Path) -> io::Result<()> {
    type Trash = unsafe extern "C" fn(ObjcId, Sel, ObjcId, *mut ObjcId, *mut ObjcId) -> i8;
    with_autorelease_pool(|| {
        // SAFETY: documented Foundation calls with live autoreleased objects; the resulting URL is
        // not asked for, and `error` is written only on failure.
        unsafe {
            let url = msg_send_id_id(objc_getClass(c"NSURL".as_ptr()), sel(b"fileURLWithPath:\0"), ns_string(&path.to_string_lossy()));
            let files = msg_send_id(objc_getClass(c"NSFileManager".as_ptr()), sel(b"defaultManager\0"));
            let send: Trash = std::mem::transmute(objc_msgSend as *const ());
            let mut error: ObjcId = std::ptr::null_mut();
            if send(files, sel(b"trashItemAtURL:resultingItemURL:error:\0"), url, std::ptr::null_mut(), &mut error) != 0 {
                return Ok(());
            }
            match msg_send_i64(error, sel(b"code\0")) {
                NO_TRASH => Err(io::ErrorKind::Unsupported.into()),
                code => Err(io::Error::other(format!("Trash error {code}"))),
            }
        }
    })
}

/// The real call, on a file that is not there: nothing reaches the user's Trash.
#[test]
fn foundation_answers_for_a_missing_file() {
    let error = trash_item(Path::new("/nonexistent/bridgevm")).unwrap_err();
    assert!(error.to_string().starts_with("Trash error "), "{error}");
}
