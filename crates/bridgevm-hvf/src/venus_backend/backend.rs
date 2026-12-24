#![allow(non_camel_case_types)]
use super::*;

use std::{
    collections::{BTreeMap, BTreeSet},
    env,
    os::raw::{c_char, c_int, c_uint, c_void},
    sync::{
        atomic::{AtomicU64, Ordering},
        mpsc::{self, Receiver, Sender},
        Arc, Mutex, OnceLock,
    },
    thread::{self, JoinHandle},
    time::{Duration, Instant},
};

use crate::virtio_gpu_3d::Submit3dDiagnostic;
use crate::virtio_gpu_3d::{
    CapsetInfo, CompletedFence, Create3dArgs, CreateBlobArgs, MappedBlob, ScanoutMappedBlob,
    ScanoutPresentPending, ScanoutPresentResult, ScanoutSource, Submit3dResult, Transfer3dArgs,
    VirtioGpu3dBackend,
};

// Renderer SUBMIT_3D status and bounded diagnostic propagation.

impl VenusBackend {
    pub(crate) fn submit_renderer_command(&mut self, ctx_id: u32, cmdbuf: &[u8]) -> Submit3dResult {
        host_gl::rebind_last_context();
        let ndw = cmdbuf.len().div_ceil(4);
        let ret = if cmdbuf.is_empty() {
            unsafe { virgl_renderer_submit_cmd(std::ptr::null_mut(), ctx_id as c_int, 0) }
        } else {
            unsafe {
                virgl_renderer_submit_cmd(
                    cmdbuf.as_ptr() as *mut c_void,
                    ctx_id as c_int,
                    ndw as c_int,
                )
            }
        };
        if ret == 0 {
            return Submit3dResult::accepted();
        }

        eprintln!(
            "{}: submit_cmd ctx={ctx_id} bytes={} ret={ret}",
            self.protocol.label(),
            cmdbuf.len()
        );
        Submit3dResult {
            accepted: false,
            diagnostic: Some(take_submit_diagnostic(ret)),
        }
    }
}
// Conversion between virglrenderer's bounded submit diagnostic ABI and Rust values.

#[repr(C)]
#[derive(Debug, Clone, Copy, Default)]
pub(crate) struct VirglSubmitDiagnostic {
    pub renderer_status: c_int,
    pub command_offset_dwords: u32,
    pub command_id: u32,
    pub command_header: u32,
    pub resource_id: u32,
    pub flags: u32,
}

pub(crate) const VALID_COMMAND: u32 = 1 << 0;
pub(crate) const VALID_RESOURCE: u32 = 1 << 1;
pub(crate) const RESOURCE_FOUND: u32 = 1 << 2;
pub(crate) const RESOURCE_BACKED: u32 = 1 << 3;

pub(crate) fn take_submit_diagnostic(renderer_status: i32) -> Submit3dDiagnostic {
    let mut raw = VirglSubmitDiagnostic::default();
    if !renderer_extensions()
        .submit_diagnostic
        .is_some_and(|diagnostic| {
            // SAFETY: raw is a writable out buffer matching this renderer ABI.
            unsafe { diagnostic(&mut raw) == 0 }
        })
        || raw.renderer_status != renderer_status
    {
        return Submit3dDiagnostic {
            renderer_status,
            ..Submit3dDiagnostic::default()
        };
    }
    Submit3dDiagnostic {
        renderer_status,
        command_offset_dwords: (raw.flags & VALID_COMMAND != 0)
            .then_some(raw.command_offset_dwords),
        command_id: (raw.flags & VALID_COMMAND != 0).then_some(raw.command_id),
        command_header: (raw.flags & VALID_COMMAND != 0).then_some(raw.command_header),
        resource_id: (raw.flags & VALID_RESOURCE != 0).then_some(raw.resource_id),
        resource_found: (raw.flags & VALID_RESOURCE != 0)
            .then_some(raw.flags & RESOURCE_FOUND != 0),
        resource_backed: (raw.flags & VALID_RESOURCE != 0)
            .then_some(raw.flags & RESOURCE_BACKED != 0),
    }
}
// Thread-confined renderer forwarding for SUBMIT_3D.

/// Renderer-thread SUBMIT_3D failures. Their guest response was already OK.
static SUBMIT_FAILURES: AtomicU64 = AtomicU64::new(0);

impl ThreadedVenusBackend {
    /// Posts the submit and answers OK without waiting: the caller holds the
    /// platform lock, and a fenced response stays parked until its fence
    /// retires anyway. Jobs run in order, so the submit still precedes its
    /// fence and every later renderer call.
    pub(crate) fn submit_renderer_command(&self, ctx_id: u32, cmdbuf: &[u8]) -> Submit3dResult {
        let cmdbuf = cmdbuf.to_vec();
        self.dispatch(move |backend| {
            let result = backend.submit_3d(ctx_id, &cmdbuf);
            if !result.accepted {
                let failures = SUBMIT_FAILURES.fetch_add(1, Ordering::Relaxed) + 1;
                eprintln!(
                    "venus: SUBMIT_3D ctx={ctx_id} failed after its OK response (failure {failures}): {:?}",
                    result.diagnostic
                );
            }
        });
        Submit3dResult::accepted()
    }
}
// Renderer-worker receive loop, fence forwarding and the 1 ms renderer poll.

const VENUS_IDLE_POLL_INTERVAL: Duration = Duration::from_millis(1);

enum VenusWorkerWake {
    Message(VenusWorkerMessage),
    Idle,
    Disconnected,
}

fn wait_for_venus_worker(receiver: &Receiver<VenusWorkerMessage>) -> VenusWorkerWake {
    match receiver.recv_timeout(VENUS_IDLE_POLL_INTERVAL) {
        Ok(message) => VenusWorkerWake::Message(message),
        Err(std::sync::mpsc::RecvTimeoutError::Timeout) => VenusWorkerWake::Idle,
        Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => VenusWorkerWake::Disconnected,
    }
}

