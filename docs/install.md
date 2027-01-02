# Installing BridgeVM

The [General Preview download](https://github.com/Ketchio-dev/bridgevm/releases/tag/v0.1.2)
installs **v0.1.2**, for Windows 11 Arm. It requires Apple silicon and macOS
15 or later. The declared host matrix covers M4 and M5, not M1–M3. See
[known limits](../STATUS.md#known-limitations).

Install with the [terminal installer](#terminal-installer) or the [DMG](#dmg-from-the-releases-page),
then [set up Windows](#what-you-need-after-installing). For Linux and other
unreleased features, [build the current source](#build-the-current-source).
Neither build is notarized. General Preview runs with 3D off.

## Terminal installer

```sh
curl -fsSL https://raw.githubusercontent.com/Ketchio-dev/bridgevm/main/install.sh | bash -s -- --launch
```

This command installs the newest General Preview (currently `v0.1.2`). It uses
only tools that come with macOS, so it works on a Mac without the Xcode Command
Line Tools. If you already use BridgeVM, [prepare your VMs for the update](#updating-rolling-back-uninstalling)
first. The installer refuses to replace an app that is running.

The bootstrap verifies the installer against a pinned SHA-256. The installer
checks the General Preview release description, archive checksums and paths,
app identity and ad-hoc signature. It verifies the new app in place and
restores the previous copy if that fails. The installer in this checkout
also checks the minimum macOS version before replacing the app. If the
release needs a newer macOS, it leaves your current app in place.

Install and update replace only the app bundle. Your VMs (disks, UEFI
variables and vTPM state, by default under
`~/Library/Application Support/BridgeVM/vms` or in the storage folder you
chose), their shared folders and app settings are preserved.

Useful options (forwarded through the one-liner with `bash -s --`):

```text
--version <tag>   install an exact release carrying the required contract
--latest          latest verified General Preview (default)
--dry-run         verify the download without replacing an installed app
--dest <dir>      install in an existing writable folder (default: /Applications)
--keep-backup     keep the previous app as a .backup bundle
--launch          open the app after installing
--verbose         print each verification step
```

If `/Applications` is not writable the installer stops with a clear permission
error instead of failing halfway; it never invokes `sudo` on your behalf. Either
fix the permission or install to a writable `--dest`.

### What verification does and does not guarantee

These checks verify that the app matches the GitHub release, not who built it.
The terminal download normally has no quarantine attribute; a browser download
usually does. Neither has a Developer ID signature.

## DMG from the Releases page

Download `BridgeVM-v0.1.2.dmg` and `SHA256SUMS` from the
[General Preview release](https://github.com/Ketchio-dev/bridgevm/releases/tag/v0.1.2).
In the download folder, run:

```sh
shasum -a 256 BridgeVM-v0.1.2.dmg
```

Compare the result with the DMG’s entry in `SHA256SUMS`. If it matches, open
that DMG and drag BridgeVM into Applications.

Open the installed copy of BridgeVM, not the one on the DMG. If macOS blocks
first launch with “Apple could not verify…”, follow these steps:

1. Dismiss the alert.
2. System Settings → Privacy & Security → scroll to the Security section.
3. Next to the message about BridgeVM, click **Open Anyway** and confirm.

macOS may ask again after an update. If the terminal installer reported
**Installed** but couldn’t open BridgeVM, the app is already in place. Use the
printed `open` command to try again instead of reinstalling.

## What you need after installing

Bring a licensed [Windows 11 Arm64 ISO from Microsoft](https://www.microsoft.com/en-us/software-download/windows11arm64)
(not x64), or a disk with Windows 11 Arm already installed. Before importing,
shut down the source VM. If you use BitLocker, have your recovery key ready.
A matching 64 MiB UEFI variables file keeps boot settings, not the TPM.

**Downloaded v0.1.2:**

- **Install Windows** → **Choose ISO…** → **Download Drivers** → **Create**.
  Then choose **Start Installation** in the library. When it finishes, choose
  **Start** and complete setup in Windows. There is no edition picker.
- **Import an existing disk** → choose a RAW, QCOW2, fixed-size VHD or VHDX disk
  → **Import** → **Start**. The disk needs VirtIO Serial for Guest Tools and
  NetKVM for networking. The v0.1.2 Guest Tools drive does not supply these drivers.
- If the library already has VMs, choose **New VM** → **Install from ISO** or
  **Import an installed disk**. In this form both paths use **Create**.
- Before the first **Start**, check **Settings › Sharing**. Clipboard sharing and a
  [writable Mac folder](#shared-folder-and-dropped-files) are on by default.
- If offered **Install Guest Tools**, choose it, shut down and start the VM again, then run
  **install.cmd** from the **BVTOOLS** drive. [Install the display driver](#display-drivers-after-setup)
  separately to make the desktop follow the window.
- On macOS 27, v0.1.2 can fail while preparing the installer disk. Import an
  installed disk instead or use a [source build](#build-the-current-source),
  which includes the fix.

**The following walkthrough is for current source builds.** Linux, App Windows,
a second display, Capture Mouse, Suspend, live snapshots, data disks, disc images,
discarding changes, Parallels import, dragging files out and **Open Windows files
on Mac** are not in v0.1.2.

### Install Windows from an ISO

**Current source build** (for the download, use the [v0.1.2 steps](#what-you-need-after-installing)):

1. Drop the ISO on either Windows card, or open **Install Windows** and click **Choose or Drop File…**.
   If you already selected it under **Import a Disk** or **Linux**, choose
   **Use This ISO for Windows** when prompted. After reconnecting an unavailable
   drive, choose **Retry ISO Check** to check the same file again.
   If **Edition** appears, choose the edition you have a license for. Otherwise
   BridgeVM installs the first image.
2. Name the VM. Under **Advanced settings**, adjust its location, memory, CPUs,
   disk size and networking. The default disk is 64 GiB. Memory defaults to 6 GiB,
   or 4 GiB on an 8 GiB Mac. If the form warns about free space, allow about
   20 GB on the VM drive and on your Mac’s startup disk for setup. This is an
   estimate, not the virtual disk size. You can still choose **Create**.
3. Choose **Create**. BridgeVM checks the ISO and drivers, downloads missing
   drivers, copies the ISO and starts installation. The sheet shows download
   and copy progress separately. An APFS clone can finish without a progress
   percentage. Keep the Mac awake and its lid open. **Settings › All VMs ›
   Keep Mac awake while a VM is running or installing** prevents idle sleep
   by default, not sleep you request yourself.
4. When installation finishes, choose **Start**. Complete setup in the VM
   window. Guest Tools install when you first sign in. Once connected,
   [install the display driver](#display-drivers-after-setup) to resize the desktop.

**No connection?** The first setup needs internet access on your Mac to download
Red Hat's Microsoft-signed virtio-win drivers (about 95 MB). BridgeVM checks the
archive size and SHA-256 and caches it under
`~/Library/Application Support/BridgeVM/driver-payloads`. Retry when connected,
or open **Use drivers you already have**. Choose a folder with signed ARM64
storage, serial and network drivers and a separate [manifest](../scripts/win-assets/windows-guest-payload-v1.example.tsv)
listing every file and its SHA-256.

**Which edition did I choose?** During setup, select the VM in the library and
check **Installation settings**, or run `bridgevm app install-status VM_ID`. The image number
identifies the choice even when two editions have the same name. If the name
wasn’t saved, only the number appears.

**ISO changed?** Wait for the download to finish, choose the ISO again and
check the edition before choosing **Create**. Replacing the file while BridgeVM
prepares drivers or copies the installer can mean the image number now refers
to a different edition.

**Interrupted setup?** Quitting during installation cancels it unless BridgeVM
is already saving the VM. If the library says **Windows is installed**, choose
**Finish Saving** to finish saving the VM without reinstalling Windows. Otherwise,
choose **Start Installation** or **Try Again**. After a full-drive error, free about 20 GB on
the VM drive and the Mac's own disk first. For a Finder-locked ISO or one on
another drive, allow the ISO’s size plus 1 GiB free on the VM drive for the copy.

If Windows is installed but BridgeVM couldn’t confirm the save, keep the drive
connected and refresh the library. Check **Library warnings** before starting
the VM. Don’t run Setup again if the VM is already listed as installed.

If BridgeVM says the Windows ISO is already open, eject the installer image in
Finder, then choose **Try Again**. If the image isn’t listed, save your work and
restart the Mac before retrying. You don’t need to download another ISO.

If the entire VM folder is missing, reconnect its drive or put the folder back
at the location shown, then choose **Check Again**. If BridgeVM says the setup
drivers are missing or unusable, choose **New VM…** on that VM’s setup screen
to reuse the ISO. The form keeps the CPU, memory and disk sizes that are still
available on this Mac. Check the storage location before choosing **Create**.
Keep the old VM until the new one has copied the ISO.

If only the ISO is missing, put a **copy of the original ISO** at `disks/installer.iso`
in the VM bundle, then choose **Try Again**. BridgeVM deletes that copy after
installation. For new VMs with a named edition, setup checks that the edition
is still at the same position on the ISO. Older VMs may have saved only the
position. Choose **New VM…** to use a different installer or edition. Replacing
an unreadable ISO keeps the disk size if it’s still offered. Choose the edition
again for the new ISO.

### Import an installed Windows disk

**Current source build** (for the download, use the [v0.1.2 steps](#what-you-need-after-installing)):

1. Shut down the source VM. Choose **Import a Disk** on the first screen or in
   **New VM**. Keep the suggested name or enter a different one.
2. Beside **Windows disk**, click **Choose or Drop File…** and select the
   Windows 11 Arm boot disk. If you have its matching 64 MiB UEFI variables file,
   open **Keep BitLocker and boot settings from the original VM** and select it
   under **UEFI variables file (optional)**. For a BridgeVM export, select or drop
   the **whole export folder** instead. BridgeVM checks the copied disk and boot settings
   against the manifest. The export does not include TPM state. Have your BitLocker
   recovery key ready if needed.
   To keep a BridgeVM TPM, select the original **TPM data folder**, its recovery
   package and a private text file containing the recovery code shown by
   **Advanced Controls › TPM and recovery › Export Package…**. The package stays
   valid across starts. After an import or **Reset TPM Identity…**, export a new
   package from that VM; the old one can’t restore its key.
   If you change the disk path, choose the matching boot and TPM files again.
   If BridgeVM reports that the UEFI variables changed during conversion, shut
   down the source VM and retry with the disk and variables from the same VM.
3. To keep the VM on another drive, open **Advanced settings** and choose a
   **Location**. Choose **Create**. Select the saved VM in the library and choose **Start** to
   boot it.
   Large RAW copies between drives show an estimate of how much data has
   been copied. Empty space that BridgeVM can skip doesn’t count towards
   the total. If BridgeVM checks the disk afterwards, the check has its own
   percentage. You can cancel either step before the VM is saved.
4. After the first start, choose **Install Guest Tools** when BridgeVM offers
   it. Shut down Windows and start it again, then run **install.cmd** from the
   **BVTOOLS** drive in Windows and approve the administrator prompt. This installs the
   signed VirtIO serial and network drivers. Networking, clipboard sharing and the shared
   folder follow the settings you chose for the VM.

Until then Windows has no network, unless it already has the Red Hat NetKVM
driver. The first time, **Install Guest Tools** downloads the drivers to your Mac
(about 95 MB), as creating a new VM does.

BridgeVM makes a RAW copy in the chosen location and leaves the source unchanged.
For disks that depend on a parent or backing file, export a standalone copy of
the state you want, not just the base disk. If the VM app encrypts the disk
image, export a decrypted copy from that app. This is separate from BitLocker.

Both builds accept RAW, QCOW2, fixed-size VHD and VHDX. VHDX needs 512-byte
logical sectors and no pending changes. Current source builds also read dynamic
VHD, VirtualBox VDI 1.1 (fixed or dynamic, 512-byte sectors and 1, 2, 4, 8 or
16 MiB blocks), the VMware format below and [Parallels disks](#parallels-disks).

For VMware disks, choose a single growable VMDK up to 2 TiB (version 1
`monolithicSparse` with standard 64 KiB grains and redundant tables).
For split, linked or compressed disks, export a standalone RAW copy instead.
Do not select a descriptor, an individual extent or a snapshot file.

Compressed QCOW2 is supported with QEMU's default deflate compression. For
zstd-compressed QCOW2, import a RAW copy instead. Export a RAW copy from the
original VM app, or use `qemu-img` with a new output filename. If you don’t have
`qemu-img`, install it with `brew install qemu`.

```sh
qemu-img convert -O raw "Windows.qcow2" "Windows.raw"
```

Choose `Windows.raw` in the import form.

#### Parallels disks

Shut down Windows in Parallels Desktop first; do not suspend it. Drop the Windows
`.hdd` on the disk field. If the VM has only one disk, you can drop its `.pvm`
instead. In the file chooser, you can also open the `.pvm` and the Windows `.hdd`
and choose any `.hds` inside. BridgeVM reads the whole disk, including split disks,
and imports its current state, not the snapshot history.
Encrypted disks and disks that keep data outside their own folder are refused.

BridgeVM has been checked against disks made by Parallels Desktop, but no Windows
installation from Parallels has been started in BridgeVM yet.

### Install or import Linux (experimental)

Choose **Linux (Experimental)** on the first screen or in **New VM**, and one of:

- An installer ISO for ARM64 (aarch64) Linux. You can also use
  [`create-linux` from the CLI](cli.md#create-a-linux-vm-experimental). BridgeVM creates an empty disk of
  the size you choose. Click **Create**, then **Start** in the library to run
  the installer. Leave **Discard changes at shutdown** off during installation
  or shutting down to remove the ISO will also discard Linux. Once installed,
  Linux boots from its disk even with the ISO attached. To detach the ISO,
  shut down the VM and choose **Remove** beside **Installer ISO** in
  **Settings › Disk**. BridgeVM reads the ISO where you keep it, so leave it there
  until Linux is installed.
- A RAW, QCOW2, VDI, VHD or single-file growable VMDK disk with ARM64 Linux that
  starts with UEFI. Shut down the source VM first. If the disk needs a saved boot
  entry, choose its matching 64 MiB **UEFI variables file** before **Create**.
  For a BridgeVM export, choose or drop the whole export folder instead. BridgeVM
  verifies the copied disk and boot settings against the manifest.
  Choose **Create** to copy the disk, then **Start**. You can also
  [import a Linux disk from the CLI](cli.md#import-an-installed-linux-disk-experimental).
  You need an account on that disk already: a cloud image without a configured
  login has none.

With the VM shut down, choose **Settings › Display › Startup resolution** to
set the firmware resolution. **Automatic** keeps the firmware’s current setting.
The Linux desktop chooses its own resolution after startup.

The VM has a display, keyboard, mouse, sound output, NAT networking with port
forwards, pause, suspend and snapshots. Linux needs its virtio GPU,
virtio network, NVMe, USB and Intel HDA (`snd-hda-intel`) drivers; some cloud
images leave the sound driver out. **Shut Down** and **Restart** press the virtual
power button, so a desktop may ask first. For **Restart**, Linux must shut down
within three minutes of the press to restart automatically. A later shutdown
can discard even saved files with **Discard changes at shutdown** on. If Linux
sleeps or ignores the press, wake it and choose Restart inside Linux instead.
Save your work before choosing **Shut Down Again**: if `qemu-guest-agent` is
running, it may shut down Linux without asking.

You can change port forwards in **Settings › Network** while Linux runs, with nothing
to install in Linux. For example, `2222:22` lets `ssh -p 2222 user@127.0.0.1` on your
Mac reach an SSH server in Linux. The change applies at once, stays through a restart
of Linux and is saved when the VM stops.

If another app or VM is using a forward's Mac port, in a Windows or Linux VM, BridgeVM
says so and opens the forward within several seconds of the port becoming free.

After a suspend, a snapshot of the running VM, a pause or your Mac's sleep, the clock in
Linux may be behind. With the `qemu-guest-agent` package in Linux, BridgeVM sets it;
Ubuntu Desktop doesn't install that package by default. Without it, restart Linux. Keep an
attached installer ISO where it is while the VM is suspended.

#### Run KVM inside Linux (experimental)

On a supported Mac, shut down the Linux VM, open **Settings › Hardware** and
turn on **Enable nested virtualization (experimental)**. Start Linux and check
for `/dev/kvm`. Your Linux kernel must support Arm KVM. If the Mac cannot
provide it, BridgeVM starts the VM without KVM and shows a notice.

You can pause and resume the VM with this option on. Shut Linux down to take
a snapshot. To use Suspend or take a snapshot while Linux runs, turn the
option off before starting the VM. This setting is off by default and applies
only to Linux.

#### Graphics and files

In a [development build with the 3D stack](#build-and-package-the-app),
**Settings › Display › Use 3D graphics (experimental)** gives Vulkan apps in Linux
your Mac's GPU, from the next start. Linux needs Mesa's Vulkan drivers
(`mesa-vulkan-drivers`) and no driver from BridgeVM. OpenGL apps and the desktop may
draw incorrectly, and Suspend and snapshots of the running VM need it off.

With `qemu-guest-agent` you can also drop files and folders, up to 4 GB at a time, on
the VM window. They go to the desktop or home folder of the user signed in at the
screen. If Linux doesn't allow that (its SELinux rules may not), they go to a new
folder in `/var/tmp/bridgevm` that only this user can open, or only root if nobody is
signed in. Choose **Copy Path** in the notice to put the Linux folder path on
your Mac’s clipboard. Nothing in Linux is replaced.

Copied text goes both ways between your Mac and a Linux desktop that has
`spice-vdagent`, which Fedora Workstation and Ubuntu Desktop install by default. Turn
off **Share clipboard** in the VM's settings to stop it. Images and files are not copied.
The limit in either direction is 8 MiB of UTF-8 text per copy. If you see a size
warning, copy smaller sections. The previous clipboard contents may still be there.

To share a Mac folder, shut Linux down and turn on **Share a folder** in the VM's
settings. From the next start a Linux with systemd 254 or later, such as current Fedora
and Ubuntu, has it at `/media/Mac`. Linux can read and copy the files there but not
change them, and links in the folder that lead out of it don't reach your Mac. A file
that is open in Linux stays readable while the VM runs if you move or delete it on
the Mac. After resuming or restoring a live snapshot, close and reopen any shared
files that changed on the Mac. If the folder is on an external drive, shut the VM
down before you eject the drive. If the folder goes missing, reconnect the drive
or restore the folder to its original location, then reopen `/media/Mac` in Linux.
If the folder was unavailable when you resumed the VM or restored a live snapshot,
close and reopen the shared files you had open, even if they haven’t changed.
With **Share a folder** on, some Linux kernels (including Fedora 45’s) can’t put
the VM to sleep. Use [**Suspend** in BridgeVM](#suspend) instead.

Linux VMs have no BridgeVM Guest Tools or virtual TPM. For automated text input,
select the US keyboard layout in Linux.

### Send a key to the VM

With the display in front, choose **Virtual Machine › Send Key**. You can send
Insert, Print Screen, Page Up, Page Down or F1–F12 without changing the Mac’s
keyboard settings. In Windows, use **Ctrl+Shift+Esc** for Task Manager or
**Windows+E** for File Explorer. **Print Screen** sends a key to the guest;
use **Save Screenshot…** to save an image on your Mac instead.

With **Mac shortcuts** on, ⌘⇧Z redoes in Windows by sending Ctrl+Y. With current
Guest Tools, pinch on the trackpad to zoom in Windows apps that zoom with Ctrl+scroll.
If macOS sends a page swipe, BridgeVM sends Back or Forward to Windows apps that
support those mouse buttons. Horizontal scrolling still scrolls the document.

In Windows, click where you want to type, then choose **Virtual Machine ›
Send Text…** in the Mac menu bar. Type or paste a draft. Press Return for a
new line, then **⌘Return** or **Send** to send it to the active Windows
field. This can replace the Windows clipboard even if sharing is off.
Wait for the text to appear before switching windows. In current source
builds, App Windows checks the foreground window again before sending a
delayed clipboard paste. If Windows has brought another app forward, the
paste and keys waiting behind it are canceled. Unconfirmed text still underlined
in the previous app is discarded. Check Windows before sending a draft again.

**Close** keeps unsent text in memory for that VM. You can also edit the
same draft under **Advanced Controls › Windows keyboard** in the library.
In that single-line field, Return sends the text.

### Save a screenshot

Bring a running Windows or Linux display to the front and choose **Virtual Machine ›
Save Screenshot…**. Pick a location on your Mac for the PNG. The picture shows
that display at guest resolution when you chose the command, even while paused.
It doesn’t include Mac window borders or alerts. No Guest Tools or library
previews are needed. Leave App Windows first. Not available with 3D graphics.

### Find a VM

Press **Command-F** in the library and type part of a VM’s name or ID,
or look for **Windows** or **Linux** even after renaming the VM. Use ↑ or ↓
to highlight a match, then press **Return** to show its details without starting it.
If there’s only one match, press **Return** directly. **Escape** clears the search.

### Pin a VM

In the library, open a VM’s actions menu and choose **Pin to Top**. Pinned VMs
appear first, including in search results. Choose **Unpin** to return a VM to
its usual place. Pinning doesn’t change which VMs start when BridgeVM opens.

While BridgeVM is open, Control-click its Dock icon. Choose **Start** or
**Resume** beside a pinned VM’s name, or **Open Display** if it’s running.
This works for Windows and Linux, even with the library window closed.

With a VM selected, press **Command-K** to pin, unpin or **Show in Finder**.
To go straight to a section of that VM’s settings, type its name, such as
**Snapshots** or **Sharing**, and choose **Settings › Snapshots** or
**Settings › Sharing**. Opening settings doesn’t start the VM.

### Mac resource use

In current source builds, select a running or paused VM in the library
and expand **Mac resource use**. It shows the VM engine’s CPU usage and
memory footprint on the Mac. One fully used Mac core counts as 100%, so
you can see more than 100%. The figures update about every two seconds
while the section is open.

**Pause** keeps the VM in memory. To free that memory while keeping
your open apps, use [Suspend](#suspend) when available.

### Library previews

With the VM stopped, open **Settings › General** and turn on **Show screen in
library**. The library shows a small picture of the main display and updates it
while the VM runs. Only runs started by the app with the VM’s registered disk
and boot settings update the preview. This is off by default and unavailable with 3D graphics.

The picture may contain private information. At shutdown or suspend, BridgeVM
keeps the last nonblank preview as a JPEG beside `vm.json` on your Mac.
Turn the setting off to delete it. With **Discard changes at shutdown**, the
library only shows a live preview on a fresh start. It doesn’t save a picture
from that run or display a resumed temporary disk. A duplicate starts with previews off.

### Disc images

While Windows runs, choose **Insert Disc Image…** in the VM's menu in the
library or in the **Virtual Machine** menu and pick an ISO file. Guest Tools
mounts it as a DVD drive and BridgeVM shows its letter. Without Guest Tools,
open `disc.iso` on the BVDISC drive that appears. **Eject Disc Image** takes it
out. The image is read in place and never changed; keep its drive connected
while it is in. It stays in through a Windows restart and a suspend, and the
drive is empty after Windows shuts down.

In Linux (experimental), **Insert Disc Image…** adds a read-only exFAT volume
called **BVDISC**. Open `disc.iso` there with your Linux disk image tool. This
doesn’t change the bootable installer ISO in **Settings › Disk**. Unmount the
image and volume in Linux before choosing **Eject Disc Image**.

### Snapshots

With **Discard changes at shutdown** on, copy important files outside the VM before
shutting down. A snapshot taken after shutdown won’t include the discarded changes.

In **Settings › Snapshots**, give the snapshot an optional name and choose
**Create Snapshot**. With the VM shut down, this saves the system disk and UEFI
boot settings. While the VM runs, it also saves memory and open apps. The VM
pauses during the save, then continues while BridgeVM finishes the snapshot.

For a snapshot named by its date, bring the running VM’s display to the front
and choose **Virtual Machine › Take Snapshot**. You can rename the snapshot
later in **Settings › Snapshots**.

When BridgeVM checks a large system disk, the percentage shows how much
of the disk it has read. **Save Current and Restore** can check both
disks at once. Each contributes half the progress. BridgeVM finishes
saving the current disk and boot settings before switching to the restored pair.
The VM can keep running while BridgeVM checks a live snapshot. Wait for
**Snapshot created** before using the snapshot.
When creating a new VM from the snapshot, wait for the copy to appear
in your library. If you select another VM, the VM list still shows the
import stage. Choose **Show Import Status** to return to the details.

Live snapshots need APFS, 3D off, no data disks and no Guest Tools drive attached. Allow
up to the VM's memory size in extra space. The saved memory can contain private data.

To reuse a setup as a template, shut down the VM, make a snapshot and give
it a name. In **File › New VM…**, choose **From Snapshot…**, pick the source
VM and select the snapshot. BridgeVM keeps the name and location you entered
for the new VM. You can use the same snapshot again for more copies.

To open a past version without changing the original VM, choose **New VM…**
beside the snapshot in a current source build. Review the name and options,
then choose **Create**. BridgeVM checks and copies the system disk and boot
settings. The copy can run independently, even after you delete the snapshot.

The new VM boots from disk. It starts with networking, clipboard sharing
and folder sharing off by default. You can turn on networking under
**Advanced settings**. Open apps, data disks and the original TPM aren’t
part of the snapshot copy. If Windows uses BitLocker, have the recovery
key ready.

Before a live snapshot, BridgeVM asks a connected guest to write cached
data to disk. The snapshot can still finish without a reply. A disk copy
or export from a running VM can miss recent writes and may trigger disk
checks at startup. For a clean copy, shut down the VM before taking the
snapshot. To recover open apps, use **Restore…** on the original VM.

Shut down the VM to **Restore…**. This returns the system disk to its size and
contents at the snapshot, undoing any later expansion. It doesn’t restore shared
files or data disks. **Before** restoring a live snapshot, check that the hardware
settings match the saved session. It can’t resume with added data disks attached.
To keep a way back, choose **Save Current and Restore** in the restore dialog.
BridgeVM saves the current system disk and boot settings as **Before restore**
before it restores the selected snapshot. This takes extra space and doesn’t
back up data disks or TPM state. If the save fails, the restore won’t start.
**Restore** alone skips this extra copy.

Use the BridgeVM version that made the live snapshot. The v0.1.2 download can
restore a disk and boot settings, but not a saved session. In current source builds,
choose **Resume** after a live restore. If BridgeVM says it restored the disk but
not the open apps, the disk has already changed. **Start** boots from that disk
without the saved session. Don’t repeat the restore unless you intend to replace
the disk again.

Before restoring, check the CPU count and memory shown with a live snapshot.
If they differ, shut down the VM. In current source builds, click **Use**
beside the saved values to apply them to the VM. This leaves its disk alone.
You can also set the values in **Settings › Hardware**. Older or damaged
memory files may lack these details. Other devices must also match to resume.

If the CPU count or memory changed, note the saved values in the refusal message.
Hardware settings are locked while suspended. First check **Settings → Snapshots**
for the original snapshot marked **Windows running** or **Linux running**.
Keep it. The label indicates a saved memory file, not a guarantee it will resume.
Only if you still have that snapshot on APFS and this Mac supports the saved values,
[discard the active suspended state](#suspend),
set the original values in **Settings**, then restore that same snapshot again **before**
starting. Restoring replaces the system disk again. Discarding loses open work
but doesn’t delete the named snapshot. Without a separate snapshot, you can’t
get that work back. You can rename, verify, export or delete snapshots while the VM runs.
Use **Search snapshots** to find one by name or by part of its ID from `snapshot-list`.

Choose **Verify** next to a snapshot to check its saved system disk and boot
settings against the manifest before restoring. This reads the entire copy
and can take several minutes. **Cancel Check** stops the check without changing
the snapshot. For live snapshots made with this build, BridgeVM also checks
saved memory and device state for damage. The result says if the copy has no
saved session or if memory couldn’t be checked. Older sessions may lack
checksums. The check excludes TPM state and doesn’t confirm the VM will boot.

**Restore** and **Save Current and Restore** also check the saved session
before replacing your disk. If they detect damage, your current disk and boot
settings stay in place. To recover files from the saved disk, use **New VM…**
to open a separate copy without the saved session.

To back up the current system disk and boot settings without creating a local
snapshot, shut down the VM and choose **Settings › Snapshots › Export Current
Disk…**. Choose a destination outside the VM. Each export creates a new folder;
select that whole folder to import it as a new VM. Data disks, memory, TPM state
and shared folders aren’t included. Keep your BitLocker recovery key if needed.

Choose **Export…** next to a snapshot and select a folder outside all VM folders
and library entries so deleting a VM won’t delete your backup. BridgeVM
creates a new folder there with the saved system disk, UEFI variables and manifest.
It checks the copy against the saved manifest and leaves earlier exports alone.
**Cancel Export** stops the copy. This is not a complete VM backup: it excludes
memory, TPM state, data disks and shared folders. Keep your BitLocker recovery key
if the disk is encrypted.

### Close a VM window and come back later

To leave a download or build running, choose **Keep Running in the Background**
when you close the VM window. Leave BridgeVM open. To return to the same
desktop, choose **Open Display** in the library or use the Dock menu for
a [pinned VM](#pin-a-vm).

**Remember my choice** applies to all VMs. To get the question back,
go to **Settings › All VMs › When the VM window closes** and select
**Ask Each Time**. If a VM discards changes at shutdown, BridgeVM
asks again before applying a remembered **Shut Down** choice.

### Pause on minimize

In current source builds, **Settings › All VMs › Pause when the VM window is
minimized** pauses a running VM when you minimize its window to the Dock.
Restore the window to resume.

In the same section, **Pause after 5 minutes out of view** waits until the
whole window has been hidden or covered for five minutes. Bring any part back
into view to resume. An active macOS window-sharing session keeps the window
in view for this setting. If both options are on, minimizing pauses immediately.

Both options are off by default. Leave them off if downloads or other work
should continue in the background. Pausing keeps the VM in memory.

This applies to single-display VMs started by the app, outside App Windows.
It doesn’t change what happens when you close a window. A VM you paused
manually stays paused, as does one paused because its drive filled up.

### Pause or resume from the Dock

With the VM display open, Control-click BridgeVM in the Dock and choose **Pause**
or **Resume**. If several VM displays are open, use the action under the VM’s name.
Pausing keeps the VM in memory. It doesn’t shut down the guest or bring its window
to the front.

### Suspend

**Pause** keeps the VM in Mac memory. **Suspend** in the VM's library menu or
**Virtual Machine** menu saves the session to disk and frees that memory. Choose
**Resume** to continue. Keep attached images in place. Suspend needs 3D off and
the Guest Tools drive detached.

In current source builds, if a Finder copy is still pending, BridgeVM warns
you before suspending. Wait for the copy to finish, or choose **Suspend**
again to stop it. A folder in Windows may then contain only some of its files.
Check what arrived before copying again. **Suspend and Quit** checks all
running VMs for pending copies before it starts saving any of them.

The display and library show how much of the VM’s memory has been saved.
**Finishing the save…** means BridgeVM is still writing to disk. Keep the
drive connected until the library shows **Suspended** or the app quits.

BridgeVM compresses the memory saved by Suspend and live snapshots. How much
space you save depends on what’s in memory. Keep at least the VM’s memory size
free on the drive, plus room for any disk copies a snapshot needs.

On resume, BridgeVM checks saved memory and device data for damage in new
saves. If the check fails, the VM stays suspended. Restore the whole VM
from a backup if you have one. **Discard Suspended State** loses open work
and leaves the guest disk as after a power loss. Earlier saves can still
resume, but lack these checks.

To keep your place when you quit BridgeVM, press **Command-Q** and choose
**Suspend and Quit**. This is available when every running VM can suspend and
no Windows installation is in progress. BridgeVM waits for the saves to finish.
If a save fails, the app stays open. VMs already saved remain suspended.
Choose **Resume** in the library to continue each session. Logging out of your
Mac or shutting it down still requests a guest shutdown.

If **BVTOOLS** is attached, use **Pause** to keep the session open instead. With
**Discard changes at shutdown** on, copy important files outside the VM before
shutting down, then turn that setting off and start Windows. Install Guest Tools
on the permanent disk, shut down Windows and start the VM again to detach the
drive. Restarting inside Windows keeps the drive attached.

If Linux was suspended while its installer ISO was unavailable, reconnecting the
ISO can change the devices Linux sees. If BridgeVM reports this mismatch, keep
the drives connected and temporarily rename only the ISO in Finder. Choose
**Resume**, then restore the filename after Linux shuts down.

Resume and shut down before changing hardware, creating or restoring snapshots,
duplicating, moving or expanding the disk, or updating BridgeVM. **Discard
Suspended State…** loses unsaved work; the next start is like one after a power loss.
With **Discard changes at shutdown** on, you also lose any changes on the temporary
system disk, including saved files. If you can resume, copy important files
outside the VM first.

### Discard changes at shutdown

With the VM shut down, turn on **Discard changes at shutdown** in the VM's
**Settings** under **Disk**. The VM runs on a copy of its system disk.
BridgeVM deletes that copy at shutdown, including saved files and updates.
Restarting from inside the guest or suspending the VM keeps the changes. Shared folders,
data disks and the TPM aren't rolled back. The VM must be on APFS. The copy uses
Mac storage only for what the VM changes. A duplicate keeps this setting.

Leave this setting off for OS installations, Windows updates, Guest Tools and display drivers you
want to keep. If it’s already on, copy important files outside the VM **before**
shutting down to turn it off. Turning it off won’t recover discarded changes.

If you’ve set VM windows to **Shut Down** when closed, BridgeVM still asks before
shutting down a VM that discards changes. Choose **Suspend** to keep your work
without leaving the VM running.

### Duplicate a VM

Shut down the VM and choose **Duplicate…** in its library menu. Give the copy a
name. Current source builds let you choose **Location › Choose Folder…** to put
its files directly on another drive. The default is the VM library. Choose a
folder outside other VMs and keep the drive connected until the copy finishes.
To stop a long copy, select the original VM and choose **Cancel Duplicate**
while the files are being copied. Wait for the cancellation to finish before
disconnecting the drive. Once BridgeVM starts registering the copy it’s too
late to cancel.

If the app quits during a duplicate to another folder, reconnect the drive and
open **Library warnings**. **Show in Finder** selects the unfinished copy when
BridgeVM can identify its folder. Otherwise, check the location you chose.
Keep the files until you’ve verified the original VM and the folder contents.

The duplicate gets its own disks and boot settings. By default it also gets copies
of the snapshots. In a Windows duplicate, restoring a live snapshot restores the
system disk and boot settings, but not open apps. The original keeps its saved
session. If you moved the snapshots folder and left a symbolic link, put the
folder itself back at `metadata/snapshots` inside the VM before duplicating it.
Turn off **Include snapshots** to leave the snapshot history
and its saved memory on the original VM. The copy still uses the current system
disk, including changes since the last restore, and copies attached data disks.
It doesn’t inherit the shared Mac folder, port forwards or automatic startup.
For Windows, have your password and any BitLocker recovery key ready: the copy
has a different TPM identity. For Linux, the copied system has the same host
name, machine ID and SSH keys until you change them.

### Move a VM to another folder

Shut down the VM, Control-click it in the library and choose **Move to Another
Folder…**. Select the folder that should contain the VM. Keep both drives
connected until the move finishes. For a VM that discards changes at shutdown,
choose an APFS drive.

If a move is interrupted, reconnect both drives, press **Command-K** in the
library and choose **Refresh Library**. If BridgeVM says the VM is still in
its original folder, check that the destination is writable and try again.
Keep any unfinished copy until you’ve checked the VM. If BridgeVM can’t
confirm the move, keep both folders and compare them with a backup before
deleting anything.

### System disk space

Select a VM in the library. **System disk size** shows the virtual capacity, not
free space inside the guest. **Allocated on Mac** shows the blocks allocated to
that disk file only. APFS can share those blocks with copies or snapshots, so
this isn’t how much space deleting the VM would free. Choose **Refresh Library**
to update the figures.

In current source builds, choose **Settings › Disk › Reclaim Space** while
Windows is running and Guest Tools is connected. Windows tells BridgeVM which
parts of the system drive are unused. You can keep working while it checks.
The virtual capacity stays the same. This option is unavailable with
**Discard changes at shutdown**.

On APFS, the disk file may shrink a few seconds after Windows finishes.
Keep **Disk** open to see the change, or choose **Refresh Library** later.
Windows also returns unused space automatically, so there may be nothing
to reclaim.

The library lists the total capacity of configured data disks separately. If a disk
is missing, unusable or points to the same file as another disk, the library shows
its number instead of a partial total. This isn’t a list of live attachments.

### When saves reach the Mac disk

By default, BridgeVM keeps disk writes in order. When the VM asks to save
changes, it can continue while your Mac finishes writing them to disk.
If your Mac loses power, you could lose about the last second of saved
changes. A clean guest shutdown finishes writing them before the VM stops.

To wait for each save, shut down the VM and turn on **Settings › Disk ›
Wait until each save reaches your Mac’s disk**. Saving can take longer,
especially in apps that save many small files. This setting applies when
the guest asks to flush changes. It can’t protect edits an app hasn’t saved.

### Data disks

Shut down the VM, open **Settings › Disk**, enter a size beside **New data
disk** and click **Add Disk**.

- **Windows:** On APFS, Guest Tools can format a new, unwritten disk on the next
  start and BridgeVM shows its drive letter. On a drive without sparse files, or
  without Guest Tools, set up the new blank disk in Disk Management instead.
- **Linux (experimental):** The new disk is blank. After startup, identify it by
  size in your Linux disk utility, then partition and format it. Don't format
  the system disk.

A VM can have up to eight data disks. On APFS, they use storage as the guest
writes to them. On drives without sparse files, such as exFAT, the full size
is allocated immediately. Duplicating, moving or deleting a VM includes its data
disks. Restoring a snapshot leaves data disks as they are.

To back up a data disk, shut down the VM and choose **Export…** next to the disk.
Choose a folder outside the VM. BridgeVM saves a new, independent RAW file there,
without removing the original disk or replacing a previous export. This copies
only the selected data disk, not the system disk, boot settings or other drives.

To use a saved disk again, shut down the destination VM and choose **Import Data
Disk…** under **Settings › Disk**. Choose the standalone `.raw` file. BridgeVM
copies it into a new slot, leaving the backup and existing disks alone. It doesn’t
ask Windows to format the copy. Avoid attaching two copies of the same drive to
one VM: the guest may keep one offline because the disk IDs match.

**Remove…** lets you move the disk file to the Trash. If the file is missing
or in use, the VM starts without that disk and BridgeVM tells you. To keep a
missing disk, restore the file under its original name in the VM’s `disks`
folder. If you no longer need it, choose **Remove…** and then **Forget Missing
Disk**. This removes the entry from Settings without moving any files.

### Shared folder and dropped files

With the VM display active, choose **Virtual Machine › Shared Folder › Show in
Finder** to locate the shared Mac folder. For Windows with current Guest Tools,
choose **Open in Windows** in the same menu to open the other side in File
Explorer. If the folder hasn't appeared yet, wait for syncing to start and try
again. You can also use **Settings › Sharing › Show in Finder** with the VM off.

By default, a new Windows installation or disk import shares
`~/BridgeVM Shared Folders/<VM name>` as `C:\bridgevm-share` in Windows.
A folder left by an earlier VM can contain files. To start without sharing them,
turn off **Share a folder** in **New VM** before choosing **Create**. VMs
created by v0.1.0 use the folder named under
[Uninstall](#updating-rolling-back-uninstalling). To share another folder, shut
down Windows and change it in the VM's **Settings** under **Sharing**.

Use **Direction** in **New VM** or **Settings › Sharing** to choose how files move.

- **Both ways** is the default. Windows can replace or delete Mac files. Changing
  the Mac folder or switching back to this mode copies existing Windows files
  into it. Choose a new Windows folder too if you want to keep them apart.
  Deleting a file in Windows moves the Mac copy to the Trash. On a drive without
  a Trash, such as some network drives, BridgeVM deletes the file.
- **Mac to Windows only** copies new and changed Mac files into Windows. You
  can edit your Windows copies. Those edits stay in Windows, and deleting a
  file on either side leaves the other copy in place. A copy deleted in Windows
  can return after a restart or another Mac edit. If a Mac update would replace
  a Windows edit, current Guest Tools keep the edit beside it as **(Windows
  copy)**. Copying waits for Guest Tools that support this. Older versions of
  BridgeVM see sharing as off for this setting.

For two-way sharing, if both sides changed a file while disconnected, check
both folders for the Windows copy. It may still be syncing. BridgeVM shows
up to three recent copy names for the current run.

**Additional Mac folders** are available in current source builds. Shut down
Windows, enable **Share a folder** in **Settings › Sharing** and choose
**Add Folder…**. Pick a separate folder. It can’t contain another shared
folder or sit inside one. The extra folders always copy **Mac to Windows
only**, even if the first folder syncs both ways.

Settings shows the destination of each copy under `C:\BridgeVM Copies`.
Two folders named `Projects`, for example, appear as `Projects` and
`Projects (2)`. Start Windows and let Guest Tools update. Choose **Virtual
Machine › Shared Folders**, then the folder name, to open it in Finder or
File Explorer. The first folder’s commands are at the top of that menu.

While Windows runs, expand **Recent folder copies** in **Settings › Sharing**.
It shows up to five completed transfers in recent activity, newest first,
with their direction and size. Copies to additional folders include the
Windows destination. Older transfers drop off as the VM logs more activity.

To stop copying one folder, click its minus button in **Settings › Sharing**.
Turning off **Share a folder** clears all the folder selections for this VM.
Both actions leave existing files in place. If **Discard changes at shutdown**
is on, save important Windows edits outside the VM before shutdown.

To copy without dragging, choose **Virtual Machine › Copy Files to VM…** in a
running VM’s display. Select files or folders on your Mac and choose **Copy**.
BridgeVM uses the same transfer as a drop, without opening the copies. Windows
needs Guest Tools; Linux needs `qemu-guest-agent`, and BridgeVM tells you if it
isn’t answering. Check the VM window for progress and the destination. You don’t need to share a folder.

Files you drop on the VM window are copied into Windows: on a folder window they move into
that folder, apps that accept drops can open them, and anywhere else they stay
on the Windows desktop. If the copy succeeds but Guest Tools can’t deliver the
items to a window, BridgeVM tells you. Drag the copies from the Windows desktop
instead of copying them again from Finder.

When a dropped folder contains the BridgeVM library or one of its registered
VM folders, BridgeVM skips that folder and copies the other items. This applies
to drops on Windows and Linux and to **Open With › BridgeVM**. Check the files
you select directly inside a VM folder before sending them.

### Open a Mac file in Windows

In Finder, choose **Open With › BridgeVM** or drop files on BridgeVM’s
Dock icon. With Guest Tools connected, BridgeVM copies the files to the
Windows desktop and opens the copies in their default Windows apps.
Changes to the copies stay in Windows. If Guest Tools needs an update
to open files, the transfer waits for the update.

If Windows is off, choose a VM and confirm **Start and Open**. This also
resumes a suspended VM. If several Windows VMs are running, the frontmost
Windows display gets the files. In a current source build, this includes a
second display or an individual window in App Windows. If no Windows VM has
a window open, BridgeVM asks which VM to use.

### Copy files from Windows

To copy files the other way, drag them from a Windows window or the Windows
desktop out of the VM window, hold them outside it for a moment until their
icons appear, and drop them in Finder or on an app that accepts files from Mail
or Photos. The originals stay in Windows. The first drag can take a second or
two longer. One drag carries up to 16 GB and 4,096 files and folders.

To copy a single file without dragging, choose **Virtual Machine › Copy File
from Windows…** with Guest Tools connected. Enter a full path like
`C:\Users\Alex\Documents\Report.pdf`. With clipboard sharing on, you can paste
the result of **Copy as path** in File Explorer, including the quotes. BridgeVM
saves a new copy in Downloads on your Mac without opening it. This works even
with **Open Windows files on Mac** turned off.

If Guest Tools restarts during the transfer, wait for it to reconnect and try
again. On drives such as exFAT, a file can appear in Finder before the copy
finishes. Wait for the transfer to finish before opening it or disconnecting
the drive.

### Disconnect the network temporarily

With networking enabled, open **Settings › Network** while the VM is running.
Choose **Disconnect** next to **Network cable** to interrupt the VM’s network
connections and port forwards. Choose **Reconnect** to use the adapter again.
This doesn’t turn off shared folders, clipboard sharing or Guest Tools.

This choice isn’t saved. To keep networking off across starts, shut down the VM
and turn off **Enable networking**.

### Clipboard, printing and sound

**Share clipboard** is on by default for new VMs. You can turn it off in **New VM**
before choosing **Create**, or later in **Settings › Sharing**. **Print to Mac** is on by
default for Windows. Turning clipboard sharing back on can send your Mac’s current
clipboard to Windows. Printing to **Mac (BridgeVM)** in Windows opens the Mac
print dialog. Turn **Print to Mac** off to remove that printer.

While Windows or Linux is running, use **Settings › Hardware › Playback volume**
to adjust just this VM’s sound on your Mac. The speaker button or **Virtual
Machine › Mute Sound** silences it. Choose **Unmute Sound** to return to the
selected level. These controls leave the guest’s volume, your Mac’s other apps
and the microphone unchanged. Each time you start or resume a saved VM, its
playback starts unmuted at 100%.

To record from your
Mac's default input, shut down the VM, enable **Use microphone** in **Settings ›
Hardware** and allow access in macOS. The VM starts even if permission is denied.

### Use your Mac camera

Camera sharing is experimental and off by default. The Windows camera
driver and the Mac video path have been tested with synthetic frames.
Physical cameras and calling apps haven’t been tested yet.

1. Shut down Windows. In **Settings › Hardware**, turn on **Add a USB camera
   to Windows**.
2. Start Windows and choose **Virtual Machine › Connect Mac Camera** in the
   VM window. Allow camera access if macOS asks.
3. In the Windows app, select the USB camera. It receives 640 × 480 video
   from the default Mac camera. The microphone has a separate setting.

While connected, any Windows app with access to the USB camera can ask
for video. BridgeVM opens the Mac camera on demand and releases it when
Windows stops reading. Switching windows leaves the camera connected.
Choose **Virtual Machine › Disconnect Mac Camera** to stop sharing.
Windows gets a black picture until you connect again. Pausing, suspending
or restarting the VM also disconnects the camera.

A live snapshot restores the USB devices it had when saved. If you changed
the camera setting since then, shut down Windows and start it again to
apply the new setting.

### Open Windows links on Mac

With Guest Tools running, turn on **Open Windows links on Mac** in the VM’s
settings. In Windows, go to **Settings > Apps > Default apps** and choose
**BridgeVM** as your browser. Web links then open in the Mac’s default browser.
To stop forwarding, turn the setting off. If Windows still lists BridgeVM as
its default, choose your Windows browser again under **Default apps**.

### Open Windows files on Mac

With Guest Tools running, turn on **Open Windows files on Mac** in the VM’s
settings. Then right-click a file in Windows, choose **Show more options** and
**Open on Mac**. A file in a two-way shared folder opens in place. Any other
file, including a Windows edit in a **Mac to Windows only** folder, is
copied to your Mac’s Downloads folder and the copy opens there, so changes you
make to it don’t go back to Windows. Documents, pictures, sound and video open
in the Mac’s default app; anything else, such as a script or an installer, is
only shown in Finder. Folders have no **Open on Mac**.

### Display drivers after setup

In source builds, turn off **Discard changes at shutdown** before installing or
removing a display driver. The driver’s **Restart Now** shuts down the VM and starts it again, so
changes on a temporary system disk would be lost.

The General Preview bundles no Windows driver and accepts no graphics-driver
package at creation; Windows is created with the standard display and 3D
acceleration off. Once Windows runs and BridgeVM is connected, open **Settings**
→ **Display** and choose **Install Display Driver**, or choose **Install Driver** in
the notice over the Windows display. Windows downloads the Microsoft-signed Red Hat
virtio-win display driver itself (about 95 MB). Close **Settings**, then choose
**Restart Now** in the notice, or shut down the VM and start it again. Restarting Windows inside
the VM is not enough: it cannot attach the new display. After that the display
follows the window size; without it the resolution is fixed per VM (1280x800 by
default).

With the display driver installed, BridgeVM also offers **Retina
resolution** under **Settings** → **Display**. It is experimental and off by
default: on a Retina display, Windows uses the window's native pixels with 200%
scaling, which uses more CPU.

### Picture in Picture

In current source builds, bring the VM window forward and choose
**View › Enter Picture in Picture**. The same display floats above ordinary
windows on your Mac. Move it by the title bar, drag a corner to resize it
or click inside to use the VM. The guest keeps its desktop resolution.

Click **Exit Picture in Picture** in the title bar or choose it from
**View** to restore the previous window size and position. Going full
screen or entering App Windows also ends Picture in Picture.

### Keep the guest resolution

In a running Windows or Linux VM, choose **View › Keep Guest Resolution**
to scale the picture as you resize the Mac window instead of asking the guest
to resize its desktop. Choose it again to request the current window size.
The guest can still change its own resolution. This option is for a single
2D virtio display. Restarting the guest, changing Retina resolution or
entering App Windows turns automatic resizing back on.

For a specific size in Windows, choose **View › Windows Resolution**
and a size such as **1920 × 1080**. This turns on **Keep Guest Resolution**
for the current session and leaves the startup resolution unchanged.
Choose **Fit to Window** in the same menu to size the desktop automatically
again. This needs Guest Tools and the 2D Windows display driver.

### Open a Windows app

With Guest Tools connected, choose **Virtual Machine › Windows Apps › All Apps…**
or **All Apps…** in BridgeVM’s Dock menu. Type part of an app name. Press Return
to open the only match, or use ↑ and ↓ to choose a result and press Return.
The app opens in Windows. Press Escape to close the list without opening an app.

Click the pin next to an app in **All Apps…** to put it at the top of
both menus. You can also select an app with the arrow keys and press ⌘P.
Repeat to unpin it. BridgeVM saves the names and IDs of apps you pin for
that VM on this Mac.

When the VM is off or suspended, Control-click it in the library and choose
**Start and Open App** or **Resume and Open App**, then choose a pinned app.
While BridgeVM is open, you can also Control-click its Dock icon and use
the VM’s **Start** or **Resume** submenu ending in **and Open App**.
This works even when all VM windows are closed.
If you leave Windows running in the background with its display closed,
choose **Open App in** followed by the VM’s name in the Dock menu.
In the library, Control-click a running VM and choose **Open App**.
BridgeVM waits for Windows to list the app before opening it. Click **Cancel**
in the VM window while you wait to leave Windows running without opening
the app. If you’ve removed the app in Windows, use **Unpin** in the same
library submenu to remove the shortcut.

To search pins across VMs, press **⌘K** in the library and type an app name.
The line below each match names the VM and says **Start**, **Resume** or **In**
for a running VM. Choose the result with the arrow keys and press Return.
Running Windows needs a connection to Guest Tools. Resume a paused VM first.

The menus show up to 40 apps. Pinned apps come first, then up to five
recently opened apps and an alphabetical selection. Recent apps reset
when Windows restarts. In the Dock menu, the first eight appear directly.
Choose **More Windows Apps** for the rest. **All Apps…** stays alphabetical.

### Switch to an open Windows window

Choose **Show Open Windows** in the **Virtual Machine** menu or the Dock menu.
Search by title or application.
Press **Return** to switch to the only match. For several matches, select one
with ↑ or ↓, then press **Return** or click **Bring to Front**.
This can also restore a minimized window. If Windows keeps another window in
front, check for a dialog and choose **Refresh**. Requires current Guest Tools.

### App Windows

This is experimental: it was tried on one Mac with a non-Retina display, at 100%
and 125% Windows scaling. While Windows runs with Guest Tools connected, choose
**Virtual Machine › Enter App Windows** (⌃⌘C) to show each open Windows app window
as its own Mac window, without the Windows desktop. Press ⌃⌘C again or choose
**Open Display** in the library to return to the desktop.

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

For Windows games that turn with the mouse, leave App Windows and choose
**View › Capture Mouse** (⌃⌘M) in the VM window. The Mac pointer disappears
and Windows gets relative movement. Press ⌃⌘M again or switch windows to
release the pointer and any held keys and buttons. W, A, S and D follow
their physical positions even when you switch Mac input sources.

This experimental feature requires current Guest Tools. We tested
aiming, firing, scrolling and releasing controls with simulated Mac
input in a small Windows game that reads raw mouse input. We haven’t
tested commercial games. Linux doesn’t support Capture Mouse.

### Use a gamepad

Gamepad support is experimental and off by default. Shut down Windows, open
the VM’s **Settings › Hardware**, and turn on **Use a gamepad in Windows**.
Connect a gamepad to your Mac, start Windows, click the VM display and
press a button. To check the controls, press **Windows-R** in Windows,
enter `joy.cpl` and choose **Properties** for the USB gamepad.

BridgeVM uses the current macOS controller if it supports the extended
gamepad profile. The sticks, triggers, direction pad
and buttons go to the focused VM. Switching windows or disconnecting the
controller releases the controls. Windows sees a generic USB gamepad.
Games that require XInput may not recognize it. Vibration isn’t supported.
In a small Windows test game, simulated stick and button presses hit
three targets. Switching windows or disconnecting the simulated controller
returned the controls to neutral. We haven’t tested physical controllers
or commercial games.

A live snapshot restores the USB devices it had when saved. If you changed
the gamepad setting since then, shut down Windows and start it again to
apply the current setting.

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

Before switching builds, resume suspended VMs with the app that saved them.
This build can read earlier uncompressed saves if the VM settings still match.
Older builds can’t resume a compressed session or restore a live snapshot made
with this build.
If **Discard changes at shutdown** is on, copy important files outside the VM
first. Then shut down the VMs, quit BridgeVM and back up the VMs you want to
keep. `--keep-backup` saves the old app, not your VMs.
If you installed outside `/Applications`, pass the same `--dest` folder whenever
updating or rolling back with the terminal installer. Otherwise it installs in
`/Applications` and leaves your custom copy in place. `--dest` selects the app
folder, not the VM library.

VMs with **Start this VM when BridgeVM opens** enabled can start as soon as the new app
opens. To review the library first, omit `--launch` and hold Option while
opening BridgeVM. Check the VM locations and reconnect external drives before
starting them.

- **Update a release**: run the installer again. To choose a published General
  Preview, use `--version <tag>`. The installer doesn’t accept GitHub prereleases.
  The previous app is preserved until the new one verifies in place. If you
  installed from the DMG, verify the new DMG and replace the app in the same
  folder. If macOS blocks the first launch again, repeat **Open Anyway** as above.
- **Try a [source build](#build-the-current-source) after v0.1.2**: open
  `target/BridgeVM.app` from the checkout. It does not replace the downloaded app.
  Both builds use the same default library. Select your existing VM rather than
  importing its disk again. For terminal commands, use
  [that build’s CLI](cli.md#installing-the-command).
- **Windows Guest Tools**: replacing the Mac app doesn’t update Windows files.
  When you start Windows with the new build, BridgeVM tries to update existing
  Guest Tools automatically. If it reports a failed update, quit and reopen
  BridgeVM to retry; restarting Windows alone doesn’t retry it.
  If the **BridgeVM Guest Agent** scheduled task is missing or the agent runs
  without administrator rights, BridgeVM skips the bundled Guest Tools version
  and won’t retry that version even after you reopen the app.
  If Guest Tools no longer connects after sign-in, select the VM in the library.
  Choose **Install Guest Tools** if offered and follow the instructions for **BVTOOLS**.
- **Report an update problem**: note the Mac app version in **About BridgeVM**. In a
  source build, open the Windows VM’s **Advanced Controls › Guest Tools activity**.
  Include the **Last reported Guest Tools ID** if shown, not the full log. The ID
  tells you what Windows reported, not whether the update succeeded. A missing
  ID alone doesn’t mean you need to reinstall Guest Tools.
- **Roll back the app only**: this does not roll back VM files, Guest Tools or
  settings. Run the installer with `--version <older-tag>`, or if you
  updated with `--keep-backup`, remove the new app and rename the
  `BridgeVM.app.backup-*` bundle back. Older builds may ignore newer settings.
  **Don’t start a suspended VM or one that relies on Discard changes at
  shutdown in v0.1.2.** It can boot from the permanent disk without resuming
  your work or discarding writes. Omit `--launch` and hold Option when opening
  the older app to prevent automatic starts.
- **Uninstall**: delete the copy of `BridgeVM.app` you want to remove
  (by default `/Applications/BridgeVM.app`). That removes the app only.
  Your VMs live under `~/Library/Application Support/BridgeVM/vms` (or
  the storage folder you chose); delete them only if you also want to destroy
  their disks and vTPM state. New Windows VMs use
  `~/BridgeVM Shared Folders/<VM name>` by default. VMs created by v0.1.0
  keep their saved path, normally `~/BridgeVM 공유/<VM name>`. Uninstalling
  preserves those folders and their files. vTPM keys stay in the Keychain
  (`com.bridgevm.vtpm-state-key.v1`).

## Known limits of ad-hoc signing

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

- Install the Homebrew build tools `meson`, `ninja`, `pkgconf` and `vulkan-headers`.
  Ensure the `python3` on your PATH can import PyYAML (`python3 -c 'import yaml'`).
- The [preview runtime script](../scripts/prepare-preview-runtime.sh) downloads
  checksum-pinned Apple silicon macOS 15 Homebrew bottles for libepoxy 1.5.10,
  libtpms 0.10.2 and OpenSSL 3.5.10. It extracts them into a **new** directory
  without installing or replacing system packages. Keep that directory in place
  for the renderer and packaging steps. On a repeat build, reuse the prepared
  directory and skip the preparation command, or choose a new directory to
  refresh the dependencies.

### Build and package the app

Run these in one shell. If you’re already at the root of a checkout, skip the
first two commands. The packager won’t overwrite `target/BridgeVM.app`. Before
rebuilding, [resume and shut down your VMs](#updating-rolling-back-uninstalling),
quit BridgeVM and move the old app aside.

```sh
git clone https://github.com/Ketchio-dev/bridgevm.git
cd bridgevm
export BRIDGEVM_3D_DIR="$PWD/target/native-host"
export BRIDGEVM_VENUS_PREFIX="$BRIDGEVM_3D_DIR/prefix"
export BRIDGEVM_PREVIEW_DEPS="$BRIDGEVM_3D_DIR/runtime"
scripts/prepare-preview-runtime.sh
scripts/build-3d-host-stack.sh --renderer-only
scripts/verify-venus-native-artifacts.sh
apps/macos/scripts/package-hvf-control-app.sh --output target/BridgeVM.app &&
  open target/BridgeVM.app
```

By default a local build reports version `0.1.0` (build `1`), not the source
revision. For a problem report, include the commit or archive tag you built.
`install.sh` installs a published release, not the code in your checkout.

Without `BRIDGEVM_PREVIEW_DEPS`, development builds use local Homebrew libraries
(`libepoxy`, `openssl@3`, `libtpms` 0.10.2). Those builds can require a newer
macOS than the preview.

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

The result is an ad-hoc-signed app; the packager refuses to finish if a resource
the app requires for ISO installation is missing. Choose your own Windows ISO,
then let the app prepare the drivers or select your own signed driver payload. Set `BRIDGEVM_CODESIGN_IDENTITY`
to sign with your own identity. A local build does not turn the checkout into
release evidence. Contributors should follow
[`CONTRIBUTING.md`](../CONTRIBUTING.md) and run the appropriate deterministic
checks.
