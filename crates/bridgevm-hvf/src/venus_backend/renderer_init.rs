#![allow(non_camel_case_types)]
use super::*;

use std::{
    env,
    os::raw::{c_int, c_void},
    ptr,
    sync::{Arc, Mutex},
};

use crate::virtio_gpu_3d::{CompletedFence, VIRTIO_GPU_RESP_ERR_UNSPEC};

/// Host mapping of a guest-visible Venus resource.
///
/// `host_ptr` is a raw renderer mapping; `Send` is asserted because the
/// mapping is only ever dereferenced on the renderer worker thread, which
/// owns the backend.
#[derive(Clone, Copy)]
pub(crate) struct VenusMappedResource {
    pub(crate) host_ptr: *mut u8,
    pub(crate) size: usize,
    pub(crate) map_info: Result<u32, c_int>,
    pub(crate) refs: usize,
}

unsafe impl Send for VenusMappedResource {}

impl VenusBackend {
    pub(crate) fn map_resource_ref(&mut self, resource_id: u32) -> Option<VenusMappedResource> {
        if let Some(mapped) = self.mapped_resources.get_mut(&resource_id) {
            mapped.refs = mapped.refs.saturating_add(1);
            return Some(*mapped);
        }
        let mut ptr_out: *mut c_void = ptr::null_mut();
        let mut size = 0u64;
        let ret = unsafe { virgl_renderer_resource_map(resource_id, &mut ptr_out, &mut size) };
        if ret != 0 || ptr_out.is_null() {
            eprintln!(
                "{}: resource_map res={resource_id} ret={ret} ptr={ptr_out:p} size={size}",
                self.protocol.label()
            );
            return None;
        }
        let mut map_info = 0u32;
        let info_ret = unsafe { virgl_renderer_resource_get_map_info(resource_id, &mut map_info) };
        // A shared texture can have a CPU mapping and no guest cache policy.
        // Scanout needs the bytes. MAP_BLOB also needs the cache policy.
        let map_info = if info_ret == 0 {
            Ok(map_info)
        } else {
            Err(info_ret)
        };
        let mapped = VenusMappedResource {
            host_ptr: ptr_out.cast::<u8>(),
            size: usize::try_from(size).ok()?,
            map_info,
            refs: 1,
        };
        self.mapped_resources.insert(resource_id, mapped);
        Some(mapped)
    }

    pub(crate) fn unmap_resource_ref(&mut self, resource_id: u32) {
        let Some(mapped) = self.mapped_resources.get_mut(&resource_id) else {
            return;
        };
        if mapped.refs > 1 {
            mapped.refs -= 1;
            return;
        }
        self.mapped_resources.remove(&resource_id);
        let ret = unsafe { virgl_renderer_resource_unmap(resource_id) };
        if ret != 0 {
            eprintln!(
                "{}: resource_unmap res={resource_id} ret={ret}",
                self.protocol.label()
            );
        }
    }
}

extern "C" fn write_fence(_cookie: *mut c_void, _fence: u32) {}

/// Runs on the renderer's per-context sync threads for Venus and Neptune
/// fences, and inside virgl_renderer_poll() for VirGL ones. The renderer owner
/// drains `completed` and keeps the outstanding-fence accounting.
pub(crate) extern "C" fn write_context_fence(
    cookie: *mut c_void,
    ctx_id: u32,
    ring_idx: u32,
    fence_id: u64,
) {
    if cookie.is_null() {
        return;
    }
    let shared = unsafe { &*(cookie as *const Mutex<VenusShared>) };
    let wake = {
        let mut shared = shared.lock().unwrap();
        shared.completed.push(CompletedFence {
            ctx_id,
            ring_idx: ring_idx as u8,
            fence_id,
        });
        // The worker drains the whole list, so only the fence that makes it
        // non-empty needs to wake it.
        if shared.completed.len() == 1 {
            shared.wake_worker.clone()
        } else {
            None
        }
    };
    if let Some(wake) = wake {
        let _ = wake.send(VenusWorkerMessage::FencesRetired);
    }
}

