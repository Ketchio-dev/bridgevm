//! Typed launch options, separated from unrelated probe arguments.
use std::path::PathBuf;
#[derive(Debug, clap::Args)]
pub(crate) struct LaunchSpecArgs {
    /// Path to the launch manifest. Alone, it is checked and its images are
    /// leased for writing, but nothing runs.
    #[arg(long, value_name = "PATH")]
    pub(crate) launch_spec: Option<String>,
    /// The VMM binary that runs the manifest's VM.
    #[arg(long, value_name = "PATH", requires_all = ["launch_spec", "owned_runtime_stdio"])]
    pub(crate) helper: Option<PathBuf>,
    /// Firmware code image for --launch-spec --helper.
    #[arg(long, value_name = "PATH", requires = "helper")]
    pub(crate) helper_firmware: Option<PathBuf>,
    /// Agent console control file for --launch-spec --helper: the guest
    /// runs the resident agent service and the supervisor appends commands
    /// here (this is how a guest reset is requested through the typed path).
    #[arg(long, value_name = "PATH", requires = "helper")]
    pub(crate) helper_agent_control: Option<PathBuf>,
    /// Helper evidence directory for the app-facing ramfb, display and input surfaces.
    #[arg(long, value_name = "DIR", requires = "helper")]
    pub(crate) helper_evidence_dir: Option<PathBuf>,
    #[arg(long, requires_all = ["helper", "helper_evidence_dir"])]
    pub(crate) helper_host_diagnostic_stop: bool,
    /// The VM's TPM state directory, for --launch-spec --helper.
    #[arg(long, value_name = "DIR", requires = "helper")]
    pub(crate) helper_vtpm_state: Option<PathBuf>,
    /// The refresh rate of the Mac screen the VM window opens on, which the
    /// virtio-gpu EDID advertises (`BRIDGEVM_DISPLAY_REFRESH_HZ`).
    #[arg(long, value_name = "HZ", requires = "helper")]
    pub(crate) helper_display_refresh_hz: Option<u32>,
    #[arg(long, requires = "helper")]
    pub(crate) helper_hda: bool,
    /// The VM's microphone setting: with --helper-hda, the guest microphone
    /// records the Mac's default input (`BRIDGEVM_HDA_MICROPHONE=1`).
    #[arg(long, requires = "helper")]
    pub(crate) helper_hda_microphone: bool,
    /// Expose a generic USB gamepad next to the keyboard and pointer.
    #[arg(long, requires = "helper")]
    pub(crate) helper_gamepad: bool,
    /// Offer a virtual USB camera. Only this app process can supply frames.
    #[arg(long, value_name = "PID", requires = "helper")]
    pub(crate) helper_camera_app: Option<i32>,
    /// The app's copy of the guest agent: an older agent in the guest gets
    /// these files (agent_console/agent_update.rs).
    #[arg(long, value_name = "DIR", requires_all = ["helper", "helper_agent_update_marker", "helper_agent_update_session"])]
    pub(crate) helper_agent_update: Option<PathBuf>,
    /// Disposable tools image; writes remain in memory for this run only.
    #[arg(long, value_name = "PATH", requires_all = ["helper", "helper_evidence_dir"])]
    pub(crate) helper_guest_tools: Option<PathBuf>,
    /// A raw data disk Windows gets besides its own; repeatable, in order.
    #[arg(long = "helper-data-disk", value_name = "PATH", requires = "helper")]
    pub(crate) helper_data_disks: Vec<PathBuf>,
    /// Where a suspend saves the running VM, and the next start continues it from.
    #[arg(long, value_name = "PATH", requires = "helper")]
    pub(crate) helper_suspend_state: Option<PathBuf>,
    /// Rollback mode: run on copies of the disk and UEFI variables in this
    /// directory and remove them when Windows shuts down.
    #[arg(long, value_name = "DIR", requires = "helper")]
    pub(crate) helper_rollback_dir: Option<PathBuf>,
    /// A second Windows display, drawn to display2.fb beside display.fb.
    #[arg(long, requires_all = ["helper", "virtio_gpu"])]
    pub(crate) helper_second_display: bool,
    /// A Linux guest: one virtio-gpu display, 2D or 3D, and Linux keyboard input.
    #[arg(long, requires = "helper")]
    pub(crate) helper_linux_guest: bool,
    /// Allow this Linux VM to run KVM on a Mac with EL2 support.
    #[arg(long, requires = "helper_linux_guest")]
    pub(crate) helper_nested_virtualization: bool,
    /// A Linux installer ISO, attached read-only and started after the disk.
    #[arg(long, value_name = "PATH", requires = "helper_linux_guest")]
    pub(crate) helper_installer_iso: Option<PathBuf>,
    /// The VM bundle's record of the last update, which allows one attempt per app session.
    #[arg(long, value_name = "PATH", requires = "helper_agent_update")]
    pub(crate) helper_agent_update_marker: Option<PathBuf>,
    /// This app session's ID.
    #[arg(long, value_name = "ID", requires = "helper_agent_update")]
    pub(crate) helper_agent_update_session: Option<String>,
    /// Required with --helper: the app owns the run over stdin and stdout, and
    /// sends the vTPM state key there.
    #[arg(long, requires_all = ["helper", "helper_evidence_dir"])]
    pub(crate) owned_runtime_stdio: bool,
}