fn run_venus_worker(
    protocol: VirtioGpuRendererProtocol,
    receiver: Receiver<VenusWorkerMessage>,
    wake: Sender<VenusWorkerMessage>,
    init_sender: mpsc::SyncSender<Result<(), String>>,
    fence_tx: Sender<CompletedFence>,
) {
    let mut backend = match VenusBackend::new_for_protocol(protocol) {
        Ok(backend) => backend,
        Err(error) => {
            let _ = init_sender.send(Err(error));
            return;
        }
    };
    // The renderer's per-context sync threads call write_context_fence, which
    // wakes this loop through `wake`.
    backend.shared.lock().unwrap().wake_worker = Some(wake);
    let _ = init_sender.send(Ok(()));
    serve_venus_worker(&mut backend, &receiver, &fence_tx, &|| {
        if let Some(hook) = crate::virtio_gpu_3d::FENCE_DONE_HOOK.get() {
            hook();
        }
    });
    backend.shared.lock().unwrap().wake_worker = None;
}

/// Runs renderer jobs until shutdown. Forwards completed fences when the
/// renderer's sync threads report some, and polls the renderer at most every
/// `VENUS_IDLE_POLL_INTERVAL` however busy the channel is.
fn serve_venus_worker(
    backend: &mut VenusBackend,
    receiver: &Receiver<VenusWorkerMessage>,
    fence_tx: &Sender<CompletedFence>,
    fence_done: &dyn Fn(),
) {
    let mut next_poll = Instant::now();
    loop {
        match wait_for_venus_worker(receiver) {
            VenusWorkerWake::Message(VenusWorkerMessage::Run(job)) => job(backend),
            VenusWorkerWake::Message(VenusWorkerMessage::FencesRetired) => {
                forward_fences(backend.drain_completed_fences(), fence_tx, fence_done);
            }
            VenusWorkerWake::Message(VenusWorkerMessage::Shutdown) => {
                // Shutdown quiet is not a stall.
                backend.poll_watchdog.disarm();
                backend.reset();
                return;
            }
            VenusWorkerWake::Idle => {}
            VenusWorkerWake::Disconnected => return,
        }
        if !backend.contexts.is_empty() && Instant::now() >= next_poll {
            // VirGL fences have no sync thread without eventfd and retire
            // here. The poll also feeds the poll watchdog, and the drain
            // backs up the sync threads' wake.
            backend.poll_fences();
            forward_fences(backend.drain_completed_fences(), fence_tx, fence_done);
            next_poll = Instant::now() + VENUS_IDLE_POLL_INTERVAL;
        }
    }
}

/// Send retired fences to the device's channel in order, then run
/// `FENCE_DONE_HOOK` once. Nothing polls for fences, so the queue-thread pass
/// or vCPU exit that hook asks for is what delivers their parked responses.
fn forward_fences(
    fences: Vec<CompletedFence>,
    fence_tx: &Sender<CompletedFence>,
    fence_done: &dyn Fn(),
) {
    if fences.is_empty() {
        return;
    }
    for fence in fences {
        let _ = fence_tx.send(fence);
    }
    fence_done();
}

#[cfg(test)]
mod threaded_worker_tests {
    use super::*;
    use std::cell::Cell;

    fn fence(ctx_id: u32, fence_id: u64) -> CompletedFence {
        CompletedFence {
            ctx_id,
            ring_idx: 0,
            fence_id,
        }
    }

    /// No contexts, so the worker never calls into virglrenderer.
    fn renderer_free_backend(shared: Arc<Mutex<VenusShared>>) -> VenusBackend {
        VenusBackend {
            protocol: VirtioGpuRendererProtocol::Venus,
            shared,
            capsets: Vec::new(),
            contexts: Vec::new(),
            fence_capsets: BTreeMap::new(),
            outstanding_fences: BTreeMap::new(),
            mapped_resources: BTreeMap::new(),
            resources: BTreeSet::new(),
            resource_iovecs: BTreeMap::new(),
            resource_ids_scratch: Vec::new(),
            poll_stall: PollStallDetector::new(),
            last_poll_at: None,
            poll_watchdog: Arc::new(PollWatchdog::new()),
        }
    }

    #[test]
    fn forwarded_fences_keep_order_and_ask_for_one_exit() {
        let (tx, rx) = mpsc::channel();
        let exits = Cell::new(0);
        let exit = || exits.set(exits.get() + 1);
        forward_fences(Vec::new(), &tx, &exit);
        assert_eq!(exits.get(), 0, "nothing retired, no exit");
        forward_fences(vec![fence(12, 2), fence(11, 1), fence(12, 3)], &tx, &exit);
        assert_eq!(exits.get(), 1);
        let sent: Vec<_> = rx.try_iter().map(|f| (f.ctx_id, f.fence_id)).collect();
        assert_eq!(sent, [(12, 2), (11, 1), (12, 3)], "all sent, in order");
    }