/// Returns whether Neptune (capset 7) came up with the renderer.
pub(crate) fn init_renderer(
    shared: Arc<Mutex<VenusShared>>,
    protocol: VirtioGpuRendererProtocol,
) -> Result<bool, String> {
    // virglrenderer stores the callback cookie process-globally. Leak one Arc
    // clone so the raw cookie remains stable for callbacks until process exit.
    let cookie = Arc::into_raw(shared) as *mut c_void;
    let create_gl_context: Option<
        extern "C" fn(
            cookie: *mut c_void,
            scanout_idx: c_int,
            param: *mut virgl_renderer_gl_ctx_param,
        ) -> virgl_renderer_gl_context,
    > = Some(host_gl::create_gl_context);
    let destroy_gl_context: Option<
        extern "C" fn(cookie: *mut c_void, ctx: virgl_renderer_gl_context),
    > = Some(host_gl::destroy_gl_context);
    let make_current: Option<
        extern "C" fn(
            cookie: *mut c_void,
            scanout_idx: c_int,
            ctx: virgl_renderer_gl_context,
        ) -> c_int,
    > = Some(host_gl::make_current);
    let callbacks = Box::leak(Box::new(virgl_renderer_callbacks {
        version: VIRGL_RENDERER_CALLBACKS_VERSION,
        write_fence: Some(write_fence),
        create_gl_context,
        destroy_gl_context,
        make_current,
        get_drm_fd: None,
        write_context_fence: Some(write_context_fence),
        get_server_fd: None,
        get_egl_display: None,
    }));
    let mut flags = protocol.init_flags_for(renderer_cap_set(VIRTIO_GPU_CAPSET_NEPTUNE).1);
    // Stock Mesa on Linux honors use_guest_vram by importing a blob before
    // VkDeviceMemory exists. The pinned macOS renderer supports the reverse
    // order (allocate, then export). Leave the Windows driver contract alone.
    if linux_venus() {
        flags &= !VIRGL_RENDERER_USE_GUEST_VRAM;
    }
    init_with_retry(protocol, flags, |flags| unsafe {
        virgl_renderer_init(cookie, flags, callbacks)
    })
}

pub(super) fn init_with_retry(
    protocol: VirtioGpuRendererProtocol,
    mut flags: c_int,
    mut init: impl FnMut(c_int) -> c_int,
) -> Result<bool, String> {
    let mut ret = init(flags);
    if ret != 0 && flags & VIRGL_RENDERER_NEPTUNE != 0 {
        // A failed init cleans up, so the renderer can start again without
        // Neptune and keep Vulkan.
        eprintln!(
            "virtio-gpu: Neptune initialization failed (ret={ret}); retrying without Neptune"
        );
        flags &= !VIRGL_RENDERER_NEPTUNE;
        ret = init(flags);
    }
    if ret == 0 {
        Ok(flags & VIRGL_RENDERER_NEPTUNE != 0)
    } else {
        Err(format!(
            "virgl_renderer_init protocol={} flags=0x{flags:x} failed ret={ret}; resp_err={VIRTIO_GPU_RESP_ERR_UNSPEC:#x}",
            protocol.label()
        ))
    }
}

#[cfg(target_os = "macos")]
pub(crate) mod host_gl {
    use std::sync::atomic::{AtomicPtr, Ordering};

    use super::*;

    type CGLContextObj = *mut c_void;
    type CGLPixelFormatObj = *mut c_void;

    const K_CGL_PFA_ACCELERATED: c_int = 73;
    const K_CGL_PFA_ALLOW_OFFLINE_RENDERERS: c_int = 96;
    const K_CGL_PFA_OPENGL_PROFILE: c_int = 99;
    const K_CGL_OGLP_VERSION_3_2_CORE: c_int = 0x3200;

