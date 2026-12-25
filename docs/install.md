# Installing BridgeVM

BridgeVM targets Windows 11 Arm on Apple silicon. The declared host matrix is
M4/M5; M1, M2 and M3 remain uncovered, and this is not a promise for every Mac.
See [current status](../STATUS.md#known-limitations) for the evidence boundary.
The General Preview is distributed without an Apple Developer ID and is not
notarized. That changes how macOS establishes trust on first open; it does not
authorize Windows test drivers. General Preview installs and imports Windows in 3D-off mode.

> [!NOTE]
> Version numbers restarted at `v0.1.0` on 2026-11-23. `v0.1.0` is built from
> the same source as the withdrawn `v1.1.1`; to replace an installed 1.1.1 app,
> run the installer again. VMs and settings are unaffected.

Install the General Preview with the [terminal installer](#terminal-installer)
or the [DMG](#dmg-from-the-releases-page), then continue with
[What you need after installing](#what-you-need-after-installing). Building the
current source is described [at the end of this guide](#build-the-current-source).

## Terminal installer

```sh
curl -fsSL https://raw.githubusercontent.com/Ketchio-dev/bridgevm/main/install.sh | bash -s -- --launch
```

This command installs the newest General Preview (currently `v0.1.2`). It uses
only tools that come with macOS, so it works on a Mac without the Xcode Command
Line Tools. Quit BridgeVM and shut down its VMs first: the installer refuses to
replace an app that is running.

The bootstrap fetches the full installer at a pinned SHA-256 and refuses to run
anything else. The installer then fails closed at every step:

1. selects the newest non-draft, non-prerelease release carrying
   `BridgeVM-release.json`;
2. verifies that the release contract identifies a 3D-off General Preview with
   no Windows kernel driver, no TESTSIGNING requirement, and no product driver
   injection;
3. downloads the tarball and `SHA256SUMS`, then verifies both the contract and
   tarball before opening the archive;
4. audits the archive before extraction — absolute paths, `..` entries,
   anything outside a single `BridgeVM.app`, and symlinks escaping the bundle
   are all refused;
5. verifies `codesign --verify --deep --strict`, the bundle identifier, the
   declared executable, and that the binary is Apple Silicon native;
6. stages the verified app next to the destination, moves your existing app to
   a backup, renames the new app into place, and re-verifies it there;
7. on any failure after your old app was moved, the old app is restored
   automatically. On success the backup is removed unless you pass
   `--keep-backup`.

Install and update replace only the app bundle. Your VMs (disks, UEFI
variables and vTPM state, by default under
`~/Library/Application Support/BridgeVM/vms` or in the storage folder you
chose), their shared folders and app settings are preserved.

Useful options (forwarded through the one-liner with `bash -s --`):

```text
--version <tag>   install an exact release carrying the required contract
--latest          latest verified General Preview (default)
--dry-run         verify everything, install nothing
--dest <dir>      install somewhere other than /Applications
--keep-backup     keep the previous app as a .backup bundle
--launch          open the app after installing
--verbose         print each verification step
```

If `/Applications` is not writable the installer stops with a clear permission
error instead of failing halfway; it never invokes `sudo` on your behalf. Either
fix the permission or install to a writable `--dest`.

### What verification does and does not guarantee

The checksum is published in the same GitHub release as the tarball, so the
trust root is HTTPS to `github.com` plus that release. Verification proves the
bytes you received are the bytes the release carries and that the bundle seal is
intact. It does **not** prove who built the artifact: the app is ad-hoc signed,
not Developer ID signed or notarized. If you need a stronger provenance chain,
build from source and compare hashes.

A tarball fetched by `curl` carries no quarantine attribute, so the app opens
without the Gatekeeper dialog. That is a UX property, not a security property —
the integrity guarantees come from the checks above, not from skipping
quarantine.

## DMG from the Releases page

Download the `.dmg`, `BridgeVM-release.json`, and `SHA256SUMS` from the
[General Preview release](https://github.com/Ketchio-dev/bridgevm/releases/tag/v0.1.2). Verify
the DMG, open it, and drag BridgeVM into Applications:

```sh
shasum -a 256 BridgeVM-*.dmg   # compare against SHA256SUMS on the release
```

Because a browser download is quarantined and the app is not notarized, the
**first** launch is blocked with "Apple could not verify...". This is expected.
On macOS Sequoia and later the only supported unblock is:

1. Attempt to open the app once (double-click, let it be blocked, dismiss).
2. System Settings → Privacy & Security → scroll to the Security section.
3. Next to the message about BridgeVM, click **Open Anyway** and confirm.

You need to do this once for each version you download: every new DMG is
blocked again on its first launch. Right-click → Open no longer bypasses the
block on current macOS, so the Settings route is the real one.

## What you need after installing

These steps describe the current source. In `v0.1.2` the first screen has two
choices, **Install Windows** and **Import an existing disk**, and Linux, App
Windows, Capture Mouse, Suspend, snapshots of a running VM, data disks, disc
images, discarding changes, Parallels import, dragging files out of Windows and
**Open Windows files on Mac** are missing.

### Install Windows from an ISO

1. Choose **Install Windows**, then drop your Windows 11 Arm ISO on **Windows 11
   Arm ISO** or click **Choose or Drop File…**. If you do not have one yet,
   **Download from Microsoft** opens Microsoft’s Windows 11 Arm64 download page.
2. Keep the name “Windows 11” in **Name (required)** or type another.
3. Choose **Create**. BridgeVM downloads the Windows drivers the first time, copies the
   ISO into the new VM and starts the installation. The VM’s view shows the elapsed time
   and the steps **Check files**, **Prepare media**, **Install Windows** and **Save VM**.
4. Leave the Mac awake until installation finishes. **Keep Mac awake while
   a VM is running or installing** (on by default, in any VM’s **Settings**
   under **All VMs**) prevents idle sleep during installation.
5. When installation finishes, choose **Start**. Finish Windows
   setup and sign in in the VM window. BridgeVM then connects to Windows.

- A Windows 11 Arm64 ISO from Microsoft’s
  [Windows 11 Arm64 download page](https://www.microsoft.com/en-us/software-download/windows11arm64).
  An x64 ISO is refused. The app does not fetch Windows media; it asks you to
  choose the ISO file.
- Signed ARM64 storage, serial and network drivers. BridgeVM downloads the pinned Red Hat
  virtio-win 0.1-299 archive (about 95 MB, Microsoft-signed) from the official
  fedorapeople.org source, refuses it unless its length and SHA-256 match the pins, and
  keeps it under `~/Library/Application Support/BridgeVM/driver-payloads`. To use your own
  instead, open **Use drivers you already have** and choose a folder with exactly the
  storage, serial and network roles, plus an external manifest derived from
  [`windows-guest-payload-v1.example.tsv`](../scripts/win-assets/windows-guest-payload-v1.example.tsv)
  that lists every file and exact SHA-256.

  BridgeVM itself does not redistribute these drivers. The app copies them into the VM bundle.
- Free disk space for the VM. Its disk is 64 GiB by default, the smallest size
  offered. Memory is 6 GiB by default (4 GiB on an 8 GiB Mac).

BridgeVM copies the selected ISO into the VM bundle until installation finishes. When the ISO is
on another drive, that copy needs the ISO’s size plus 1 GiB free on the VM’s
drive. If the installer reports a missing ISO, choose **New VM…** there, or put the ISO back as
`disks/installer.iso` in the VM’s bundle and click **Try Again**. Put a copy there, not your
only ISO: BridgeVM deletes `disks/installer.iso` when installation finishes.

### Import an installed Windows disk

1. Choose **Import a Disk** on the first screen or in **New VM**. Keep the
   prefilled name “Windows 11” or enter a different name.
2. Beside **Windows disk**, click **Choose or Drop File…** and select the
   installed Windows 11 Arm disk. If you have its matching UEFI variables file,
   open **Keep BitLocker and boot settings from the original VM** and select it
   under **UEFI variables file (optional)**. While **Create** is greyed out, the
   line beside it says what is still missing.
3. To keep the VM on another drive, open **Advanced settings** and choose a
   **Location**. Choose **Create**. Select the saved VM in the library and choose **Start** to
   boot it.
4. After the first start, choose **Install Guest Tools** when BridgeVM offers
   it. Shut down Windows and start it again, then run **install.cmd** from the
   **BVTOOLS** drive in Windows and approve the administrator prompt. This enables clipboard sharing and shared folders.

Windows on the imported disk must already have the Red Hat VirtIO Serial
driver; the guest tools install only the BridgeVM agent, which needs it. The VM’s
network adapter is virtio-net, so Windows also needs the NetKVM driver for
networking.

If BitLocker protected this disk with another TPM, have your BitLocker recovery
key ready before the first start.

See the [Windows desktop after an installed-disk import](media/windows-hvf-import-20261126.webp)
from a development build running with 3D off.

Import accepts RAW, QCOW2, Hyper-V VHDX, fixed-size Hyper-V VHD and Parallels
`.hdd` disks. BridgeVM
copies or converts the disk into the library and leaves the source unchanged.
Import needs no driver payload. Convert a dynamic VHD with
`qemu-img convert -O qcow2` before importing. Encrypted QCOW2 disks and disks
that depend on a backing file are refused; export a decrypted, standalone copy from the original VM app first.

Compressed QCOW2 is supported with QEMU's default deflate compression. For
zstd-compressed QCOW2, import a RAW copy instead. Export a RAW copy from the
original VM app, or use `qemu-img` with a new output filename. If you don’t have
`qemu-img`, install it with `brew install qemu`.

```sh
qemu-img convert -O raw "Windows.qcow2" "Windows.raw"
```

Choose `Windows.raw` in the import form.

#### Parallels disks

Shut down Windows in Parallels Desktop first; do not suspend it. Then drop the
VM's `.pvm`, or the `.hdd` inside it, on the disk field. In the file chooser, open
the `.pvm` and the `.hdd` and choose any `.hds` file: BridgeVM reads the whole
disk, including split disks, and imports its current state if the VM has snapshots.
Encrypted disks and disks that keep data outside their own folder are refused.

BridgeVM has been checked against disks made by Parallels Desktop, but no Windows
installation from Parallels has been started in BridgeVM yet.

### Install or import Linux (experimental)

Choose **Linux (Experimental)** on the first screen or in **New VM**, and one of:

- An installer ISO for ARM64 (aarch64) Linux. BridgeVM creates an empty disk of
  the size you choose and starts the installer. The VM starts from its disk as
  soon as Linux is installed there, even with the ISO still attached. To detach
  the ISO, shut down the VM and choose **Remove** beside **Installer ISO** in
  its **Settings**. BridgeVM reads the ISO where you keep it, so leave it there
  until Linux is installed.
- A RAW or QCOW2 disk with ARM64 Linux that starts with UEFI. BridgeVM copies it.
  You need an account on that disk already: a cloud image without a configured
  login has none.

The VM has a display, keyboard, mouse, sound output, NAT networking with port
forwards, pause, suspend and snapshots. Linux needs its virtio GPU,
virtio network, NVMe, USB and Intel HDA (`snd-hda-intel`) drivers; some cloud
images leave the sound driver out. **Shut Down** and **Restart** press the virtual
power button, so a desktop may ask first; for a restart BridgeVM starts the VM
again once Linux has shut down.

After a suspend, a snapshot of the running VM, a pause or your Mac's sleep, the clock in
Linux may be behind. With the `qemu-guest-agent` package in Linux, BridgeVM sets it;
Ubuntu Desktop doesn't install that package by default. Without it, restart Linux. Keep an
attached installer ISO where it is while the VM is suspended.

In a [development build with the 3D stack](#build-and-package-the-app),
**Settings › Display › Use 3D graphics (experimental)** gives Vulkan apps in Linux
your Mac's GPU, from the next start. Linux needs Mesa's Vulkan drivers
(`mesa-vulkan-drivers`) and no driver from BridgeVM. OpenGL apps and the desktop may
draw incorrectly, and Suspend and snapshots of the running VM need it off.

With `qemu-guest-agent` you can also drop files and folders, up to 4 GB at a time, on
the VM window. They go to the desktop or home folder of the user signed in at the
screen. If Linux doesn't allow that (its SELinux rules may not), they go to a new
folder in `/var/tmp/bridgevm` that only this user can open, or only root if nobody is
signed in. The notice names the folder. Nothing in Linux is replaced.

**Use microphone** in the VM's settings, off by default, lets Linux record from your
Mac's default input from the next start.

Copied text goes both ways between your Mac and a Linux desktop that has
`spice-vdagent`, which Fedora Workstation and Ubuntu Desktop install by default. Turn
off **Share clipboard** in the VM's settings to stop it. Images and files are not copied.

To share a Mac folder, shut Linux down and turn on **Share a folder** in the VM's
settings. From the next start a Linux with systemd 254 or later, such as current Fedora
and Ubuntu, has it at `/media/Mac`. Linux can read and copy the files there but not
change them, and links in the folder that lead out of it don't reach your Mac. A file
that is open in Linux stays readable there if you move or delete it on the Mac. If the
folder is on an external drive, shut the VM down before you eject the drive.

Linux has no Guest Tools, so there is no disc image, and there is no TPM. Text is typed as US keyboard keys, so keep the US layout in Linux.

### Disc images

While Windows runs, choose **Insert Disc Image…** in the VM's menu in the
library or in the **Virtual Machine** menu and pick an ISO file. Guest Tools
mounts it as a DVD drive and BridgeVM shows its letter. Without Guest Tools,
open `disc.iso` on the BVDISC drive that appears. **Eject Disc Image** takes it
out. The image is read in place and never changed; keep its drive connected
while it is in. It stays in through a Windows restart and a suspend, and the
drive is empty after Windows shuts down.

### Snapshots

In the VM's **Settings** under **Snapshots**, enter a name if you want one and
click **Create Snapshot**. With Windows shut down, it saves the Windows disk and
boot settings. While Windows runs, it also saves the open apps: Windows stops
for a few seconds, then runs on while BridgeVM finishes the snapshot, and
restoring it later continues Windows from that moment. Such a snapshot can take
as much extra space as the VM's memory and holds whatever was in it.

To restore a snapshot, shut down Windows first. One taken while Windows ran
needs the VM's CPU, memory and devices as they were then, and the BridgeVM
version that made it may be needed too; otherwise choose **Discard Suspended
State…** to start Windows from its disk as after a power loss. With 3D graphics
or data disks, or on a drive that isn't APFS, shut down Windows before creating
a snapshot.

### Suspend

**Suspend**, in the VM's menu in the library or the **Virtual Machine** menu,
saves Windows with its open apps to a file in the VM's folder and frees the
VM's memory. The next start continues it. The file can be as large as the VM's
memory and holds whatever Windows had in memory, so it is readable only by your
Mac account; it is removed when Windows continues.

While Windows is suspended, don't change the VM's CPU, memory or devices:
BridgeVM refuses to continue it until you change them back. Snapshots,
duplicating, moving and expanding the disk wait until Windows has continued and
shut down. To give up the suspended session, choose **Discard Suspended
State…** in the VM's menu; Windows then starts as after a power loss. Suspend
isn't available with 3D graphics, or while the Guest Tools drive is attached.

### Discard changes at shutdown

With Windows shut down, turn on **Discard changes at shutdown** in the VM's
**Settings** under **Disk**. Windows then runs on a copy of its disk, which
BridgeVM deletes when Windows shuts down, so the next start is like the last one
before you turned it on. That includes files saved in Windows and Windows
updates. Restarting or suspending Windows keeps the changes. Shared folders,
data disks and the TPM aren't rolled back. The VM must be on an APFS drive, and
the copy uses Mac storage only for what Windows changes.

### Data disks

Shut down Windows, open the VM's **Settings**, enter a size beside **New data
disk** under **Hardware** and click **Add Disk**. The next time Windows starts,
Guest Tools formats the new disk and BridgeVM shows its drive letter. Without
Guest Tools, set the disk up in Windows' Disk Management.

A VM can have up to eight data disks. Each is a file in the VM's folder that
uses Mac storage only as Windows writes to it, so duplicating, moving or
deleting the VM includes them. Snapshots contain only the Windows disk:
restoring one leaves data disks as they are. **Remove…** moves a disk's file to
the Trash. If a data disk's file is missing or in use, Windows starts without
it and BridgeVM says so.

### Shared folder and dropped files

Every new VM, installed or imported, shares the Mac folder
`~/BridgeVM Shared Folders/<VM name>` as `C:\bridgevm-share` in Windows. VMs
created by v0.1.0 use the folder named under
[Uninstall](#updating-rolling-back-uninstalling). To share another folder, shut
down Windows and change it in the VM's **Settings** under **Sharing**. A file you
delete from it in Windows moves to the Mac's Trash; on a drive without a Trash,
such as some network drives, it is deleted. Files you
drop on the VM window are copied into Windows: on a folder window they move into
that folder, apps that accept drops can open them, and anywhere else they stay
on the Windows desktop. If the copy succeeds but Guest Tools can’t deliver the
items to a window, BridgeVM tells you. Drag the copies from the Windows desktop
instead of copying them again from Finder.

To copy files the other way, drag them from a Windows window or the Windows
desktop out of the VM window, hold them outside it for a moment until their
icons appear, and drop them in Finder or on an app that accepts files from Mail
or Photos. The originals stay in Windows. The first drag can take a second or
two longer. One drag carries up to 16 GB and 4,096 files and folders.

### Open Windows links on Mac

With Guest Tools running, turn on **Open Windows links on Mac** in the VM’s
settings. In Windows, go to **Settings > Apps > Default apps** and choose
**BridgeVM** as your browser. Web links then open in the Mac’s default browser.
To stop forwarding, turn the setting off. If Windows still lists BridgeVM as
its default, choose your Windows browser again under **Default apps**.

### Open Windows files on Mac

With Guest Tools running, turn on **Open Windows files on Mac** in the VM’s
settings. Then right-click a file in Windows, choose **Show more options** and
**Open on Mac**. A file in the shared folder opens in place. Any other file is
copied to your Mac’s Downloads folder and the copy opens there, so changes you
make to it don’t go back to Windows. Documents, pictures, sound and video open
in the Mac’s default app; anything else, such as a script or an installer, is
only shown in Finder. Folders have no **Open on Mac**.

### Display drivers after setup

The General Preview bundles no Windows driver and accepts no graphics-driver
package at creation; Windows is created with the standard display and 3D
acceleration off. Once Windows runs and BridgeVM is connected, open **Settings**
→ **Display** and choose **Install Display Driver**, or choose **Install Driver** in
the notice over the Windows display. Windows downloads the Microsoft-signed Red Hat
virtio-win display driver itself (about 95 MB). Then choose **Restart Now** in
the notice, or shut down the VM and start it again. Restarting Windows inside
the VM is not enough: it cannot attach the new display. After that the display
follows the window size; without it the resolution is fixed per VM (1280x800 by
default).

With the display driver installed, BridgeVM also offers **Retina
resolution** under **Settings** → **Display**. It is experimental and off by
default: on a Retina display, Windows uses the window's native pixels with 200%
scaling, which uses more CPU.

### App Windows

This is experimental: it was tried on one Mac with a non-Retina display, at 100%
and 125% Windows scaling. While Windows runs with Guest Tools connected, choose
**Virtual Machine › Enter App Windows** (⌃⌘C) to show each open Windows app window
as its own Mac window, without the Windows desktop.

- Move and resize the windows by Windows' own title bars and borders, or with
  **Window › Center**, **Fill** or **Move & Resize**. ⌘M minimizes a window, and
  **File › Close** closes it in Windows too. ⌘\` and the **Window** menu switch
  between them.
- All of them share one Mac display, or two with [Second display](#second-display)
  on. Without it, take a window to another display and BridgeVM offers to move
  them all there.
- Click the BridgeVM icon in the Dock for the Windows Start menu; its Dock menu
  lists your Windows apps.
- The Windows taskbar is hidden until you leave App Windows. **Virtual Machine ›
  Show Windows Taskbar** shows it at the bottom of the screen, with its tray icons.
- The VM window's notices, such as low disk space, show in a small panel at the
  bottom of the screen.

### Capture Mouse

This is experimental, and not yet tried in a game. For games that turn with the
mouse, choose **View › Capture Mouse** (⌃⌘M) in the VM window. The Mac pointer is
hidden and Windows gets the mouse's movement. ⌃⌘M, or another window in front,
gives it back. Keys are held by their place on the keyboard, so W, A, S and D work
with any Mac input source. It needs current Guest Tools and isn't available for
Linux.

### Second display

This is experimental and off by default. With the display driver installed, shut
Windows down and turn on **Second display** in the VM's **Settings** under
**Display**. When Windows starts it has a second monitor in a window of its own:
on the Mac's other screen when there is one, else beside the VM window. Resizing
either window changes that display's resolution, and a Windows window can be
dragged from one display to the other. Closing the window leaves the display on;
**Virtual Machine › Show Second Display** opens it again.

Windows can show its sign-in screen on either display. Until you sign in, the
keyboard works in both windows, but the mouse doesn't work in the second one.
Files dropped on the second display go to the Windows desktop. In App Windows,
each window shows on the Mac display that has its Windows display; with one Mac
display, the windows of both show there. 3D graphics aren't available while the
setting is on.

## Updating, rolling back, uninstalling

- **Update**: quit BridgeVM and shut down its VMs, then run the installer again
  (optionally `--version <tag>` to pin). The previous app is preserved until the
  new one verifies in place. If you installed from the DMG, download the new
  version's DMG, verify it and drag BridgeVM into Applications again; its first
  launch is blocked again, so repeat **Open Anyway** as described above.
- **Roll back**: run the installer with `--version <older-tag>`, or if you
  updated with `--keep-backup`, remove the new app and rename the
  `BridgeVM.app.backup-*` bundle back.
- **Uninstall**: delete `/Applications/BridgeVM.app`. That removes the app
  only. Your VMs live under `~/Library/Application Support/BridgeVM/vms` (or
  the storage folder you chose); delete them only if you also want to destroy
  their disks and vTPM state. New VMs use
  `~/BridgeVM Shared Folders/<VM name>` by default. VMs created by v0.1.0
  keep their saved path, normally `~/BridgeVM 공유/<VM name>`. Uninstalling
  preserves those folders and their files. vTPM keys stay in the Keychain
  (`com.bridgevm.vtpm-state-key.v1`).

## Known limits of the unsigned distribution

- `spctl -a` reports the app rejected; that is what "not notarized" looks like
  and is expected. The ad-hoc codesign seal is still verified intact by the
  installer and can be re-checked any time with
  `codesign --verify --deep --strict /Applications/BridgeVM.app`.
- macOS may quarantine the app if you copy it through a browser-synced folder;
  use the System Settings "Open Anyway" flow above if the block appears.
- The checksum and ad-hoc signature establish artifact integrity relative to
  the GitHub release; they do not establish a Developer ID publisher identity.

Graphics-driver development is a separate, opt-in test environment. It is not
an installation option in the General Preview; see the
[distribution channel contract](distribution-channels.md).

## Build the current source

Build the current source when you want to inspect exactly what you run.
Requirements are Apple silicon, macOS 15+, Xcode/Swift, and Rust 1.85+. Follow the
[development setup](../CONTRIBUTING.md#set-up-a-development-checkout) for toolchains.
The app is built by the same
[packager](../apps/macos/scripts/package-hvf-control-app.sh) the
[release workflow](../.github/workflows/release.yml) runs. It compiles the Swift
app and the Rust helpers itself, but it needs the native dependencies below
first.

### Prepare the native dependencies

- Install the Homebrew packages `meson`, `ninja`, `pkgconf`, `libepoxy`,
  `molten-vk`, `vulkan-loader`, `vulkan-headers`, `openssl@3` and `zig`. Ensure
  the `python3` on your PATH can import PyYAML (`python3 -c 'import yaml'`). The
  [3D host stack build script](../scripts/build-3d-host-stack.sh) checks its
  inputs before fetching and building its pinned renderer.
- The [TPM bundler](../apps/macos/scripts/bundle-libtpms.sh) requires **libtpms
  0.10.2** from Homebrew at `/opt/homebrew`; check it with
  `brew list --versions libtpms`. Installing the latest Homebrew package does not
  guarantee this version; if it is unavailable, packaging is blocked. The release
  workflow records the pinned Homebrew recipe used on disposable hosted runners;
  do not copy its runner-only Homebrew checkout replacement onto your development
  Mac.

### Build and package the app

Run these in one shell:

```sh
git clone https://github.com/Ketchio-dev/bridgevm.git
cd bridgevm
export BRIDGEVM_3D_DIR="$PWD/target/native-host"
export BRIDGEVM_VENUS_PREFIX="$BRIDGEVM_3D_DIR/prefix"
scripts/build-3d-host-stack.sh --renderer-only
scripts/verify-venus-native-artifacts.sh
scripts/build-pinned-wimlib-runtime.sh --output "$PWD/target/wimlib-runtime"
apps/macos/scripts/package-hvf-control-app.sh \
  --output target/BridgeVM.app \
  --wimlib-runtime "$PWD/target/wimlib-runtime"
open target/BridgeVM.app
```

The builder keeps its sources and build trees below `BRIDGEVM_3D_DIR` and
installs into `BRIDGEVM_VENUS_PREFIX`, which the Rust linker reads. The
packager always builds the Windows HVF probe with its `venus` feature and
bundles the renderer libraries, including for a 3D-off guest. These are host
build dependencies; 3D acceleration is excluded from General Preview and v1.

For 3D development, run the builder without `--renderer-only`. It then also
builds LLVM 15.0.7, DXMT and MoltenVK, which needs `cmake` and Xcode with its
Metal toolchain (`xcodebuild -downloadComponent MetalToolchain` installs it).
Packaging with `BRIDGEVM_BUNDLE_3D_STACK=1` adds the render server, DXMT and
MoltenVK to that development build. Release builds never carry them: DXMT is
LGPL-licensed, and shipping it publicly is an operator licensing decision.

The [wimlib builder](../scripts/build-pinned-wimlib-runtime.sh) downloads the
pinned wimlib source, checks its SHA-256 and builds the `wimlib-imagex` helper
the app uses for Windows ISO installation; pass `--source-archive` with an
absolute path to build from a tarball you already have. Neither script
overwrites existing output, so delete `target/wimlib-runtime` or
`target/BridgeVM.app` before building them again.

The result is an ad-hoc-signed app; the packager refuses to finish if a resource
the app requires for ISO installation is missing. Choose your own Windows ISO,
then let the app prepare the drivers or select your own signed driver payload. Set `BRIDGEVM_CODESIGN_IDENTITY`
to sign with your own identity. A local build does not turn the checkout into
release evidence. Contributors should follow
[`CONTRIBUTING.md`](../CONTRIBUTING.md) and run the appropriate deterministic
checks.
