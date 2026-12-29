//! The Mac app sends one YUY2 frame per request on a local stream. No
//! camera data goes through a file, the console, the clipboard or run.log.
//! The device remains available with a black picture when disconnected.
use bridgevm_hvf::xhci::CAMERA_FRAME_BYTES;
use std::{
    fs,
    io::{self, Read, Write},
    os::{
        fd::AsRawFd,
        unix::{
            fs::MetadataExt,
            net::{UnixListener, UnixStream},
        },
    },
    path::PathBuf,
    time::{Duration, Instant},
};

const INTERVAL: Duration = Duration::from_nanos(33_333_333);

struct Listener {
    socket: UnixListener,
    path: PathBuf,
    id: (u64, u64),
    app: i32,
}

impl Listener {
    fn new(app: i32) -> io::Result<Self> {
        let path = PathBuf::from(format!(
            "/private/tmp/bridgevm-camera-{}-{}.sock",
            app,
            std::process::id()
        ));
        let socket = UnixListener::bind(&path)?;
        let meta = fs::symlink_metadata(&path)?;
        let listener = Self {
            socket,
            path,
            id: (meta.dev(), meta.ino()),
            app,
        };
        listener.socket.set_nonblocking(true)?;
        Ok(listener)
    }

    fn connection(&self) -> Option<UnixStream> {
        let (stream, _) = self.socket.accept().ok()?;
        stream.set_nonblocking(true).ok()?;
        let mut pid: libc::pid_t = -1;
        let mut length = std::mem::size_of_val(&pid) as libc::socklen_t;
        // SAFETY: getsockopt fills exactly the pid-sized local output buffer.
        let got = unsafe {
            libc::getsockopt(
                stream.as_raw_fd(),
                libc::SOL_LOCAL,
                libc::LOCAL_PEERPID,
                (&mut pid as *mut libc::pid_t).cast(),
                &mut length,
            )
        };
        if got != 0 || pid != self.app {
            return None;
        }
        let size: libc::c_int = 1 << 20;
        // SAFETY: setsockopt reads one integer. With less room poll can
        // still accumulate a frame across several nonblocking reads.
        unsafe {
            libc::setsockopt(
                stream.as_raw_fd(),
                libc::SOL_SOCKET,
                libc::SO_RCVBUF,
                (&size as *const libc::c_int).cast(),
                std::mem::size_of_val(&size) as _,
            );
        }
        Some(stream)
    }
}

impl Drop for Listener {
    fn drop(&mut self) {
        if fs::symlink_metadata(&self.path).is_ok_and(|m| (m.dev(), m.ino()) == self.id) {
            let _ = fs::remove_file(&self.path);
        }
    }
}

pub(super) struct CameraFeed {
    listener: Option<Listener>,
    peer: Option<UnixStream>,
    next: Instant,
    requested: Option<Instant>,
    received: usize,
    pixels: Vec<u8>,
    pending: Vec<u8>,
    last: Option<Instant>,
    black: Vec<u8>,
}
impl CameraFeed {
    pub(super) fn new(app: Option<i32>) -> Self {
        let listener = app.and_then(|pid| {
            Listener::new(pid)
                .map_err(|e| eprintln!("BVCAMERA unavailable {e}"))
                .ok()
        });
        Self {
            listener,
            peer: None,
            next: Instant::now(),
            requested: None,
            received: 0,
            pixels: vec![0; CAMERA_FRAME_BYTES],
            pending: vec![0; CAMERA_FRAME_BYTES],
            last: None,
            black: [16, 128].repeat(CAMERA_FRAME_BYTES / 2),
        }
    }

    /// Try one reply. Never wait on a host camera or on a reader that closed.
    fn poll(&mut self, now: Instant, stream: &mut UnixStream) -> io::Result<bool> {
        let fresh = match self.requested {
            Some(when) => {
                while self.received != CAMERA_FRAME_BYTES {
                    match stream.read(&mut self.pending[self.received..]) {
                        Ok(0) => return Err(io::ErrorKind::UnexpectedEof.into()),
                        Ok(n) => self.received += n,
                        Err(e) if e.kind() == io::ErrorKind::WouldBlock => return Ok(false),
                        Err(e) => return Err(e),
                    }
                }
                self.received = 0;
                self.requested = None;
                // A late reply at the end of a pause must not supply a new stream.
                now.saturating_duration_since(when) < Duration::from_millis(250)
            }
            None => false,
        };
        stream.write_all(&[1])?;
        self.requested = Some(now);
        Ok(fresh)
    }

    /// Called only with a USB read outstanding. Each request leaves one more in
    /// flight so capturing the next frame overlaps Windows consuming this one.
    pub(super) fn frame(&mut self, now: Instant) -> Option<&[u8]> {
        if now < self.next {
            return None;
        }
        let fresh = if let Some(mut peer) = self
            .peer
            .take()
            .or_else(|| self.listener.as_ref().and_then(Listener::connection))
        {
            match self.poll(now, &mut peer) {
                Ok(fresh) => {
                    self.peer = Some(peer);
                    fresh
                }
                Err(_) => {
                    self.received = 0;
                    self.requested = None;
                    self.last = None;
                    self.pending.fill(0);
                    self.pixels.fill(0);
                    false
                }
            }
        } else {
            false
        };
        self.next = (self.next + INTERVAL).max(now + INTERVAL / 2);
        if fresh {
            std::mem::swap(&mut self.pixels, &mut self.pending);
            self.last = Some(now);
        }
        let recent = self
            .last
            .is_some_and(|at| now.saturating_duration_since(at) < Duration::from_millis(250));
        Some(if recent { &self.pixels } else { &self.black })
    }

    pub(super) fn next(&self) -> Instant {
        self.next
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn black_until_a_complete_reply_from_the_app_and_black_again_on_close() {
        let pid = std::process::id() as i32;
        let mut feed = CameraFeed::new(Some(pid));
        let mut now = feed.next();
        let black = [16, 128].repeat(CAMERA_FRAME_BYTES / 2);
        assert!(feed.frame(now).unwrap() == black);
        let listener = feed.listener.as_mut().unwrap();
        let wrong = UnixStream::connect(&listener.path).unwrap();
        listener.app = pid + 1;
        assert!(listener.connection().is_none());
        drop(wrong);
        listener.app = pid;

        let mut app = UnixStream::connect(&listener.path).unwrap();
        now += INTERVAL;
        assert!(feed.frame(now).unwrap() == black);
        let mut request = [0; 1];
        app.read_exact(&mut request).unwrap();
        assert_eq!(request, [1]);
        app.write_all(&[77; 128]).unwrap();
        now += INTERVAL;
        assert!(feed.frame(now).unwrap() == black);
        assert_eq!(feed.received, 128);
        now += INTERVAL;
        // Fragment the rest without depending on a particular socket buffer size.
        for part in vec![77; CAMERA_FRAME_BYTES - 128].chunks(4096) {
            app.write_all(part).unwrap();
            feed.next = now;
            feed.frame(now).unwrap();
        }
        assert!(feed.pixels.iter().all(|b| *b == 77));
        assert_eq!(feed.last, Some(now));
        app.read_exact(&mut request).unwrap();
        drop(app);
        assert!(feed.frame(now + INTERVAL).unwrap() == black);
    }

    #[test]
    fn restoring_a_camera_with_the_setting_off_never_listens_for_video() {
        let mut feed = CameraFeed::new(None);
        assert!(feed.listener.is_none());
        assert!(feed.frame(Instant::now()).unwrap() == [16, 128].repeat(CAMERA_FRAME_BYTES / 2));
    }
}