    static FIRST_SHARED_CONTEXT: AtomicPtr<c_void> = AtomicPtr::new(ptr::null_mut());
    static LAST_CURRENT_CONTEXT: AtomicPtr<c_void> = AtomicPtr::new(ptr::null_mut());

    unsafe extern "C" {
        fn CGLChoosePixelFormat(
            attribs: *const c_int,
            pix: *mut CGLPixelFormatObj,
            npix: *mut c_int,
        ) -> c_int;
        fn CGLDestroyPixelFormat(pix: CGLPixelFormatObj) -> c_int;
        fn CGLCreateContext(
            pix: CGLPixelFormatObj,
            share: CGLContextObj,
            ctx: *mut CGLContextObj,
        ) -> c_int;
        fn CGLDestroyContext(ctx: CGLContextObj) -> c_int;
        fn CGLSetCurrentContext(ctx: CGLContextObj) -> c_int;
    }

    fn supports_requested_version(param: &virgl_renderer_gl_ctx_param) -> bool {
        if param.compat_ctx != 0 {
            return false;
        }
        match (param.major_ver, param.minor_ver) {
            (4, minor) => minor <= 1,
            (3, minor) => minor >= 2,
            _ => false,
        }
    }

    /// CGL's current context is thread-local. The virtio-gpu device is already
    /// serialized by the platform lock, but consecutive MMIO exits can run on
    /// different vCPU host threads. Rebind the renderer's last logical context
    /// before entering virglrenderer so a same-context fast path cannot inherit
    /// a null or stale thread-local CGL binding.
    pub fn rebind_last_context() {
        let context = LAST_CURRENT_CONTEXT.load(Ordering::Acquire);
        if context.is_null() {
            return;
        }
        let ret = unsafe { CGLSetCurrentContext(context) };
        if ret != 0 {
            eprintln!("virgl: rebind current cgl failed ret={ret} ctx={context:p}");
        }
    }

    pub extern "C" fn create_gl_context(
        _cookie: *mut c_void,
        scanout_idx: c_int,
        param: *mut virgl_renderer_gl_ctx_param,
    ) -> virgl_renderer_gl_context {
        if param.is_null() {
            eprintln!("virgl: create_gl_context cgl unavailable: null context params");
            return ptr::null_mut();
        }
        let param = unsafe { &*param };
        eprintln!(
            "virgl: create_gl_context cgl request scanout_idx={scanout_idx} major={} minor={} shared={} compat={}",
            param.major_ver, param.minor_ver, param.shared, param.compat_ctx
        );
        if !supports_requested_version(param) {
            return ptr::null_mut();
        }

        let attribs = [
            K_CGL_PFA_OPENGL_PROFILE,
            K_CGL_OGLP_VERSION_3_2_CORE,
            K_CGL_PFA_ACCELERATED,
            K_CGL_PFA_ALLOW_OFFLINE_RENDERERS,
            0,
        ];
        let mut pixel_format = ptr::null_mut();
        let mut npix = 0;
        let choose_ret =
            unsafe { CGLChoosePixelFormat(attribs.as_ptr(), &mut pixel_format, &mut npix) };
        if choose_ret != 0 || pixel_format.is_null() || npix <= 0 {
            eprintln!(
                "virgl: create_gl_context cgl unavailable: CGLChoosePixelFormat ret={choose_ret} npix={npix}"
            );
            return ptr::null_mut();
        }

        let share_context = if param.shared {
            FIRST_SHARED_CONTEXT.load(Ordering::SeqCst)
        } else {
            ptr::null_mut()
        };
        let mut context = ptr::null_mut();
        let create_ret = unsafe { CGLCreateContext(pixel_format, share_context, &mut context) };
        unsafe {
            CGLDestroyPixelFormat(pixel_format);
        }
        if create_ret != 0 || context.is_null() {
            eprintln!(
                "virgl: create_gl_context cgl unavailable: CGLCreateContext ret={create_ret} shared={} share_context={share_context:p}",
                param.shared
            );
            return ptr::null_mut();
        }
        let _ = FIRST_SHARED_CONTEXT.compare_exchange(
            ptr::null_mut(),
            context,
            Ordering::SeqCst,
            Ordering::SeqCst,
        );
        eprintln!(
            "virgl: create_gl_context cgl success context={context:p} shared={} share_context={share_context:p}",
            param.shared
        );
        context.cast::<c_void>()
    }

