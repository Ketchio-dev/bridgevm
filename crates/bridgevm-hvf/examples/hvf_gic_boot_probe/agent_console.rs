use std::collections::{HashSet, VecDeque};
use std::fmt::Write as _;
use std::path::{Path, PathBuf};
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc,
};
use std::time::{Duration, Instant};

use bridgevm_hvf::platform_virt::VirtPlatform;

use super::{hv_vcpus_exit, HvVcpuT, EXIT_CANCELED};

#[path = "host_pasteboard.rs"]
mod host_pasteboard;
#[path = "share_sync.rs"]
mod share_sync;

use host_pasteboard::HostPasteboard;
use share_sync::{
    GuestFileOutcome, GuestVersion, HostFile, LsEntry, ShareSync, SkipReason, SyncAction,
};

#[cfg(test)]
#[path = "agent_console_tests.rs"]
mod agent_console_tests;
#[path = "agent_console/agent_restart.rs"]
mod agent_restart;
#[path = "agent_console/agent_update.rs"]
mod agent_update;
#[path = "agent_console/clip_guest_admission.rs"]
mod clip_guest_admission;
#[path = "agent_console/clip_guest_fingerprint.rs"]
mod clip_guest_fingerprint;
#[path = "agent_console/clip_files.rs"]
mod clip_files;
#[path = "agent_console/clip_files_push.rs"]
mod clip_files_push;
#[path = "agent_console/clip_html.rs"]
mod clip_html;
#[path = "agent_console/clip_image.rs"]
mod clip_image;
#[path = "agent_console/clip_operator_reply.rs"]
mod clip_operator_reply;
#[path = "agent_console/clip_operator_reply_tests.rs"]
mod clip_operator_reply_tests;
#[path = "agent_console/clip_paste.rs"]
mod clip_paste;
#[path = "agent_console/clip_switch.rs"]
mod clip_switch;
#[path = "agent_console/clip_sync.rs"]
mod clip_sync;
#[path = "agent_console/clipboard.rs"]
mod clipboard;
#[path = "agent_console/config.rs"]
mod config;
#[path = "agent_console/control_file.rs"]
mod control_file;
#[path = "agent_console/ctl_input_line_tests.rs"]
mod ctl_input_line_tests;
#[path = "agent_console/ctl_verb_reply_tests.rs"]
mod ctl_verb_reply_tests;
#[path = "agent_console/desktop_scale.rs"]
mod desktop_scale;
#[path = "agent_console/desktop_switch.rs"]
mod desktop_switch;
#[path = "agent_console/display_verbs.rs"]
mod display_verbs;
#[path = "agent_console/dns_flush.rs"]
mod dns_flush;
#[path = "agent_console/file_drop.rs"]
mod file_drop;
#[path = "agent_console/file_out.rs"]
mod file_out;
#[path = "agent_console/guest_link.rs"]
mod guest_link;
#[cfg(test)]
#[path = "agent_console/guest_output_tests.rs"]
mod guest_output_tests;
#[path = "agent_console/harness_protocol.rs"]
mod harness_protocol;
#[path = "agent_console/pointer_cleanup_order_tests.rs"]
mod pointer_cleanup_order_tests;
#[path = "agent_console/print_jobs.rs"]
mod print_jobs;
#[path = "agent_console/protocol.rs"]
mod protocol;
#[path = "agent_console/qemu_guest_agent.rs"]
mod qemu_guest_agent;
#[path = "agent_console/qemu_guest_copy.rs"]
mod qemu_guest_copy;
#[path = "agent_console/resident_service.rs"]
mod resident_service;
#[path = "agent_console/service_queue.rs"]
mod service_queue;
#[path = "agent_console/ctl_wake.rs"]
mod ctl_wake;
#[path = "agent_console/service_thread.rs"]
mod service_thread;
#[path = "agent_console/service_wake.rs"]
mod service_wake;
#[path = "agent_console/share.rs"]
mod share;
#[path = "agent_console/spice_clipboard.rs"]
mod spice_clipboard;
#[path = "agent_console/state.rs"]
mod state;
#[path = "agent_console/time_resync.rs"]
mod time_resync;
#[path = "agent_console/time_zone.rs"]
mod time_zone;
#[path = "agent_console/verb_reply.rs"]
mod verb_reply;
#[path = "agent_console/window_protocol.rs"]
mod window_protocol;
use agent_update::*;
use clip_guest_admission::*;
use clip_guest_fingerprint::*;
use clip_files::*;
use clip_files_push::*;
use clip_image::*;
use host_pasteboard::{HostFiles, HostImage};
use clip_operator_reply::*;
use clip_sync::*;
use clipboard::*;
use config::*;
use control_file::*;
use dns_flush::*;
use file_drop::*;
use file_out::*;
use print_jobs::*;
use protocol::*;
pub use desktop_scale::{request_desktop_scale, DESKTOP_SCALES};
pub use desktop_switch::request_desktop_mode;
pub use qemu_guest_agent::{QemuGuestAgent, LINUX_ANSWERED};
pub use service_thread::{Port, ServiceThread};
pub use service_wake::ServiceWake;
pub use spice_clipboard::SpiceClipboard;
use share::*;
pub use state::AgentConsoleHarness;
use state::*;
use time_resync::*;
use verb_reply::*;
use window_protocol::*;
