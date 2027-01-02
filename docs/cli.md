# Control BridgeVM from the terminal

Use a [current source build](install.md#build-the-current-source) and its matching
checkout. The v0.1.2 download has an older CLI; use its own `bridgevm app --help`,
not these examples. This guide assumes you run commands from the repository root.

- **`bridgevm app`** creates and installs Windows VMs and manages existing Windows and Linux VMs.
  It also [imports installed Windows disks](#import-an-installed-windows-disk). For
  Linux, [create a VM for an installer ISO](#create-a-linux-vm-experimental) or
  [import an installed disk](#import-an-installed-linux-disk-experimental).
- **`scripts/vmctl.py`**, in a checkout of this repository, passes all of those on and also works
  inside a running VM: windows, controls, keys, mouse, screenshots, scripts and files.

Use `bridgevm app --help`, `vmctl --help` or `vmctl COMMAND --help`. For an AI client, use the
[MCP server](agent-control.md) instead, which is built on the same commands.

## Installing the command

Open the app you built. Choosing a CLI doesn’t switch the running app. If you
have several copies, Control-click BridgeVM in the Dock and choose **Options ›
Show in Finder**. [Switch builds](install.md#updating-rolling-back-uninstalling)
before continuing if a different copy is open.

Use the full path below so a missing build won’t run another installed CLI.
`vmctl.py` needs Python 3.9 or later.

```sh
cli="$PWD/target/BridgeVM.app/Contents/Resources/target/release/bridgevm"
bridgevm() { "$cli" "$@"; }
vmctl() { python3 scripts/vmctl.py --bridgevm "$cli" "$@"; }
bridgevm app --help
```

If you installed that build in `/Applications`, use that path instead of
`$PWD/target`. Windows automation works through Guest Tools, not Mac screen
recording or Accessibility.

`bridgevm app list --library "/absolute/path/to/library"` reads another VM library.
`--library` doesn’t switch the library open in BridgeVM. The app opens the default
library, so use that library for `status`, `start` and guest automation. If you
moved a VM to another folder in the app, keep using its ID from `bridgevm app list`.
VM IDs are unique only within a library. Keep the `--library` option in the
installation and shutdown commands BridgeVM prints, even if another library
has a VM with the same ID.

### Choose where the VM files go

Use `--location` with `create-windows`, `create-linux`, `import-windows` or
`import-linux` to put a new VM on a different drive. For example:

```sh
bridgevm app import-linux "Linux lab" --disk "/absolute/path/linux.raw" \
  --location "/Volumes/External/VMs" --json
```

Use an absolute path to an existing folder outside the library and other VMs,
or to the library itself. BridgeVM creates a new subfolder for the VM files
and keeps the registration in the library. Use the ID
it returns; the folder name may have a number if the name was taken. Keep the
drive connected while using the VM. Without `--location`, the library also
holds the VM files. `--library` changes which library receives the registration.

## From start to stop

These examples use Windows. Choose an ID marked `Guest: Windows` in `vmctl list`.
For [Linux VMs](#linux-vms-experimental), `exec` runs a root shell, not PowerShell.

```sh
vmctl list                                  # Find the VM's ID, here dev-vm
vmctl start dev-vm                          # BridgeVM must be open; no window opens
vmctl wait-guest dev-vm --timeout 120       # Wait for Guest Tools service startup. Safe to repeat

vmctl launch-app dev-vm Calculator
vmctl windows dev-vm --wait-title Calculator   # Wait for a matching title without changing focus
vmctl press-control dev-vm 123:456 button Seven   # 123:456 is the window, from the list

vmctl exec dev-vm <<< 'Get-ComputerInfo OsName'
vmctl put-file dev-vm ~/Documents/notes.txt
vmctl get-file dev-vm 'C:\Users\Public\result.txt' ~/Downloads/result.txt

vmctl settings dev-vm --json                # Read saved settings without stopping the VM
```

`secondDisplayEnabled`, `gamepadEnabled`, `cameraEnabled` and
`libraryScreenPreviewEnabled` report saved choices. The camera setting adds
a USB device to Windows. Only the [Mac app](install.md#use-your-mac-camera)
can connect the Mac camera. A device may be disconnected or a
[preview](install.md#library-previews) may be missing. Settings omit
the picture and its filename.

**Before stopping**, save your work. If `rollbackEnabled` is `true`, shutdown discards
even saved files on the system disk. Copy important files outside the VM first.
If the VM is being suspended, let the save finish, then use `start` to continue it
before copying files or stopping it.

```sh
vmctl stop dev-vm
```

If a VM won’t start, run `vmctl readiness dev-vm`. It lists what blocks startup, such as
a missing disk or an unfinished Windows installation, and exits with 1 if anything does.
It works with BridgeVM closed and doesn’t check whether the VM is running; use `status` for
that. In JSON, read `launchReady` and `launchBlockers`. `releaseBlockers` don’t prevent startup.

`start` returns when the VM runs, not when Windows is ready. `stop` resumes a paused VM first,
then asks it to shut down and waits up to 3 minutes.

Exit code 3 (`stillShuttingDown` in JSON) means the VM is still running. Check `status` or the VM
window. Let updates finish. If Windows is locked, sign in; if an app blocks shutdown, save your work
and close it. Another `stop` waits again and may ask the guest to shut down again. In Linux,
save your work first: a second request can shut down the guest without a desktop prompt.

`stop dev-vm --force` can lose unsaved work and interrupt updates. With Guest Tools ready, BridgeVM
gives Windows up to 30 seconds to force apps to close before stopping the VM. The command waits up
to a minute for confirmation.

Save your work before using `vmctl restart dev-vm`. It asks a running VM to restart
once, without resetting it. Windows needs Guest Tools. On Linux, BridgeVM presses
the power button and restarts the VM if Linux shuts down within three minutes.
Answer any prompts in the VM. A successful request doesn’t confirm a reboot, and until the
VM restarts, plain `wait-guest` can still report the old boot as ready. To wait for the new boot,
pass on the `guestBoot` that `restart` returned:

```sh
vmctl restart dev-vm --json                             # Prints guestBoot, for example 4
vmctl wait-guest dev-vm --after-boot 4 --timeout 300    # Waits until a newer boot is ready
```

The number is only valid while the VM keeps running in the same open BridgeVM app. If you stopped
and started the VM or reopened the app, use plain `wait-guest`. If the wait times out, check the VM
for prompts before sending another request. Do the same if the reply to `restart` is lost.

`pause` keeps the VM in memory; `resume` unpauses it. `suspend` saves it to disk;
use `start`, not `resume`, to continue it. When `status` reports **Suspended**
(`suspendStatePresent: true` in JSON), BridgeVM found saved memory. It checks
whether it can restore that memory when you start the VM. If the VM can’t
continue, check its window for the reason. Reconnect any missing drive or put
the original disk or ISO back before trying again. [Discarding saved state](install.md#suspend)
can lose work.

## If a result is unclear

**Look before you repeat anything.** A timeout or a lost reply means that the action may have
happened. For `launch-app`, `focus-window`, `press-control` and `set-field`,
JSON `requested: true` means Windows accepted the request, not that the app finished it.
`false` can mean the action wasn’t needed, wasn’t sent or was refused. `null` means the
outcome is unknown.
Use `windows` or `screenshot` for the VM, `status` for a start or stop, and `settings` for `set`.

## Windows and controls

`vmctl apps dev-vm` lists Windows Start menu names and IDs. `launch-app` matches names
without regard to case or differences in Unicode composition. If two entries match,
pass the exact ID from `apps` instead. Only the selected entry gets a launch request.

`windows` lists the windows from front to back, then the controls of the front one, or of the
window you name. `press-control` and `set-field` take a control's type and exact name from that
list. By default they read the screen state once afterwards. A dialog can appear later.
If you expect one, use `vmctl windows dev-vm --wait-title TITLE` and check the window ID
before acting. Positions are in pixels of the VM’s screen.

With `--wait-title`, an existing window counts. If the only matches are minimized, restore one
and list the windows again to read its controls.

- `confirmed: false` after a press is normal for ordinary buttons: Windows doesn't report what
  the app did. Look at the returned windows and controls.
- `stateError` after a press or field change means the follow-up read failed.
  Check the result with `windows` or `screenshot`. Don’t repeat the action.
- `complete: false` means controls are missing, because the app was slow, has more than 250 or
  doesn't describe them. Use a screenshot and `pointer` for those.
- Password fields are marked, never read and never filled in.
- The controls of apps running as administrator, the lock screen and administrator prompts are unavailable.

## Screenshots, mouse and keyboard

```sh
vmctl screenshot dev-vm shot.png                 # Prints the size and a ref
vmctl pointer dev-vm click:37x51 --on REF        # Pixel 37,51 of that image
vmctl screenshot dev-vm next.png --after-change REF   # Waits until that area looks different
```

Pass the whole `ref` printed by `screenshot` as `REF`. With `--window` or `--crop`,
`--on` counts pixels from the top left of the saved image.
`drag:X1xY1,X2xY2` and `scroll:-3@XxY` use the same coordinates. Take a new screenshot
after a restart or screen resize. Only `--window` checks whether the window moved or
resized. `--crop` targets a fixed area, even if a different window is there now.
On Windows, `vmctl` checks scroll targets before sending. They can still change
before Windows handles the scroll.

To see the second Windows display, use `vmctl screenshot dev-vm second.png --display 2`.
Add `--crop` or `--window HWND:PID`. The window must be in front and fully on
the selected display. If Guest Tools hasn’t reported the display’s position,
use the full image. Its ref remembers the display and fixed area for
`--after-change`; pass the ref alone. The area doesn’t follow a moving window.
This display is view only in vmctl: use the VM window to click there.

On Windows, moves, clicks and drags with `--on` require **one active display**.
A fresh primary screenshot isn't enough while both displays are active, even if
mirrored. Closing the [second window](install.md#second-display) leaves its display
active. Use the VM window or named controls instead. Once only one display is
active, take a new screenshot and check the target before acting.

A screenshot is the last picture the VM published, without the mouse pointer.
`--window` crops the screen, so anything on top of the window is in it too.

`text` types characters into the focused field, even a single `7`. Line breaks can
press Enter and submit a form. In Windows, `confirmedCodepoints` counts input
acknowledged by the guest, not characters read back from the app. If input stops,
more text may have arrived than the count shows. Check the field before typing
again, even after Undo: one Ctrl+Z may remove only the last character.

`key` is for `enter`, `ctrl+c` or `win+r`. For a game, `key VM down:w` holds a
key until `key VM up:w`. In Linux these are physical US keyboard positions; use
`text` to type letters. In Windows, `pointer VM moveby:40,-10` moves the mouse
by a distance. Not every game accepts these inputs.

## Scripts and files

`exec` reads a script from standard input or `--file` and returns its output and exit code. In
Windows it is PowerShell, up to about 2,990 characters, as the user Guest Tools runs as. Copy a longer
one with `put-file` and run it from there. A timeout doesn't stop the script. Save scripts as UTF-8.
In Linux, Windows line endings (CRLF) work only from standard input, not with `--file`.

In Windows, `put-file` copies one file to the desktop without replacing existing files.
If a successful copy doesn’t report its final name, look for a renamed copy there rather than sending it again.
`get-file` needs the full path in the VM and a new name on the Mac.
Windows transfers use a private temporary folder on the Mac’s startup disk.
Leave enough space there for a copy of the file.

**Don't send passwords or keys.** Scripts, output, window titles and control values can
appear in the VM's log on the Mac. Even if a command omits the typed text, reading
back a window can expose it.

## Linux VMs (experimental)

`screenshot`, `pointer`, `key`, `text` and `resize` work without anything installed in Linux.
`wait-guest`, `exec`, `put-file` and `get-file` need its `qemu-guest-agent` package. The commands
for windows, controls and apps are for Windows only.

- `resize` requests a display size. Linux may keep the current size. The command
  reports success only when a picture at the requested size is available. If the
  size didn’t match, `--json` includes `lastPublishedSize` when available. Take a
  new screenshot before aiming the pointer.
- Without `--on`, `pointer` takes coordinates from 0 to 32767 on each axis.
  Linux scrolls by −128 to −1 ticks down or 1 to 127 ticks up.
- `text` types keys: US keyboard characters only, with that layout selected in Linux.
- Linux doesn't confirm input. If `guestAsleep: true`, wake it with `key ID shift`
  or a click. `wakeAttempted: true` means the input may have woken Linux or reached
  an already awake guest. Check status and take a new screenshot; don’t repeat it blindly.
- `exec` runs `/bin/sh` as root, and `get-file` reads as root. On Fedora, SELinux can stop a
  script that works in a terminal.
- `put-file` tries the desktop of the user at the screen, then their home folder,
  then `/var/tmp/bridgevm` (only if it is root-owned and not a link). Other Linux
  users may be able to read the fallback copy. If the name is taken, the copy gets
  a number such as `report (2).txt`. Check `file.folder` and `file.name` in JSON.
  Both `put-file` and `get-file` support up to 4 GiB per file in Linux.

## Create and install Windows

The source build downloads drivers automatically. **On v0.1.2, add `--fetch-drivers`
to `create-windows`** or the resulting VM can’t install Windows. The edition and
sharing options below are for source builds only.

To check your ISO before downloading drivers or creating a VM, run
`bridgevm app windows-editions` with its absolute path. It lists each image
number and edition name. With `--json`, read `editions[].index` and `editions[].name`.

```sh
iso="/absolute/path/Windows 11 ARM.iso"
bridgevm app windows-editions "$iso"
bridgevm app create-windows "Dev VM" --iso "$iso" --edition "Windows 11 Pro"
```

Use the ID printed by `create-windows` in the following commands. Replace `dev-vm`
if the name was taken and BridgeVM returned a numbered ID such as `dev-vm-2`.

```sh
bridgevm app install dev-vm
bridgevm app install-status dev-vm
```

By default Windows shares the Mac clipboard and can change or delete files in
[its shared Mac folder](install.md#shared-folder-and-dropped-files). Add `--no-clipboard`
or `--no-shared-folder` to `create-windows` to turn off either, or use both.
For one-way sharing, use `--share-to-windows` with `create-windows` or
`import-windows`. Mac files are copied into Windows. Windows changes stay in
the VM and deletions don’t carry over in either direction.
`--no-network` turns off only the VM’s network, not sharing or the Mac’s driver download.

Choose an edition listed on your ISO that matches your license. If two images have
the same name, replace `--edition "Windows 11 Pro"` with `--edition-index 3`, using
the actual image number from the list. Omit both options for the first image.

The Microsoft-signed Windows drivers are about 95 MB
and only need to be downloaded once. The ISO must be a file, not a link, and is
copied into the VM.
Installation runs in the app and continues if you close the terminal.
`install-status` shows elapsed time while the attempt is active. During media
preparation a percentage refers only to copying the Windows image. With `--json`,
look for `observation.elapsedSeconds` and `observation.sourceActivity` when available.
If the VM disappears from the library during setup, you can still use its original ID
with `install-status` or `install-cancel` while the app is running that installation.

To cancel, run `bridgevm app install-cancel dev-vm`, then check `install-status` until it says
**Canceled**. `install-status` shows this command only while canceling is possible. After a
failed or canceled attempt, follow the next step it prints: usually `install` again with the
same ID, not another `create-windows`. If Windows is installed but BridgeVM couldn’t
confirm the save, keep the drive connected and run `bridgevm app readiness dev-vm`
instead of reinstalling. For a missing drive, ISO or drivers, see
[Interrupted setup](install.md#install-windows-from-an-iso).

When installation is done, start the VM from the library and finish setup in its window. If you used `vmctl start`, choose
**Open Display** in the library.

## Import an installed Windows disk

Shut down the source VM first. In a current source build, `import-windows` copies
or converts an [installed Windows 11 Arm disk](install.md#import-an-installed-windows-disk)
into a new VM in your library. It doesn't boot the VM or change the source disk.
For a BridgeVM export, pass the whole folder. BridgeVM checks the copied disk and
boot settings against its manifest before adding the VM:

```sh
bridgevm app import-windows "Imported VM" --disk "/absolute/path/backup" \
  --no-network --no-clipboard --no-shared-folder --json
```

`--disk` also accepts a Parallels `.pvm` or `.hdd`. Check the
[supported formats](install.md#import-an-installed-windows-disk) and
[Parallels limits](install.md#parallels-disks) first.

For a disk file instead of an export folder, you can pass `--vars /absolute/path/vars.fd`
with matching UEFI settings. Selecting files separately skips the manifest check. This command
doesn't transfer TPM state. Have your BitLocker recovery key ready, or use **New VM**
in the app if you have [TPM recovery files](install.md#import-an-installed-windows-disk).
Use `--cpus` and `--memory-mib` to change the defaults. Memory choices are
limited to those in **New VM** on this Mac. Without the three `--no-…` options,
network, clipboard and a writable shared Mac folder are enabled.

Progress goes to standard error. On success, read `id` and any `warning` in the
JSON. Use that ID with `start`, not `install`. If `complete` is false, read
`unavailableReason`. If the result includes an ID even on failure, the registration
was preserved. Don't repeat the import. Check `list` after an interruption too.

## Create a Linux VM (experimental)

Use an ARM64 (aarch64) installer ISO, not an x86 image. For example:

```sh
bridgevm app create-linux "Linux test" --iso "/absolute/path/linux-arm64.iso" \
  --disk-gib 32 --cpus 2 --memory-mib 4096 --json
```

This creates a VM with an empty disk and fresh UEFI settings. It doesn’t install or
start Linux. Keep the ISO in place: the VM reads it there. Use `start` with the
returned ID, not the Windows `install` command. Choose **Open Display** in the
library to follow the installer. Then [remove the ISO](install.md#install-or-import-linux-experimental)
or shut down Linux and run `vmctl set linux-test installer-iso=none`, replacing
`linux-test` with the ID returned by `create-linux`.

Disk sizes are 16, 32, 64 (default), 96, 128, 256, 512, 1024 or 2048 GiB.
CPU and memory choices follow **New VM**. Networking and clipboard sharing are
on by default; use `--no-network` or `--no-clipboard` to turn either off. No
shared folder is added. If creation fails, check `list` before trying again.

## Import an installed Linux disk (experimental)

Shut down the source VM first. Use an [ARM64 Linux disk that boots with UEFI](install.md#install-or-import-linux-experimental),
in RAW, QCOW2, VDI, VHD or single-file growable VMDK format, with an account you can sign in to. For a BridgeVM export:

```sh
bridgevm app import-linux "Linux test" --disk "/absolute/path/backup" \
  --no-network --no-clipboard --json
```

This checks the copied disk and boot settings against the export’s manifest and
creates a VM without booting it. For a disk file instead, use `--vars` with its matching
64 MiB UEFI variables file if it needs a saved boot entry. Network and clipboard sharing are on unless you turn them off as above.
No Mac folder is shared. As for Windows, you can choose `--cpus` and `--memory-mib`.
Read `complete` and `id` before using `start`. If the import was interrupted, check
`list` before trying again. For an ISO, use `create-linux` instead.

## Saved settings

`vmctl settings dev-vm --json` reports the saved number of data disks and TCP
port forwards (`dataDiskCount`, `portForwardCount`), the saved rules
(`portForwards`, when there are any) and, for Linux, whether an
installer ISO is configured (`installerISOConfigured`). It doesn’t open the
media or check which ports are listening. Turning networking off keeps the rules.
For a configured shared folder, `sharedFolderDirection` reports `both-ways`,
`mac-to-windows` or `mac-to-linux` without revealing either path. On Windows
VMs with sharing enabled, `additionalMacFolderCount` counts the extra folders
set to copy from Mac to Windows. It excludes the first folder.

To replace **all** TCP port forwards on a stopped VM, close its Settings, keep
BridgeVM open and run `vmctl set dev-vm port-forwards=8080:80,2222:22`. Each
pair is a Mac port on `127.0.0.1` and a guest port. Use each Mac port only once,
from 1024 up. Use `port-forwards=none` to clear all rules. Saving rules doesn’t
turn networking on or reserve any ports. To add a rule, copy the current list from
`settings` and include it. Check the VM window for any ports that couldn’t open at startup.

To rename the VM in the library, keep BridgeVM open, shut down the VM and close
Settings. Run `vmctl set dev-vm 'name=Development VM'`. The name changes immediately;
the VM ID, disk location and guest computer name stay the same. Check the new name
with `vmctl list`. Continue to use `dev-vm` for commands.

For a stopped Linux VM, `vmctl set linux-lab 'installer-iso=/absolute/path/Linux Arm.iso'`
attaches an ARM64 installer in place. Keep it there while attached. Use
`installer-iso=none` to detach it, even if the drive is offline. Neither command
changes the ISO file. Keep BridgeVM open and close the VM’s Settings first.

`bridgevm app set dev-vm network=off` saves one setting for the next start; `cpus` and
`memory-mib` go together. Shut down the VM and close Settings; suspension is not enough. `settings` shows what is
saved, without the ones that were never set. `bridgevm app --help` lists the names and values. Four have an
effect you might not expect:

- `resolution` is only for startup. With the display driver installed, Windows then follows its window. `auto` leaves the choice to the firmware.
- `retina=off`, once it was on, sets Windows to 100% scaling, also over your own choice.
- `hardware-cursor` needs one more restart of Windows after the next start.
- `auto-start=on` starts or resumes the VM each time BridgeVM opens. To skip it once, hold Option while opening BridgeVM.

To wait for the Mac disk to finish each guest flush, shut down the VM and run
`bridgevm app set dev-vm durable-disk-writes=on`. Use
`durable-disk-writes=off` to restore the [default write policy](install.md#when-saves-reach-the-mac-disk).

For [experimental KVM inside a Linux VM](install.md#run-kvm-inside-linux-experimental),
shut it down and run `vmctl set dev-vm nested-virtualization=on`. This needs a
supported Mac. Use `nested-virtualization=off` to restore Suspend and live snapshots.

## Back up a data disk

Use `vmctl data-disk-list dev-vm --json` for the disk IDs in the VM’s saved
settings. An unavailable disk stays listed without a capacity. The list doesn’t
say which disks the running guest sees. IDs like `data-2.raw` are filenames,
not guest drive letters; check the list again after adding or removing disks.

Shut down the VM, then run
`vmctl data-disk-export dev-vm data-2.raw "/absolute/path/Backups" --json`.
Choose an existing folder outside all VMs. The command reports the new RAW
file as `outputPath`, numbering repeat copies rather than replacing them.
This doesn’t copy the system disk or boot settings. Back those up separately
with [snapshot-export](#snapshots).

## Snapshots

If **Discard changes at shutdown** is on, copy important files outside the VM before
shutting down. A snapshot or export made afterward won't include the discarded changes.

`snapshot-list` shows saved snapshots, newest first. If the VM’s current disk or
boot settings are missing but a saved snapshot is still accessible, you can list,
verify and export that snapshot by ID. Shut down before using
`snapshot-create`, `snapshot-restore` or exporting the current disk. A powered-off
snapshot saves the system disk and UEFI settings, not memory, data disks or TPM state.
Restore replaces the system disk and boot settings,
undoing any later disk expansion. By default it restores the newest snapshot.

For a VM running in BridgeVM, use `vmctl snapshot-live dev-vm --name "Open work" --json`.
This [live snapshot](install.md#snapshots) includes memory. BridgeVM asks a
connected guest to write cached data to disk and waits up to ten seconds for
a reply. The snapshot can proceed without one. The VM pauses while saving
memory, then resumes while BridgeVM checks the disk. The command waits for
publication and reports the exact `snapshotID`. It never falls back to a
powered-off save. If you interrupt it, check `snapshot-list` before retrying.

To give a new snapshot a display name, use
`vmctl snapshot-create dev-vm --name "Before Windows Update" --json`. The returned
`snapshotID` identifies that exact snapshot, even if two names match. If `warning`
says the name could not be saved, the snapshot still exists. Rename it instead of
making another copy.

To rename an existing snapshot, use the exact ID from `snapshot-list`:

```sh
vmctl snapshot-rename dev-vm --snapshot 20261112-120000.snapshot --name "Before update"
```

The VM can keep running. Only the label changes, not the ID, disk or saved memory.
Use `--name ""` to show the date without a label.

Before restoring, you can check a listed copy without shutting down or changing the VM:

```sh
vmctl snapshot-verify dev-vm --snapshot 20261112-120000.snapshot --json
```

Use an exact ID from `snapshot-list`. This reads the entire saved system disk and UEFI
variables and compares their sizes and hashes with the saved manifest. It can take
several minutes. With a live snapshot, `memoryChecked: true` means the saved
memory and device checksums also matched. Older sessions may lack checksums.
Read `warning` to see what was checked. TPM state, data disks and bootability
are outside the check. If it fails, read `unavailableReason` and check another
copy before restoring. A matching manifest cannot establish who created the backup.

For an exported folder, run `vmctl backup-verify "/absolute/path/backup" --json`.
This performs the same disk and UEFI checks without importing anything. You don’t
need the original VM, a VM ID or an open app. Use the folder containing
`manifest.json`, `disk.raw` and `vars.fd`, not an individual file.

To restore a specific snapshot, run `vmctl snapshot-list dev-vm` and copy the exact
snapshot ID, not its display name. For example, if that ID is `20261112-120000.snapshot`,
use `vmctl snapshot-restore dev-vm --snapshot 20261112-120000.snapshot`. If the ID isn’t
listed, the command won’t restore another snapshot instead. If an older build rejects
`--snapshot`, don’t remove it: that restores the newest snapshot. Use a matching app
and CLI whose `bridgevm app --help` lists `--snapshot`.

Check the hardware settings before restoring a live snapshot. When available,
`vmctl snapshot-list dev-vm --json` reports `savedCPUCount` and `savedMemoryMiB` for each
saved session. Match those values first. They don’t verify the saved state. The next `start`
tries to resume the saved session. It can’t resume with added data disks attached.

If the saved session fails its integrity check, `snapshot-restore` stops before
replacing the current disk and boot settings. To recover just the saved disk
and boot settings, use `snapshot-export` with the same `--snapshot` ID.

- Read the text or the JSON `warning` even after a successful restore. If the snapshot's saved
  memory couldn't be copied, the disk is restored and the VM starts as after a power loss.
- `snapshot-export ID FOLDER` copies the **current** disk and boot settings from a shut-down VM.
  To export an existing snapshot instead, use its exact listed ID:
  `vmctl snapshot-export dev-vm /absolute/path/backup --snapshot 20261112-120000.snapshot`.
  The VM can keep running or stay suspended. BridgeVM checks the exported disk and
  boot settings against that snapshot’s manifest before publishing them.
  The export leaves out memory, TPM state and data disks. **A disk export of
  a live snapshot can miss recent writes.** For a clean disk copy, shut down
  the VM before taking the snapshot.
  Both modes write `disk.raw`, `vars.fd` and `manifest.json`. Keep backups outside
  all VM folders and library entries so deleting a VM won’t delete them. Choose a new
  folder to keep an earlier backup. Export refuses a backup with a different VM ID,
  but **replaces a backup with the same ID**, even from another library. On an exFAT
  drive use a new folder each time.
- A VM on an exFAT drive can restore only once. Move it to an APFS drive to restore again.
- Ctrl-C leaves the VM and the export as they were, or complete.

### Recover a moved VM with older snapshots

If a VM you moved by hand reports `unbound managed media exists`, shut it down and put its whole folder back in
the exact original place. Run `bridgevm app snapshot-export ID FOLDER` with a new folder outside
the VM. If that succeeds, move the VM with the app. If the original place is gone, keep
the moved folder and restore the VM from a backup.

## JSON and exit codes

Read the exit code first. With `--json`, many failures return a JSON report, but some
print only a message on standard error. Examples include invalid arguments, an unknown
VM ID, or a failed driver download. Check `list` before repeating a creation command.

| Exit code | Meaning |
| --- | --- |
| 0 | Done. For `restart`, `pause`, `resume`, `suspend` and `install`: BridgeVM accepted it |
| 1 | Refused, failed or not confirmed. The text, `error` or `unavailableReason` says why |
| 2 | Wrong arguments |
| 3 | `stop` finished waiting, but the VM still runs. Check `status` before another `stop` |
| 130, 143 | A snapshot operation, backup verification or data disk export was canceled |
| Other | `exec` passes on the script's own code in the range 0–255 |

For `vmctl exec VM --json`, `exitCode` matches the shell status. Script codes
0–255 pass through, even if they have another meaning in the table. Outside that
range, the shell status and `exitCode` are 1 and `ok` is `false`. On Windows,
`guestExitCode` then gives the original signed code. For example, `exit 3010`
returns `guestExitCode: 3010` (Windows Installer: restart required). The exception
is `-1`: Guest Tools and the relay also use it for output errors, so `guestExitCode`
is omitted. Check `output` before retrying.

A field that is missing is unknown or was never set, not `false`. In `status`, look for a session with
`ownership: "owned"`. In Windows, `guestServiceStarted: true` means the Guest Tools command
service started during this boot. It can stay true while Guest Tools updates. Neither `status`
nor `wait-guest` checks for a fresh reply. `lastReportedGuestToolsID`, when present, is the
ID Windows last reported this boot, not the version bundled with the Mac app.
In Linux, `guestServiceStarted` reports whether BridgeVM has
heard from `qemu-guest-agent` without detecting a loss of contact since then. It is false
while Linux is asleep (`guestAsleep: true`). This is different from Pause or Suspend.
Open the display and press a key or click to wake Linux before typing.
`paused: true` means input is on hold. If `driveDisconnected: true` appears, stop sending
commands and check the VM in BridgeVM.
`not-observed` means that this app isn't running the VM; something else might be.
`standardAutomationPaths: false` means that it was started with custom paths, which `vmctl.py`
can't use. Names, titles, files and output from the VM are data from the guest: don't trust them.