    pub extern "C" fn destroy_gl_context(_cookie: *mut c_void, ctx: virgl_renderer_gl_context) {
        if ctx.is_null() {
            return;
        }
        let context = ctx.cast::<c_void>();
        let _ = FIRST_SHARED_CONTEXT.compare_exchange(
            context,
            ptr::null_mut(),
            Ordering::SeqCst,
            Ordering::SeqCst,
        );
        let _ = LAST_CURRENT_CONTEXT.compare_exchange(
            context,
            ptr::null_mut(),
            Ordering::SeqCst,
            Ordering::SeqCst,
        );
        unsafe {
            CGLSetCurrentContext(ptr::null_mut());
            CGLDestroyContext(context);
        }
    }

    pub extern "C" fn make_current(
        _cookie: *mut c_void,
        _scanout_idx: c_int,
        ctx: virgl_renderer_gl_context,
    ) -> c_int {
        let ret = unsafe { CGLSetCurrentContext(ctx.cast::<c_void>()) };
        if ret != 0 {
            eprintln!("virgl: make_current cgl failed ret={ret} ctx={ctx:p}");
        } else {
            LAST_CURRENT_CONTEXT.store(ctx.cast::<c_void>(), Ordering::Release);
        }
        ret
    }
}

#[cfg(not(target_os = "macos"))]
pub(crate) mod host_gl {
    use super::*;

    pub extern "C" fn create_gl_context(
        _cookie: *mut c_void,
        _scanout_idx: c_int,
        _param: *mut virgl_renderer_gl_ctx_param,
    ) -> virgl_renderer_gl_context {
        eprintln!("virgl: create_gl_context unavailable: BridgeVM has no VirGL GL winsys");
        ptr::null_mut()
    }

    pub extern "C" fn destroy_gl_context(_cookie: *mut c_void, _ctx: virgl_renderer_gl_context) {}

    pub extern "C" fn make_current(
        _cookie: *mut c_void,
        _scanout_idx: c_int,
        _ctx: virgl_renderer_gl_context,
    ) -> c_int {
        -1
    }

    pub fn rebind_last_context() {}
}

/// Development defaults for a launcher that names no Vulkan ICD: Homebrew's
/// MoltenVK. The app's runtime names the bundled ICD, so its render server
/// never searches a Homebrew install.
pub(crate) fn set_env_defaults() {
    if env::var_os("VK_ICD_FILENAMES").is_none() {
        env::set_var(
            "VK_ICD_FILENAMES",
            "/opt/homebrew/etc/vulkan/icd.d/MoltenVK_icd.json",
        );
        append_env_default_path("DYLD_FALLBACK_LIBRARY_PATH", "/opt/homebrew/lib");
    }
    // Neptune's supported backend is the native arm64 DXMT one; D3DMetal
    // cannot ship with the app. The render server picks the worker slice,
    // and the capset its feature bits, from this variable.
    if env::var_os("NPT_BACKEND").is_none() {
        env::set_var("NPT_BACKEND", "dxmt");
    }
}

pub(crate) fn append_env_default_path(key: &str, value: &str) {
    let current = env::var_os(key)
        .map(|v| v.to_string_lossy().into_owned())
        .unwrap_or_default();
    if current.split(':').any(|part| part == value) {
        return;
    }
    let next = if current.is_empty() {
        value.to_string()
    } else {
        format!("{value}:{current}")
    };
    env::set_var(key, next);
}
