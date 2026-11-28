#![allow(non_camel_case_types)]
use super::*;

use std::{
    collections::{BTreeMap, BTreeSet},
    env,
    os::raw::{c_char, c_int, c_uint, c_void},
    sync::{
        mpsc::{self, Sender},
        Arc, Mutex, OnceLock,
    },
    thread::{self, JoinHandle},
};

use crate::virtio_gpu_3d::Submit3dDiagnostic;
use crate::virtio_gpu_3d::{
    CapsetInfo, CompletedFence, Create3dArgs, CreateBlobArgs, MappedBlob, ScanoutMappedBlob,
    ScanoutPresentPending, ScanoutPresentResult, Submit3dResult, Transfer3dArgs,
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

        let diagnostic = Some(take_submit_diagnostic(ret));
        eprintln!(
            "{}: submit_cmd ctx={ctx_id} bytes={} ret={ret}",
            self.protocol.label(),
            cmdbuf.len()
        );
        // The legacy VirGL path records renderer diagnostics without turning
        // a vrend context error into a virtio command error.
        Submit3dResult {
            accepted: self.protocol == VirtioGpuRendererProtocol::Virgl,
            diagnostic,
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

impl ThreadedVenusBackend {
    pub(crate) fn submit_renderer_command(&self, ctx_id: u32, cmdbuf: &[u8]) -> Submit3dResult {
        let cmdbuf_address = cmdbuf.as_ptr() as usize;
        let cmdbuf_len = cmdbuf.len();
        self.call(move |backend| {
            // call() blocks, so the immutable command buffer stays alive.
            let cmdbuf =
                unsafe { std::slice::from_raw_parts(cmdbuf_address as *const u8, cmdbuf_len) };
            backend.submit_3d(ctx_id, cmdbuf)
        })
    }
}
// Renderer-worker receive loop and idle Venus feedback polling.

const VENUS_IDLE_POLL_INTERVAL: std::time::Duration = std::time::Duration::from_millis(1);

enum VenusWorkerWake {
    Message(VenusWorkerMessage),
    Idle,
    Disconnected,
}

fn wait_for_venus_worker(
    receiver: &std::sync::mpsc::Receiver<VenusWorkerMessage>,
) -> VenusWorkerWake {
    match receiver.recv_timeout(VENUS_IDLE_POLL_INTERVAL) {
        Ok(message) => VenusWorkerWake::Message(message),
        Err(std::sync::mpsc::RecvTimeoutError::Timeout) => VenusWorkerWake::Idle,
        Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => VenusWorkerWake::Disconnected,
    }
}

fn run_venus_worker(
    protocol: VirtioGpuRendererProtocol,
    receiver: std::sync::mpsc::Receiver<VenusWorkerMessage>,
    init_sender: std::sync::mpsc::SyncSender<Result<(), String>>,
    fence_tx: std::sync::mpsc::Sender<CompletedFence>,
) {
    let mut backend = match VenusBackend::new_for_protocol(protocol) {
        Ok(backend) => {
            let _ = init_sender.send(Ok(()));
            backend
        }
        Err(error) => {
            let _ = init_sender.send(Err(error));
            return;
        }
    };
    loop {
        match wait_for_venus_worker(&receiver) {
            VenusWorkerWake::Message(VenusWorkerMessage::Run(job)) => job(&mut backend),
            VenusWorkerWake::Message(VenusWorkerMessage::Shutdown) => {
                // Shutdown quiet is not a stall.
                backend.poll_watchdog.disarm();
                backend.reset();
                break;
            }
            VenusWorkerWake::Idle if !backend.contexts.is_empty() => {
                // Venus feedback slots live in guest-visible shared memory and
                // do not have a virtqueue fence to trigger another VM exit.
                // Poll on the renderer-owning thread so those waits progress.
                backend.poll_fences();
                let fences = backend.drain_completed_fences();
                if forward_idle_fences(fences, &backend.wake_contexts, &fence_tx) {
                    if let Some(hook) = crate::virtio_gpu_3d::FENCE_DONE_HOOK.get() {
                        hook();
                    }
                }
            }
            VenusWorkerWake::Idle => {}
            VenusWorkerWake::Disconnected => break,
        }
    }
}

/// Send fences the idle worker retired to the vCPUs' channel, in order.
/// `true`: one belongs to `wake_contexts`, whose parked response should reach
/// the guest now rather than at the next vCPU exit (`FENCE_DONE_HOOK`).
fn forward_idle_fences(
    fences: Vec<CompletedFence>,
    wake_contexts: &BTreeSet<u32>,
    fence_tx: &Sender<CompletedFence>,
) -> bool {
    let mut wake = false;
    for fence in fences {
        wake |= wake_contexts.contains(&fence.ctx_id);
        let _ = fence_tx.send(fence);
    }
    wake
}

#[cfg(test)]
mod threaded_worker_tests {
    use super::*;

    fn fence(ctx_id: u32, fence_id: u64) -> CompletedFence {
        CompletedFence {
            ctx_id,
            ring_idx: 0,
            fence_id,
        }
    }

    #[test]
    fn idle_fences_wake_the_guest_only_for_waiting_contexts() {
        // Context 11 is a Neptune or Venus context, context 12 a VirGL one.
        let wake_contexts = BTreeSet::from([11]);
        let (tx, rx) = std::sync::mpsc::channel();
        assert!(!forward_idle_fences(Vec::new(), &wake_contexts, &tx));
        assert!(!forward_idle_fences(
            vec![fence(12, 1)],
            &wake_contexts,
            &tx
        ));
        assert!(forward_idle_fences(
            vec![fence(12, 2), fence(11, 1), fence(12, 3)],
            &wake_contexts,
            &tx
        ));
        let sent: Vec<_> = rx.try_iter().map(|f| (f.ctx_id, f.fence_id)).collect();
        assert_eq!(
            sent,
            [(12, 1), (12, 2), (11, 1), (12, 3)],
            "all sent, in order"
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
/// Only the init-flag test names it: BridgeVM keeps virgl on.
#[cfg(test)]
pub(crate) const VIRGL_RENDERER_NO_VIRGL: c_int = 1 << 7;
pub(crate) const VIRGL_RENDERER_ASYNC_FENCE_CB: c_int = 1 << 8;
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
    protocol: VirtioGpuRendererProtocol,
    neptune: bool,
    mut get_cap_set: impl FnMut(u32) -> (u32, u32),
) -> Vec<CapsetInfo> {
    let candidates: &[u32] = match protocol {
        VirtioGpuRendererProtocol::Venus => &[
            VIRTIO_GPU_CAPSET_VENUS,
            VIRTIO_GPU_CAPSET_VIRGL,
            VIRTIO_GPU_CAPSET_VIRGL2,
            VIRTIO_GPU_CAPSET_NEPTUNE,
        ],
        VirtioGpuRendererProtocol::Virgl => &[VIRTIO_GPU_CAPSET_VIRGL, VIRTIO_GPU_CAPSET_VIRGL2],
    };
    candidates
        .iter()
        .copied()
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

/// Ring 0 is every context's GPU timeline; Neptune contexts also own the
/// renderer's event timelines. Other rings have no renderer timeline here.
pub(crate) fn fence_ring_allowed(ring_idx: u8, neptune_context: bool) -> bool {
    ring_idx == 0 || (neptune_context && NEPTUNE_EVENT_RINGS.contains(&ring_idx))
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
}

/// The initialized protocol and whether Neptune came up with it.
pub(crate) static INIT: OnceLock<Result<(VirtioGpuRendererProtocol, bool), String>> =
    OnceLock::new();
pub(crate) static SHARED: OnceLock<Arc<Mutex<VenusShared>>> = OnceLock::new();

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum VirtioGpuRendererProtocol {
    Venus,
    Virgl,
}

impl VirtioGpuRendererProtocol {
    pub fn from_env() -> Result<Self, String> {
        let value =
            env::var("BRIDGEVM_VIRTIO_GPU_3D_PROTOCOL").unwrap_or_else(|_| "venus".to_string());
        Self::parse(&value).ok_or_else(|| {
            format!("BRIDGEVM_VIRTIO_GPU_3D_PROTOCOL must be 'venus' or 'virgl', got: {value}")
        })
    }

    pub fn parse(value: &str) -> Option<Self> {
        match value.trim().to_ascii_lowercase().as_str() {
            "" | "venus" => Some(Self::Venus),
            "virgl" => Some(Self::Virgl),
            _ => None,
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            Self::Venus => "venus",
            Self::Virgl => "virgl",
        }
    }

    /// Init flags for a renderer that reports `neptune_capset_size` for
    /// capset 7. Neptune runs in the Venus render server, so only the Venus
    /// protocol asks for it; a renderer without Neptune reports size 0 and
    /// gets the plain protocol flags.
    pub(crate) fn init_flags_for(self, neptune_capset_size: u32) -> c_int {
        match self {
            Self::Venus if neptune_capset_size != 0 => self.init_flags() | VIRGL_RENDERER_NEPTUNE,
            _ => self.init_flags(),
        }
    }

    pub(crate) fn init_flags(self) -> c_int {
        match self {
            Self::Venus => {
                // The macOS proxy has no eventfd worker. Its completed fences
                // reach the guest through virgl_renderer_poll().
                VIRGL_RENDERER_USE_EXTERNAL_BLOB
                    | VIRGL_RENDERER_VENUS
                    | VIRGL_RENDERER_RENDER_SERVER
                    | VIRGL_RENDERER_USE_GUEST_VRAM
                    | VIRGL_RENDERER_THREAD_SYNC
            }
            Self::Virgl => {
                VIRGL_RENDERER_USE_EXTERNAL_BLOB
                    | VIRGL_RENDERER_USE_GUEST_VRAM
                    | VIRGL_RENDERER_THREAD_SYNC
                    | VIRGL_RENDERER_ASYNC_FENCE_CB
            }
        }
    }
}

pub struct VenusBackend {
    pub(crate) protocol: VirtioGpuRendererProtocol,
    pub(crate) shared: Arc<Mutex<VenusShared>>,
    /// Fixed after renderer init; both capset_count and capset_info read it.
    pub(crate) capsets: Vec<CapsetInfo>,
    pub(crate) contexts: Vec<u32>,
    /// Contexts created with the Neptune capset, which may fence on
    /// `NEPTUNE_EVENT_RINGS`.
    pub(crate) neptune_contexts: BTreeSet<u32>,
    /// Venus and Neptune contexts (`capset_wakes_vcpu`): the threaded worker
    /// asks for a vCPU exit when its own poll retires one of their fences.
    pub(crate) wake_contexts: BTreeSet<u32>,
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
            neptune_contexts: self.neptune_contexts.clone(),
            wake_contexts: self.wake_contexts.clone(),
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
        let init = INIT.get_or_init(|| init_renderer(shared.clone(), protocol));
        let neptune = match init {
            Ok((active, neptune)) if *active == protocol => *neptune,
            Ok((active, _)) => {
                return Err(format!(
                    "virglrenderer already initialized for protocol={}, cannot switch to protocol={}",
                    active.label(),
                    protocol.label()
                ));
            }
            Err(error) => return Err(error.clone()),
        };
        let capsets = advertised_capsets(protocol, neptune, renderer_cap_set);
        if crate::virtio_gpu_trace::venus_start_trace_enabled() {
            println!("venus-start: advertised capsets {capsets:?}");
        }
        Ok(Self {
            protocol,
            shared,
            capsets,
            contexts: Vec::new(),
            neptune_contexts: BTreeSet::new(),
            wake_contexts: BTreeSet::new(),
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
    pub(crate) fence_rx: std::sync::mpsc::Receiver<CompletedFence>,
    pub(crate) fence_tx: std::sync::mpsc::Sender<CompletedFence>,
}

impl ThreadedVenusBackend {
    pub fn new() -> Result<Self, String> {
        Self::new_for_protocol(VirtioGpuRendererProtocol::from_env()?)
    }

    pub fn new_for_protocol(protocol: VirtioGpuRendererProtocol) -> Result<Self, String> {
        let (sender, receiver) = mpsc::channel::<VenusWorkerMessage>();
        let (init_sender, init_receiver) = mpsc::sync_channel(1);
        let (fence_tx, fence_rx) = mpsc::channel();
        let worker_fence_tx = fence_tx.clone();
        let worker = thread::Builder::new()
            .name("bridgevm-venus-renderer".to_string())
            .spawn(move || run_venus_worker(protocol, receiver, init_sender, worker_fence_tx))
            .map_err(|error| format!("failed to spawn Venus renderer thread: {error}"))?;

        match init_receiver.recv() {
            Ok(Ok(())) => Ok(Self {
                protocol,
                sender,
                worker: Some(worker),
                fence_rx,
                fence_tx,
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

    fn scanout_read(&mut self, resource_id: u32, width: u32, height: u32, out: &mut [u8]) -> bool {
        self.read_scanout_on_worker(resource_id, width, height, out)
    }

    fn scanout_blit_iosurface(&mut self, resource_id: u32, width: u32, height: u32) -> Option<u32> {
        self.call(move |backend| backend.scanout_blit_iosurface(resource_id, width, height))
    }

    fn scanout_present(
        &mut self,
        resource_id: u32,
        width: u32,
        height: u32,
        blit_iosurface: bool,
        readback: Option<&mut [u8]>,
    ) -> ScanoutPresentResult {
        self.present_scanout_on_worker(resource_id, width, height, blit_iosurface, readback)
    }

    fn scanout_present_start(
        &mut self,
        resource_id: u32,
        width: u32,
        height: u32,
        blit_iosurface: bool,
        readback: Option<Vec<u8>>,
    ) -> Option<ScanoutPresentPending> {
        Some(ScanoutPresentPending::new(self.start_present_on_worker(
            resource_id,
            width,
            height,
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
        self.call(move |backend| backend.create_fence(ctx_id, ring_idx, fence_id))
    }

    fn poll_fences(&mut self) {
        // SYNCHRONOUS by design. Fences are only polled while a fenced
        // response is parked (see the pending_fenced gate in
        // virtio_gpu/fence.rs): during that window the guest KMD may be in
        // WFI awaiting the fence MSI, so an async poll whose completion
        // lands after this exit never gets consumed -- no further exits --
        // and firstboot stage1 wedges at create3d/flush=0
        // (p1gate-20260809-213953 and -230715, boot-1). The idle-time
        // renderer decoupling is the gate itself: with no parked fence this
        // function is not called at all (20/20 boot soak).
        let tx = self.fence_tx.clone();
        self.call(move |backend| {
            backend.poll_fences();
            for fence in backend.drain_completed_fences() {
                let _ = tx.send(fence);
            }
        });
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