    #[test]
    fn renderer_retired_fences_reach_the_vcpus_without_a_vcpu_poll() {
        let shared = Arc::new(Mutex::new(VenusShared::default()));
        let (sender, receiver) = mpsc::channel();
        shared.lock().unwrap().wake_worker = Some(sender.clone());
        let (fence_tx, fence_rx) = mpsc::channel();
        let (exit_tx, exit_rx) = mpsc::channel();
        let worker_shared = shared.clone();
        let worker = thread::spawn(move || {
            let mut backend = renderer_free_backend(worker_shared);
            serve_venus_worker(&mut backend, &receiver, &fence_tx, &|| {
                let _ = exit_tx.send(());
            });
        });
        // A renderer sync thread retires two fences of context 11.
        let cookie = Arc::as_ptr(&shared) as usize;
        thread::spawn(move || {
            for fence_id in [7, 8] {
                write_context_fence(cookie as *mut c_void, 11, 0, fence_id);
            }
        })
        .join()
        .unwrap();
        let forwarded: Vec<u64> = (0..2)
            .map(|_| {
                fence_rx
                    .recv_timeout(Duration::from_secs(2))
                    .expect("a retired fence never reached the vCPUs")
                    .fence_id
            })
            .collect();
        assert_eq!(forwarded, [7, 8]);
        exit_rx
            .recv_timeout(Duration::from_secs(2))
            .expect("forwarded fences asked for no vCPU exit");
        sender.send(VenusWorkerMessage::Shutdown).unwrap();
        worker.join().unwrap();
    }

    #[test]
    fn vcpu_fence_poll_does_not_wait_for_a_busy_renderer() {
        // The worker is inside a long renderer call: nothing serves its channel.
        let (sender, _busy_worker) = mpsc::channel();
        let (_fence_tx, fence_rx) = mpsc::channel();
        let mut backend = ThreadedVenusBackend {
            protocol: VirtioGpuRendererProtocol::Venus,
            sender,
            worker: None,
            fence_rx,
        };
        let (polled_tx, polled_rx) = mpsc::channel();
        thread::spawn(move || {
            backend.poll_fences();
            let _ = polled_tx.send(());
        });
        polled_rx
            .recv_timeout(Duration::from_secs(1))
            .expect("poll_fences waited for the renderer worker");
    }

    #[test]
    fn fenced_submit_does_not_wait_for_a_busy_renderer() {
        // The worker is inside a long renderer call: nothing serves its channel.
        let (sender, busy_worker) = mpsc::channel();
        let (_fence_tx, fence_rx) = mpsc::channel();
        let mut backend = ThreadedVenusBackend {
            protocol: VirtioGpuRendererProtocol::Venus,
            sender,
            worker: None,
            fence_rx,
        };
        let (done_tx, done_rx) = mpsc::channel();
        thread::spawn(move || {
            let submitted = backend.submit_3d(11, &[1, 2, 3, 4]).accepted;
            let fenced = backend.create_fence(11, 0, 7);
            let _ = done_tx.send((submitted, fenced));
        });
        let (submitted, fenced) = done_rx
            .recv_timeout(Duration::from_secs(1))
            .expect("SUBMIT_3D or its fence waited for the renderer worker");
        assert!(submitted && fenced);
        let posted = busy_worker
            .try_iter()
            .filter(|message| matches!(message, VenusWorkerMessage::Run(_)))
            .count();
        assert_eq!(posted, 2, "the submit and the fence are both queued");
    }

    #[test]
    fn a_fence_the_renderer_refuses_retires_at_once() {
        let shared = Arc::new(Mutex::new(VenusShared::default()));
        let (sender, receiver) = mpsc::channel();
        shared.lock().unwrap().wake_worker = Some(sender.clone());
        let (fence_tx, fence_rx) = mpsc::channel();
        let worker = thread::spawn(move || {
            let mut backend = renderer_free_backend(shared);
            serve_venus_worker(&mut backend, &receiver, &fence_tx, &|| {});
        });
        let mut backend = ThreadedVenusBackend {
            protocol: VirtioGpuRendererProtocol::Venus,
            sender,
            worker: Some(worker),
            fence_rx,
        };
        // Ring 5 has no renderer timeline on a Venus context.
        assert!(backend.create_fence(11, 5, 9));
        let retired = backend
            .fence_rx
            .recv_timeout(Duration::from_secs(2))
            .expect("a refused fence never retired, so its guest response stays parked");
        assert_eq!(
            retired,
            CompletedFence {
                ctx_id: 11,
                ring_idx: 5,
                fence_id: 9,
            }
        );
    }

    #[test]
    fn idle_worker_wakes_without_a_message() {
        let (_sender, receiver) = std::sync::mpsc::channel();
        assert!(matches!(
            wait_for_venus_worker(&receiver),
            VenusWorkerWake::Idle
        ));
    }

    #[test]
    fn queued_shutdown_wins_over_idle_polling() {
        let (sender, receiver) = std::sync::mpsc::channel();
        sender.send(VenusWorkerMessage::Shutdown).unwrap();
        assert!(matches!(
            wait_for_venus_worker(&receiver),
            VenusWorkerWake::Message(VenusWorkerMessage::Shutdown)
        ));
    }
}
pub(crate) type virgl_renderer_gl_context = *mut c_void;

#[repr(C)]
pub struct virgl_renderer_gl_ctx_param {
    pub version: c_int,
    pub shared: bool,
    pub major_ver: c_int,
    pub minor_ver: c_int,
    pub compat_ctx: c_int,
}

pub(crate) const VIRGL_RENDERER_CALLBACKS_VERSION: c_int = 4;

#[repr(C)]
pub struct virgl_renderer_callbacks {
    pub version: c_int,
    pub write_fence: Option<extern "C" fn(cookie: *mut c_void, fence: u32)>,
    pub create_gl_context: Option<
        extern "C" fn(
            cookie: *mut c_void,
            scanout_idx: c_int,
            param: *mut virgl_renderer_gl_ctx_param,
        ) -> virgl_renderer_gl_context,
    >,
    pub destroy_gl_context:
        Option<extern "C" fn(cookie: *mut c_void, ctx: virgl_renderer_gl_context)>,
    pub make_current: Option<
        extern "C" fn(
            cookie: *mut c_void,
            scanout_idx: c_int,
            ctx: virgl_renderer_gl_context,
        ) -> c_int,
    >,
    pub get_drm_fd: Option<extern "C" fn(cookie: *mut c_void) -> c_int>,
    pub write_context_fence:
        Option<extern "C" fn(cookie: *mut c_void, ctx_id: u32, ring_idx: u32, fence_id: u64)>,
    pub get_server_fd: Option<extern "C" fn(cookie: *mut c_void, version: u32) -> c_int>,
    pub get_egl_display: Option<extern "C" fn(cookie: *mut c_void) -> *mut c_void>,
}

