# Linux VMs: shared folder and clipboard

Plan only, 2026-12-25. Nothing here is built. Sizes marked "estimate" are guesses
from similar code in this repository, not measurements.

Files can already be dropped on the VM window, and `vmctl.py put-file` and `get-file`
copy one file. Both need `qemu-guest-agent` in Linux.

## Shared folder: virtio-fs

Linux mounts it with its own driver: `mount -t virtiofs bridgevm /mnt/mac`. The guest
needs no BridgeVM software. The Mac side has to answer Linux's file requests (the FUSE
protocol) from a folder on the Mac.

| Part | Estimate |
|---|---|
| Virtio device: PCI transport, one request queue, config with the mount tag | 400 lines |
| FUSE messages: parse, check lengths, reply | 600 lines |
| File server on the Mac folder: names, open files, read, write, rename, delete | 1,200 lines |
| App setting, runner option, mount help | 200 lines |
| Tests | 600 lines |

About 3,000 lines in all. For comparison, libkrun's macOS server and its FUSE layer
(`passthrough.rs`, `server.rs`, `fuse.rs`, `filesystem.rs`) have 7,710 lines. It is
Apache-2.0 with some BSD-3 files, so parts could be reused with attribution. The Windows
shared folder can't be: it synchronises copies through Guest Tools and is not a file
system.

Risks, worst first:

1. **Escaping the folder.** Linux's root controls every request. Each name must be one
   component, opened relative to an open folder without following symbolic links.
2. **Losing data.** A Linux `fsync` must reach the Mac's disk with `F_FULLFSYNC`, and
   replacing an open file by a rename must keep the old one readable.
3. **Suspend.** Linux keeps file numbers and open files across a suspend; the Mac side
   would have to save them. The first version should refuse Suspend and running
   snapshots while a folder is shared, as 3D does.
4. **Differences between the systems.** Mac volumes usually ignore case; owners and
   modes differ. The first version shows every file as owned by one Linux user and
   doesn't store owners.
5. **Changes made on the Mac.** Linux doesn't hear of them. Attributes may be cached for
   about a second, and there is no change notification.
6. **SELinux.** Confined services in Linux may not read the mount.

9p has a smaller protocol, but needs the same file server and has the same risks, and
RHEL and its rebuilds leave its driver out. It is not worth a separate path.

Order: a read-only share first (about 1,800 lines, estimate), which removes risk 2 and
most of 4. Add writing only after that has run on a real Linux VM with a Git checkout and
a build. Before starting, check whether SSH (`sshfs`, or a Mac app that mounts the
VM over a port forward) is enough for the people asking.

## Clipboard text

| | `spice-vdagent` on a second virtio-serial port | `qemu-guest-agent` running `wl-copy` and `wl-paste` |
|---|---|---|
| In Linux | A package many distributions offer; it starts with the desktop | `wl-clipboard`, plus commands run in the user's session |
| GNOME on Wayland | Reported to work: GNOME passes the clipboard to X11 programs | No background access to the clipboard: `wl-paste --watch` fails, and `wl-copy` briefly opens a window |
| KDE on Wayland | Mac to Linux reported to work, Linux to Mac reported broken | KDE 6.4 and later allow background access |
| Fedora with SELinux | It has its own service | The agent is confined, and its commands may be refused |
| Noticing a copy in Linux | It sends a message | Ask again and again |

Choose `spice-vdagent`. The agent route fails on GNOME, the default desktop of Fedora
and Ubuntu.

Work, about 700 lines with tests (estimate):

- A second port, `com.redhat.spice.0`, in `virtio_console`, for Linux VMs only. The
  device has one agent port today, so its queues and saved state need a second one. A VM
  suspended without that port must still resume, as was done for the first port.
- The vdagent messages: capabilities, clipboard grab, request, data and release, in
  chunks. Every length from Linux is checked and text is limited to a fixed size.
- The Mac side: the existing clipboard switch and its directions apply unchanged. Text
  only; concealed and transient Mac clipboard items are never sent.

Risks:

- `spice-vdagent` also offers mouse, display size and file transfer. BridgeVM must not
  announce those, or its own mouse and display handling would compete with it.
- KDE's Linux to Mac direction may stay broken until `spice-vdagent` or KDE changes. The
  setting would have to say so.

Check first, on the Fedora clone with a desktop: whether `spice-vdagentd` starts once
the port exists, and whether text copied in a native Wayland app arrives. If it doesn't
on GNOME, stop there.

## Sources

- libkrun `src/devices/src/virtio/fs`, main branch, read 2026-12-25
- KDE bugs [510225](https://bugs.kde.org/show_bug.cgi?id=510225) and 470057: which
  desktops pass the clipboard to `spice-vdagent`
- [Data-control support by desktop](https://lamco.ai/products/lamco-dsi-tools/interfaces/ext-data-control-v1/):
  absent in GNOME Shell 51 on Fedora 45, captured in November 2026
- [wl-clipboard issue 90](https://github.com/bugaevc/wl-clipboard/issues/90): the window
  `wl-copy` opens on GNOME
- [selinux-policy pull request 3122](https://github.com/fedora-selinux/selinux-policy/pull/3122):
  what a confined `qemu-guest-agent` may run