pub(crate) const VIRGL_RENDERER_USE_EXTERNAL_BLOB: c_int = 1 << 5;
pub(crate) const VIRGL_RENDERER_THREAD_SYNC: c_int = 2;
pub(crate) const VIRGL_RENDERER_VENUS: c_int = 1 << 6;
pub(crate) const VIRGL_RENDERER_ASYNC_FENCE_CB: c_int = 1 << 8;
/// Only the init-flag test names it: BridgeVM keeps virgl on.
#[cfg(test)]
pub(crate) const VIRGL_RENDERER_NO_VIRGL: c_int = 1 << 7;
pub(crate) const VIRGL_RENDERER_RENDER_SERVER: c_int = 1 << 9;
pub(crate) const VIRGL_RENDERER_USE_GUEST_VRAM: c_int = 1 << 14;
pub(crate) const VIRGL_RENDERER_NEPTUNE: c_int = 1 << 15;
pub(crate) const VIRGL_RENDERER_CONTEXT_FLAG_CAPSET_ID_MASK: u32 = 0xff;
pub(crate) const VIRTIO_GPU_CAPSET_VIRGL: u32 = 1;
pub(crate) const VIRTIO_GPU_CAPSET_VIRGL2: u32 = 2;
pub(crate) const VIRTIO_GPU_CAPSET_VENUS: u32 = 4;
/// Neptune: Direct3D API forwarding for the viogpu3d Neptune UMD.
pub(crate) const VIRTIO_GPU_CAPSET_NEPTUNE: u32 = 7;
/// The renderer's Win32 event timelines on a Neptune context
/// (NPT_EVENT_RING_BASE..NPT_MAX_TIMELINES). Each retires after its paired
/// GPU work.
pub(crate) const NEPTUNE_EVENT_RINGS: std::ops::RangeInclusive<u8> = 32..=63;

/// The guest's capset table in GET_CAPSET_INFO index order: Venus first for
/// the Vulkan ICD, then both VirGL capsets for the Windows WDDM miniport's
/// `virgl-shadow-win32` present/copy context, then Neptune when the renderer
/// was initialized with it. `get_cap_set` returns the renderer's
/// (max_version, max_size); a size-0 capset is left out, so every index below
/// the count names a capset the renderer serves.
pub(crate) fn advertised_capsets(
    neptune: bool,
    mut get_cap_set: impl FnMut(u32) -> (u32, u32),
) -> Vec<CapsetInfo> {
    [
        VIRTIO_GPU_CAPSET_VENUS,
        VIRTIO_GPU_CAPSET_VIRGL,
        VIRTIO_GPU_CAPSET_VIRGL2,
        VIRTIO_GPU_CAPSET_NEPTUNE,
    ]
    .into_iter()
    .filter(|&capset_id| capset_id != VIRTIO_GPU_CAPSET_NEPTUNE || neptune)
    .filter_map(|capset_id| {
        let (max_version, max_size) = get_cap_set(capset_id);
        (max_size != 0).then_some(CapsetInfo {
            capset_id,
            max_version,
            max_size,
        })
    })
    .collect()
}

/// The Windows runner supplies DXMT's library path (vm_process_surfaces.rs).
/// NPT_BACKEND alone is not a request: set_env_defaults sets it even for plain Venus.
/// Neptune reports a fixed capset size even before a worker loads DXMT.
pub(super) fn windows_renderer_status(
    linux: bool,
    dxmt_requested: bool,
    capsets: &[CapsetInfo],
) -> Result<Option<&'static str>, String> {
    if linux || !dxmt_requested {
        return Ok(None);
    }
    let has = |id| capsets.iter().any(|info| info.capset_id == id);
    if has(VIRTIO_GPU_CAPSET_NEPTUNE) {
        Ok(Some("virtio-gpu: D3D11 forwarding advertised"))
    } else if has(VIRTIO_GPU_CAPSET_VENUS) {
        Ok(Some(
            "virtio-gpu: D3D11 forwarding not advertised; Vulkan only",
        ))
    } else {
        Err("the renderer offers neither Direct3D 11 nor Vulkan".into())
    }
}

pub(crate) fn linux_venus() -> bool {
    env::var("BRIDGEVM_LINUX_VENUS").as_deref() == Ok("1")
}

/// Fedora's Mesa Venus binds its first GPU queue to ring 1. Ring 0 retires
/// immediately and is not a substitute for waiting on that queue.
pub(crate) fn fence_ring_allowed(ring_idx: u8, capset: u32) -> bool {
    ring_idx == 0
        || (capset == VIRTIO_GPU_CAPSET_NEPTUNE && NEPTUNE_EVENT_RINGS.contains(&ring_idx))
        || (capset == VIRTIO_GPU_CAPSET_VENUS && ring_idx == 1)
}

/// Contexts that vrend draws in its own host GL contexts, on the renderer
/// thread. Venus and Neptune run in the render server.
pub(crate) fn is_virgl_capset(capset: u32) -> bool {
    matches!(capset, VIRTIO_GPU_CAPSET_VIRGL | VIRTIO_GPU_CAPSET_VIRGL2)
}

#[repr(C)]
pub struct virgl_renderer_resource_create_blob_args {
    pub res_handle: u32,
    pub ctx_id: u32,
    pub blob_mem: u32,
    pub blob_flags: u32,
    pub blob_id: u64,
    pub size: u64,
    pub iovecs: *const iovec,
    pub num_iovs: u32,
}

#[repr(C)]
pub struct virgl_renderer_resource_create_args {
    pub handle: u32,
    pub target: u32,
    pub format: u32,
    pub bind: u32,
    pub width: u32,
    pub height: u32,
    pub depth: u32,
    pub array_size: u32,
    pub last_level: u32,
    pub nr_samples: u32,
    pub flags: u32,
}

#[repr(C)]
pub struct virgl_box {
    pub x: u32,
    pub y: u32,
    pub z: u32,
    pub width: u32,
    pub height: u32,
    pub depth: u32,
}

#[repr(C)]
pub struct iovec {
    pub iov_base: *mut c_void,
    pub iov_len: usize,
}

unsafe impl Send for iovec {}

unsafe extern "C" {
    pub(super) fn virgl_renderer_init(
        cookie: *mut c_void,
        flags: c_int,
        cb: *mut virgl_renderer_callbacks,
    ) -> c_int;
    pub(super) fn virgl_renderer_get_cap_set(set: u32, max_ver: *mut u32, max_size: *mut u32);
    pub(super) fn virgl_renderer_fill_caps(set: u32, version: u32, caps: *mut c_void);
    pub(super) fn virgl_renderer_context_create_with_flags(
        ctx_id: u32,
        ctx_flags: u32,
        nlen: u32,
        name: *const c_char,
    ) -> c_int;
    pub(super) fn virgl_renderer_context_destroy(handle: u32);
    pub(super) fn virgl_renderer_force_ctx_0();
    pub(super) fn virgl_renderer_ctx_attach_resource(ctx_id: c_int, res_handle: c_int);
    pub(super) fn virgl_renderer_ctx_detach_resource(ctx_id: c_int, res_handle: c_int);
    pub(super) fn virgl_renderer_submit_cmd(
        buffer: *mut c_void,
        ctx_id: c_int,
        ndw: c_int,
    ) -> c_int;
    pub(super) fn virgl_renderer_resource_create(
        args: *mut virgl_renderer_resource_create_args,
        iov: *mut iovec,
        num_iovs: u32,
    ) -> c_int;
    pub(super) fn virgl_renderer_resource_attach_iov(
        res_handle: c_int,
        iov: *mut iovec,
        num_iovs: c_int,
    ) -> c_int;
    pub(super) fn virgl_renderer_resource_detach_iov(
        res_handle: c_int,
        iov: *mut *mut iovec,
        num_iovs: *mut c_int,
    );
    pub(super) fn virgl_renderer_transfer_write_iov(
        handle: u32,
        ctx_id: u32,
        level: c_int,
        stride: u32,
        layer_stride: u32,
        transfer_box: *mut virgl_box,
        offset: u64,
        iov: *mut iovec,
        iovec_cnt: c_uint,
    ) -> c_int;
    pub(super) fn virgl_renderer_transfer_read_iov(
        handle: u32,
        ctx_id: u32,
        level: u32,
        stride: u32,
        layer_stride: u32,
        transfer_box: *mut virgl_box,
        offset: u64,
        iov: *mut iovec,
        iovec_cnt: c_int,
    ) -> c_int;
    pub(super) fn virgl_renderer_context_create_fence(
        ctx_id: u32,
        flags: u32,
        ring_idx: u32,
        fence_id: u64,
    ) -> c_int;
    pub(super) fn virgl_renderer_poll();
    pub(super) fn virgl_renderer_resource_create_blob(
        args: *const virgl_renderer_resource_create_blob_args,
    ) -> c_int;
    pub(super) fn virgl_renderer_resource_map(
        res_handle: c_uint,
        map: *mut *mut c_void,
        out_size: *mut u64,
    ) -> c_int;
    pub(super) fn virgl_renderer_resource_unmap(res_handle: c_uint) -> c_int;
    pub(super) fn virgl_renderer_resource_get_map_info(
        res_handle: c_uint,
        map_info: *mut u32,
    ) -> c_int;
    pub(super) fn virgl_renderer_resource_unref(res_handle: c_uint);
}

#[derive(Default)]
pub(crate) struct VenusShared {
    pub(crate) completed: Vec<CompletedFence>,
    /// The threaded worker's channel, which `write_context_fence` wakes when
    /// `completed` stops being empty. `None` in direct-renderer mode, where
    /// vCPU exits drain `completed` themselves.
    pub(crate) wake_worker: Option<Sender<VenusWorkerMessage>>,
}

/// Whether Neptune came up with the renderer.
pub(crate) static INIT: OnceLock<Result<bool, String>> = OnceLock::new();
pub(crate) static SHARED: OnceLock<Arc<Mutex<VenusShared>>> = OnceLock::new();

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum VirtioGpuRendererProtocol {
    Venus,
}

impl VirtioGpuRendererProtocol {
    pub fn from_env() -> Result<Self, String> {
        let value =
            env::var("BRIDGEVM_VIRTIO_GPU_3D_PROTOCOL").unwrap_or_else(|_| "venus".to_string());
        Self::parse(&value)
            .ok_or_else(|| format!("BRIDGEVM_VIRTIO_GPU_3D_PROTOCOL must be 'venus', got: {value}"))
    }

    pub fn parse(value: &str) -> Option<Self> {
        match value.trim().to_ascii_lowercase().as_str() {
            "" | "venus" => Some(Self::Venus),
            _ => None,
        }
    }

    pub fn label(self) -> &'static str {
        "venus"
    }

    /// Init flags for a renderer that reports `neptune_capset_size` for
    /// capset 7. Neptune runs in the Venus render server; a renderer without
    /// Neptune reports size 0 and gets the plain Venus flags.
    pub(crate) fn init_flags_for(self, neptune_capset_size: u32) -> c_int {
        if neptune_capset_size == 0 {
            self.init_flags()
        } else {
            self.init_flags() | VIRGL_RENDERER_NEPTUNE
        }
    }

    pub(crate) fn init_flags(self) -> c_int {
        // THREAD_SYNC | ASYNC_FENCE_CB: every render-server context gets a
        // sync thread that waits on its fence channel (a nonblocking pipe on
        // macOS, which has no eventfd) and calls write_context_fence as soon
        // as a fence retires, as QEMU does. virgl_renderer_poll() then skips
        // those contexts and retires only VirGL (vrend) fences.
        VIRGL_RENDERER_USE_EXTERNAL_BLOB
            | VIRGL_RENDERER_VENUS
            | VIRGL_RENDERER_RENDER_SERVER
            | VIRGL_RENDERER_USE_GUEST_VRAM
            | VIRGL_RENDERER_THREAD_SYNC
            | VIRGL_RENDERER_ASYNC_FENCE_CB
    }
}

pub struct VenusBackend {
    pub(crate) protocol: VirtioGpuRendererProtocol,
    pub(crate) shared: Arc<Mutex<VenusShared>>,
    /// Fixed after renderer init; both capset_count and capset_info read it.
    pub(crate) capsets: Vec<CapsetInfo>,
    pub(crate) contexts: Vec<u32>,
    /// Capsets of the contexts whose fences need more than ring 0's default:
    /// VirGL, Neptune and Linux Venus. A context missing here gets no special
    /// treatment.
    pub(crate) fence_capsets: BTreeMap<u32, u32>,
    pub(crate) outstanding_fences: BTreeMap<u32, usize>,
    pub(crate) mapped_resources: BTreeMap<u32, VenusMappedResource>,
    pub(crate) resources: BTreeSet<u32>,
    // virglrenderer retains the iovec-array pointer for the resource lifetime.
    // Each array therefore needs stable, per-resource storage rather than a
    // reusable scratch vector.
    pub(crate) resource_iovecs: BTreeMap<u32, Vec<iovec>>,
    pub(crate) resource_ids_scratch: Vec<u32>,
    pub(crate) poll_stall: PollStallDetector,
    pub(crate) last_poll_at: Option<std::time::Instant>,
    /// Timer-sampled companion to `poll_stall`, which can only judge a gap
    /// when the *next* poll arrives and so cannot see polling stopping.
    pub(crate) poll_watchdog: Arc<PollWatchdog>,
}

impl Clone for VenusBackend {
    fn clone(&self) -> Self {
        Self {
            protocol: self.protocol,
            shared: self.shared.clone(),
            capsets: self.capsets.clone(),
            contexts: self.contexts.clone(),
            fence_capsets: self.fence_capsets.clone(),
            outstanding_fences: self.outstanding_fences.clone(),
            mapped_resources: self.mapped_resources.clone(),
            resources: BTreeSet::new(),
            resource_iovecs: BTreeMap::new(),
            resource_ids_scratch: Vec::new(),
            poll_stall: PollStallDetector::new(),
            last_poll_at: None,
            poll_watchdog: Arc::new(PollWatchdog::new()),
        }
    }
}

impl VenusBackend {
    pub fn new() -> Result<Self, String> {
        Self::new_for_protocol(VirtioGpuRendererProtocol::from_env()?)
    }

    pub fn new_for_protocol(protocol: VirtioGpuRendererProtocol) -> Result<Self, String> {
        set_env_defaults();
        let shared = SHARED
            .get_or_init(|| Arc::new(Mutex::new(VenusShared::default())))
            .clone();
        let neptune = INIT
            .get_or_init(|| init_renderer(shared.clone(), protocol))
            .clone()?;
        let capsets = advertised_capsets(neptune, renderer_cap_set);
        let dxmt_requested = env::var_os("NPT_D3D11_LIBRARY_PATH").is_some_and(|p| !p.is_empty());
        if let Some(status) = windows_renderer_status(linux_venus(), dxmt_requested, &capsets)? {
            eprintln!("{status}");
        }
        if crate::virtio_gpu_trace::venus_start_trace_enabled() {
            println!("venus-start: advertised capsets {capsets:?}");
        }
        Ok(Self {
            protocol,
            shared,
            capsets,
            contexts: Vec::new(),
            fence_capsets: BTreeMap::new(),
            outstanding_fences: BTreeMap::new(),
            mapped_resources: BTreeMap::new(),
            resources: BTreeSet::new(),
            resource_iovecs: BTreeMap::new(),
            resource_ids_scratch: Vec::new(),
            poll_stall: PollStallDetector::new(),
            last_poll_at: None,
            poll_watchdog: armed_poll_watchdog(protocol.label()),
        })
    }

    pub fn protocol(&self) -> VirtioGpuRendererProtocol {
        self.protocol
    }

    pub(crate) fn advertised_capset(&self, capset_id: u32) -> Option<CapsetInfo> {
        self.capsets
            .iter()
            .copied()
            .find(|info| info.capset_id == capset_id)
    }
}

/// (max_version, max_size) the linked renderer reports for `capset_id`.
/// virglrenderer allows this before virgl_renderer_init.
pub(crate) fn renderer_cap_set(capset_id: u32) -> (u32, u32) {
    let mut max_version = 0u32;
    let mut max_size = 0u32;
    // SAFETY: both out pointers are live locals.
    unsafe { virgl_renderer_get_cap_set(capset_id, &mut max_version, &mut max_size) };
    (max_version, max_size)
}

pub(crate) type VenusWorkerJob = Box<dyn FnOnce(&mut VenusBackend) + Send + 'static>;

pub(crate) enum VenusWorkerMessage {
    Run(VenusWorkerJob),
    /// The renderer retired fences into `VenusShared::completed`.
    FencesRetired,
    Shutdown,
}

/// Owns virglrenderer on one host thread.
///
/// CGL's current context is thread-local, while virtio-gpu MMIO exits may be
/// serviced by any vCPU thread. A mutex serializes those exits but does not
/// preserve their host thread identity. Keep renderer initialization and every
/// subsequent FFI call on this worker so multi-vCPU guests cannot migrate a
/// Venus context between host threads.
pub struct ThreadedVenusBackend {
    pub(crate) protocol: VirtioGpuRendererProtocol,
    pub(crate) sender: Sender<VenusWorkerMessage>,
    pub(crate) worker: Option<JoinHandle<()>>,
    /// Completed fences streamed back from the worker. The vCPU exit path
    /// consumes this with try_recv only -- it must never block on the
    /// renderer thread (a wedged renderer parked the whole exit loop:
    /// park-sample-boot1, p1gate boot-4/7 kick storms).
    pub(crate) fence_rx: Receiver<CompletedFence>,
}

impl ThreadedVenusBackend {
    pub fn new() -> Result<Self, String> {
        Self::new_for_protocol(VirtioGpuRendererProtocol::from_env()?)
    }

    pub fn new_for_protocol(protocol: VirtioGpuRendererProtocol) -> Result<Self, String> {
        let (sender, receiver) = mpsc::channel::<VenusWorkerMessage>();
        let (init_sender, init_receiver) = mpsc::sync_channel(1);
        let (fence_tx, fence_rx) = mpsc::channel();
        let wake = sender.clone();
        let worker = thread::Builder::new()
            .name("bridgevm-venus-renderer".to_string())
            .spawn(move || run_venus_worker(protocol, receiver, wake, init_sender, fence_tx))
            .map_err(|error| format!("failed to spawn Venus renderer thread: {error}"))?;

        match init_receiver.recv() {
            Ok(Ok(())) => Ok(Self {
                protocol,
                sender,
                worker: Some(worker),
                fence_rx,
            }),
            Ok(Err(error)) => {
                let _ = worker.join();
                Err(error)
            }
            Err(error) => {
                let _ = worker.join();
                Err(format!(
                    "Venus renderer thread exited during initialization: {error}"
                ))
            }
        }
    }

    pub fn protocol(&self) -> VirtioGpuRendererProtocol {
        self.protocol
    }

    pub(crate) fn call<R, F>(&self, operation: F) -> R
    where
        R: Send + 'static,
        F: FnOnce(&mut VenusBackend) -> R + Send + 'static,
    {
        let (result_sender, result_receiver) = mpsc::sync_channel(1);
        self.sender
            .send(VenusWorkerMessage::Run(Box::new(move |backend| {
                let _ = result_sender.send(operation(backend));
            })))
            .expect("Venus renderer thread stopped before request dispatch");
        result_receiver
            .recv()
            .expect("Venus renderer thread stopped before request completion")
    }

    /// Dispatch without waiting, returning a receiver to poll for completion.
    ///
    /// Unlike `call`, this does not block, so the operation must not borrow
    /// caller memory: `call` relies on blocking to keep a borrowed buffer
    /// alive, and that guarantee is exactly what is given up here. Callers
    /// pass owned buffers and get them back through the result.
    pub(crate) fn dispatch<R, F>(&self, operation: F) -> mpsc::Receiver<R>
    where
        R: Send + 'static,
        F: FnOnce(&mut VenusBackend) -> R + Send + 'static,
    {
        let (result_sender, result_receiver) = mpsc::sync_channel(1);
        self.sender
            .send(VenusWorkerMessage::Run(Box::new(move |backend| {
                let _ = result_sender.send(operation(backend));
            })))
            .expect("Venus renderer thread stopped before request dispatch");
        result_receiver
    }
}

impl Drop for ThreadedVenusBackend {
    fn drop(&mut self) {
        let _ = self.sender.send(VenusWorkerMessage::Shutdown);
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
    }
}

impl VirtioGpu3dBackend for ThreadedVenusBackend {
    fn capset_count(&self) -> u32 {
        self.call(|backend| backend.capset_count())
    }

    fn capset_info(&mut self, capset_index: u32) -> Option<CapsetInfo> {
        self.call(move |backend| backend.capset_info(capset_index))
    }

    fn capset(&mut self, capset_id: u32, version: u32) -> Option<Vec<u8>> {
        self.call(move |backend| backend.capset(capset_id, version))
    }

    fn capset_into(&mut self, capset_id: u32, version: u32, out: &mut Vec<u8>) -> bool {
        let Some(capset) = self.call(move |backend| backend.capset(capset_id, version)) else {
            return false;
        };
        out.extend_from_slice(&capset);
        true
    }

    fn ctx_create(&mut self, ctx_id: u32, context_init: u32, name: &[u8]) -> bool {
        let name = name.to_vec();
        self.call(move |backend| backend.ctx_create(ctx_id, context_init, &name))
    }

    fn ctx_destroy(&mut self, ctx_id: u32) {
        self.call(move |backend| backend.ctx_destroy(ctx_id));
    }

    fn ctx_attach_resource(&mut self, ctx_id: u32, resource_id: u32) {
        self.call(move |backend| backend.ctx_attach_resource(ctx_id, resource_id));
    }

    fn ctx_detach_resource(&mut self, ctx_id: u32, resource_id: u32) {
        self.call(move |backend| backend.ctx_detach_resource(ctx_id, resource_id));
    }

    fn supports_legacy_3d_resources(&self) -> bool {
        self.call(|backend| backend.supports_legacy_3d_resources())
    }

    fn create_3d(&mut self, args: Create3dArgs) -> bool {
        self.call(move |backend| backend.create_3d(args))
    }

    fn attach_backing(
        &mut self,
        resource_id: u32,
        host_iovecs: &[crate::virtio_gpu_3d::BlobHostIovec],
    ) -> bool {
        let host_iovecs = host_iovecs.to_vec();
        self.call(move |backend| backend.attach_backing(resource_id, &host_iovecs))
    }

    fn detach_backing(&mut self, resource_id: u32) -> bool {
        self.call(move |backend| backend.detach_backing(resource_id))
    }

    fn transfer_3d(&mut self, args: Transfer3dArgs, to_host: bool) -> bool {
        self.call(move |backend| backend.transfer_3d(args, to_host))
    }

    fn submit_3d(&mut self, ctx_id: u32, cmdbuf: &[u8]) -> Submit3dResult {
        self.submit_renderer_command(ctx_id, cmdbuf)
    }

    fn create_blob(&mut self, args: CreateBlobArgs<'_>) -> bool {
        let ctx_id = args.ctx_id;
        let resource_id = args.resource_id;
        let blob_mem = args.blob_mem;
        let blob_flags = args.blob_flags;
        let blob_id = args.blob_id;
        let size = args.size;
        let iovecs = args.iovecs.to_vec();
        self.call(move |backend| {
            backend.create_blob(CreateBlobArgs {
                ctx_id,
                resource_id,
                blob_mem,
                blob_flags,
                blob_id,
                size,
                iovecs: &iovecs,
            })
        })
    }

    fn map_blob(&mut self, resource_id: u32) -> Option<MappedBlob> {
        self.call(move |backend| backend.map_blob(resource_id))
    }

    fn unmap_blob(&mut self, resource_id: u32) {
        self.call(move |backend| backend.unmap_blob(resource_id));
    }

    fn scanout_map(&mut self, resource_id: u32) -> Option<ScanoutMappedBlob> {
        self.call(move |backend| backend.scanout_map(resource_id))
    }

    fn scanout_unmap(&mut self, resource_id: u32) {
        self.call(move |backend| backend.scanout_unmap(resource_id));
    }

    fn scanout_read_box(
        &mut self,
        resource_id: u32,
        source: ScanoutSource,
        out: &mut [u8],
    ) -> bool {
        self.read_scanout_on_worker(resource_id, source, out)
    }

    fn scanout_blit_iosurface(&mut self, resource_id: u32, width: u32, height: u32) -> Option<u32> {
        self.call(move |backend| backend.scanout_blit_iosurface(resource_id, width, height))
    }

    fn scanout_present(
        &mut self,
        resource_id: u32,
        source: ScanoutSource,
        blit_iosurface: bool,
        readback: Option<&mut [u8]>,
    ) -> ScanoutPresentResult {
        self.present_scanout_on_worker(resource_id, source, blit_iosurface, readback)
    }

    fn scanout_present_start(
        &mut self,
        resource_id: u32,
        source: ScanoutSource,
        blit_iosurface: bool,
        readback: Option<Vec<u8>>,
    ) -> Option<ScanoutPresentPending> {
        Some(ScanoutPresentPending::new(self.start_present_on_worker(
            resource_id,
            source,
            blit_iosurface,
            readback,
        )))
    }

    fn scanout_present_poll(
        &mut self,
        pending: &mut ScanoutPresentPending,
        block: bool,
    ) -> Option<(ScanoutPresentResult, Option<Vec<u8>>)> {
        pending.collect(block)
    }

    fn scanout_iosurface_checksum(&mut self) -> Option<u64> {
        self.call(|backend| backend.scanout_iosurface_checksum())
    }

    fn scanout_iosurface_dump(&mut self, path: &std::path::Path) -> bool {
        let path = path.to_path_buf();
        self.call(move |backend| backend.scanout_iosurface_dump(&path))
    }

    fn destroy_resource(&mut self, resource_id: u32) {
        self.call(move |backend| backend.destroy_resource(resource_id));
    }

    fn create_fence(&mut self, ctx_id: u32, ring_idx: u8, fence_id: u64) -> bool {
        // Posted like SUBMIT_3D. A fence the renderer refuses retires at once
        // instead, so the response parked on it still reaches the guest.
        self.dispatch(move |backend| {
            if !backend.create_fence(ctx_id, ring_idx, fence_id) {
                // The drain counts it off like a renderer-retired fence.
                *backend.outstanding_fences.entry(ctx_id).or_default() += 1;
                let cookie = Arc::as_ptr(&backend.shared) as *mut c_void;
                write_context_fence(cookie, ctx_id, ring_idx.into(), fence_id);
            }
        });
        true
    }

    fn poll_fences(&mut self) {
        // Nothing to do on the vCPU, and it must not wait for the renderer
        // here. The renderer's sync threads retire Venus and Neptune fences
        // (VIRGL_RENDERER_ASYNC_FENCE_CB) and wake the worker, whose 1 ms
        // poll retires VirGL ones. The worker sends them to `fence_rx` and
        // then calls FENCE_DONE_HOOK, so a queue-thread pass or a vCPU exit
        // always follows a forwarded fence and delivers the parked response.
        //
        // This used to be a blocking call because a fence completing after
        // the exit that polled for it was never consumed while the guest
        // KMD sat in WFI: firstboot stage1 wedged at create3d/flush=0
        // (p1gate-20260809-213953 and -230715). The hook closes that
        // window.
    }

    fn drain_completed_fences_into(&mut self, out: &mut Vec<CompletedFence>) {
        while let Ok(fence) = self.fence_rx.try_recv() {
            out.push(fence);
        }
    }

    fn reset(&mut self) {
        self.call(|backend| backend.reset());
        // The owner cleared renderer state, but completions it already sent
        // are still in this channel and may match reused fence IDs.
        while self.fence_rx.try_recv().is_ok() {}
    }
}
