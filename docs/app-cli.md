# Native app CLI

`bridgevm app` reads native `vm.json`, [creates a pending Windows VM](app-cli-create.md), and requests [installation](app-cli-install.md), [start](app-cli-start.md), [stop](app-cli-stop.md) or a [powered-off snapshot](app-cli-snapshot.md).
Open the app, then create a VM with `--fetch-drivers` to include the signed ARM64 driver payload. Use the returned ID to request installation, then start the VM from the CLI or the app.

```sh
bridgevm app list
bridgevm app create-windows "Dev VM" --iso "/absolute/path/Windows 11 ARM.iso" --fetch-drivers
bridgevm app inspect dev-vm
bridgevm app settings dev-vm --json
bridgevm app install dev-vm
bridgevm app install-status dev-vm --json
bridgevm app readiness dev-vm --json
# After you finish Windows setup in the app's VM window and shut the VM down:
bridgevm app snapshot-list dev-vm --json
bridgevm app start dev-vm --json
bridgevm app status dev-vm --json
bridgevm app pause dev-vm
bridgevm app resume dev-vm
bridgevm app suspend dev-vm
bridgevm app stop dev-vm --json
```

Use the exact ID returned by `list`, including IDs with non-English characters. `--library` accepts an
absolute path without `..`; omitting it uses the native app's default library.
`status`, `pause`, `resume`, `suspend` and `stop` also accept the exact ID of a removed registration whose session the
running app still retains.
`--json` and `--library` can follow the command or appear before it within the
`app` namespace. `bridgevm app --help` and each subcommand's `--help` work without
finding or opening the installed app.

`bridgevm app` and `bridgevm hvf` are the only top-level commands. `bridgevm hvf`
has three Graphics Lab development tools: `virtio-gpu-3d-host-preflight` (a
synthetic host-side check), `virtio-gpu-trace-report` and `title-gate-report`.
It has no VM lifecycle or library commands.
See [native app diagnostics](app-cli-doctor.md) for read-only executable discovery checks.
For guest commands, keyboard/mouse input and framebuffer captures from a source
checkout, see the [development VM control CLI](vmctl.md). For AI clients,
see [BridgeVM over local MCP](agent-control.md).

## Installing the command
Use a current `BridgeVM.app` or `BridgeVMControl.app` package containing the native CLI protocol
`bridgevm-native-cli-v1`. The package includes the Rust command at
`Contents/Resources/target/release/bridgevm`, paired with
`Contents/MacOS/BridgeVMControl`. A package can be queried directly:

```sh
/Applications/BridgeVM.app/Contents/Resources/target/release/bridgevm app list
```

If you want a short shell command, create a link in a directory already on your
PATH. These commands are optional; BridgeVM does not change shell configuration:

```sh
mkdir -p "$HOME/.local/bin"
ln -s /Applications/BridgeVM.app/Contents/Resources/target/release/bridgevm \
  "$HOME/.local/bin/bridgevm"
```

`ln -s` refuses an existing destination. Ensure the chosen directory is on your
PATH yourself, or use the full path. The executable's canonical location is used
to find its paired app even when invoked through a link. Otherwise discovery
checks `BridgeVM.app`, then `BridgeVMControl.app` in `/Applications`, followed by
those names in the current account's `~/Applications`. It does not use repository, PATH, or helper
environment overrides. The first existing candidate must be compatible;
BridgeVM reports an incompatible installation instead of silently choosing a
different copy.

Discovery reads a bounded regular executable file for the protocol marker before
execution. This is a version-compatibility check, **not signature verification**.
An older app without the marker is refused so that ignoring `--cli` cannot open
its GUI through this command. Forwarding uses direct Unix `exec` with separate
arguments and inherited standard streams; the native command's exit status and
signals are preserved.

## Results and exit codes

`list` and `inspect` JSON use `schema: "bridgevm.app-library.v1"`. The top-level
fields are `schema`, `libraryPath`, `records`, `issues`, and `complete`. Records
include the canonical ID, display name, backend, saved CPU/memory values,
installation-pending flag, configuration and bundle paths, unobserved runtime
state, and recovery-record observations. Optional saved values may be omitted.
Inventory issues stay visible; recovery markers do not trigger recovery. Inventory
and readiness text escape control characters; JSON preserves original values.

`settings` uses `bridgevm.app-settings.v1` with `vmID` and `scope: "saved-configuration"`.
It reads one registration without starting a VM. Unlike `inspect`, it leaves out
Mac paths and names. Use it to check saved CPU and RAM, display, networking,
clipboard, microphone and disk-write preferences before starting a run. A missing
optional value is not a saved `false`. These preferences do not say which settings
a running VM applied or whether the guest supports them.

`sharedFolderConfigured` tells you whether both sides of a shared folder are
saved. It doesn't return either path or check that the folder exists or is
syncing. A false value means there is no complete pair. An incomplete pair
can still block startup; check `readiness`. Older versions omit this field;
omission means unknown.

To change both values, shut down Windows and keep the app open on the same library:

```sh
bridgevm app set-resources dev-vm --cpus 4 --memory-mib 6144 --json
```

For each value, keep its current setting or choose a value offered in Create
on this Mac. This uses the same save path as Settings and does not start, stop or resume the VM. Suspended VMs
must be resumed and shut down first. The `bridgevm.app-set-resources.v1`
report identifies the VM and the **requested** `cpuCount` and `memoryMiB`, not
running resources. On success `complete` is true; `changed: false` means the
values already applied (implicit defaults can remain absent). If the result
is uncertain, `changed` can be absent. Read `settings` before trying again.

The JSON includes `maximumCPUCount` and `memoryChoicesMiB` only when
`set-resources` returns `unavailableReason: "hostResourceLimit"` (exit 2).
Choose a CPU count from 1 through that maximum and a memory size from the
list, or keep either saved value even if it falls outside those choices.

With Windows shut down and the app open, use
`bridgevm app set-network dev-vm --network off --json` to disable the VM’s
network adapter for the next start, or `--network on` to enable shared NAT.
This does not change shared folders, clipboard settings or the Mac’s network.
The `bridgevm.app-set-network.v1` report gives the requested `networkEnabled`
and the same `complete` and `changed` meanings as above. If the reply is lost,
check `settings`; a missing network preference defaults to on.

With Windows shut down (not suspended) and BridgeVM open, run
`bridgevm app set-resolution dev-vm --resolution 1920x1080 --json` to save a
startup resolution. Choose `1024x768`, `1280x800`, `1440x900`, `1680x1050`,
`1920x1080`, `1920x1200`, `2560x1440`, `2560x1600` or `auto`. The last choice
clears the override; it doesn't reset a firmware preference or force a default.
The `bridgevm.app-set-resolution.v1` report echoes the requested `guestResolution`,
including `auto`. Only `complete: true` confirms the save. If unsure, read
`settings`: clearing the override omits `guestResolution`. The registration's
`displayWidth` and `displayHeight` stay unchanged. The window can determine
the actual resolution; this command doesn't set DPI or resize a running VM.

To let Windows draw its pointer, shut it down, keep BridgeVM open and run
`bridgevm app set-hardware-cursor dev-vm --hardware-cursor off --json`.
The VM must have the VirtIO display driver marked installed. Use
`--hardware-cursor on` to restore **Use Mac pointer for Windows** (the default).
Only `complete: true` in the `bridgevm.app-set-hardware-cursor.v1` report confirms
the save. `hardwareCursorEnabled` echoes the request, not the live pointer.
Guest Tools can apply the driver change on a later 2D start; Windows then
needs another restart.

To enable experimental Retina resolution, shut down Windows, keep BridgeVM
open and run `bridgevm app set-retina dev-vm --retina on --json`. This requires
the signed 2D driver with 3D off. On a suitable Retina display, resizing the
window requests native pixels and 200% scaling. The fallback is 100%. Larger
frames can increase CPU use.

Use `--retina off` to turn it off. If you never enabled it, Windows keeps its
own scaling. **After enabling it, Off requests 100% on resize**, overriding
custom Windows scaling. The `bridgevm.app-set-retina.v1` report echoes the
requested switch as `retinaEnabled`. Only `complete: true` confirms the result.
If unsure, read `settings --json` rather than repeating the command. The saved
`retinaResolution` can be omitted, true or false. It is not a live DPI reading.

With Windows shut down (not suspended) and BridgeVM open, run
`bridgevm app set-command-key dev-vm --command-key windows --json` to use
Command as the Windows key in the VM. Use `--command-key mac` to restore Mac
shortcuts. This removes the override, so `settings` normally omits
`commandKeyMode` for the default. The `bridgevm.app-set-command-key.v1` report
echoes the requested mode. Only `complete: true` confirms the result. If the
reply is lost, check `settings` before trying again. This doesn't send keys or
change which shortcuts the guest CLI accepts.

With Windows shut down (not suspended) and BridgeVM open, run
`bridgevm app set-auto-start dev-vm --auto-start off --json` to turn off
**Start this VM when BridgeVM opens**. Use `on` to enable it. The command
doesn't start Windows now. A future app launch can start the VM or resume it
if you subsequently suspend it. Hold Option while opening BridgeVM to skip
automatic startup once. The `bridgevm.app-set-auto-start.v1` report gives the
requested `startWithBridgeVM` value and the same `complete` and `changed`
meanings as above. If unsure, read `settings`; omission means off. For
`suspended`, change it in Settings or skip one launch with Option. For
`pendingSetting`, check the unsaved choice in Settings. After an update,
quit and reopen BridgeVM before using the new command.

With Windows shut down and the app open, run
`bridgevm app set-durable-disk-writes dev-vm --durable-disk-writes on --json`
to wait for each guest disk flush to reach Mac storage on the next boot. This
can slow down Windows. `off` restores the default ordered flushes: a host power
loss can lose about the last second of writes. Neither choice starts the VM.
The `bridgevm.app-set-durable-disk-writes.v1` report gives the requested
`durableDiskWritesEnabled` and the same `complete` and `changed` meanings as
above. If the save is unconfirmed, check `settings` before trying again. A
missing durable disk writes preference defaults to off. After updating the app,
quit and reopen it so it recognizes the new command.

`readiness` uses `bridgevm.app-readiness.v1` and checks launch inputs without
starting a VM. Release capability limitations remain separate from these launch
prerequisites. A ready result does not prove a guest boot or close a release gate.
Its JSON separates `launchBlockers`, `releaseBlockers`, and `productLimitations`.
`engineChecksPerformed: false` means those engine checks were not evaluated;
an empty release-blocker list in that case is not evidence of release readiness.
For installed Windows VMs, `suspendStatePresent` reports whether the app found a
saved memory file for the next start. Omitted means unknown. This observation
neither validates the file nor proves that the VM has stopped or can resume.

`status` uses `bridgevm.app-runtime.v1` and reports `app-observation` scope. It asks
the running app for retained HVF session information without refreshing a process,
attaching to a session, or checking guest health. A result can contain multiple
retained sessions for the ID; each observation is reported separately.

Saved configuration is reported as `present`, `missing`, or `unreadable`. Its
comparison with a session's accepted configuration is `same`, `different`, or
`unknown`. The accepted digest identifies the source registration captured when
that session was created; it is not a measurement of the guest's resources or a
digest of later edits to runtime launch options. Missing or unreadable saved configuration yields an unknown comparison
but does not prevent an otherwise complete owner query. This keeps observations
for removed registrations accessible.

An owned session can also report `standardAutomationPaths`. This compares the
launch paths for the disk, firmware variables, diagnostic evidence and guest
control file with those derived from the source registration. Advanced Controls
can override them even when `configurationMatch` is `same`. This is not a file
identity check. Omitted means unknown.

Ownership distinguishes `owned`, `attached-observation`, `owned-exit-observed`, and
`not-observed`. Current-app owned sessions may add `graphicsMode` as `basic-3d-off` or `experimental-3d`; attached sessions report `unverified`, while older app responses omit it. An observed owned child
exit does not prove guest shutdown, guest health, or descendant cleanup.

An owned session's optional `virtioGPUDevicePresent` reports whether the current
helper offered the primary VirtIO GPU PCI device. Both values are possible with
`graphicsMode: "basic-3d-off"`. Omission means unknown. This is not evidence of
a bound Windows driver, active scanout, hardware acceleration or resize support.

During an app-owned run, `audioOutputStartup` may report `not-requested`,
`requested` (no startup result observed yet), `started` (the host output opened)
or `failed` (the output didn't start for this run). An omitted field means
unknown. This reports startup only, not current audibility, the selected device
or microphone access.

A session with `started` can also report `audioOutputReplacementFailed: true`
if a later attempt to open the Mac’s default output failed. The app clears the
warning when it observes a successful replacement or the helper restarts.
Notices can be delayed or missed. An absent warning is not a health check.

For owned and attached sessions, `guestServiceStarted` reports whether the app
has seen Guest Tools start its command service in this boot. The first agent
hello can set `connectionState` to `connected` before that. A Windows restart
clears the observation until the next service start. Older apps omit the field.
A session the app is still preparing to start (for example while it waits on a
keychain prompt) adds `pendingStart: true`, reads `Preparing to start` in text, and
makes `runtimeState` `observed`; older app responses omit it.
An owned or attached session shown as `Paused` adds `paused: true` without
changing `connectionState`. As on the dashboard, this includes the time from a
pause request until the guest runs again. During a suspend to disk, input is
also held: `paused: true` is accompanied by `suspending: true` and the text reads
`Suspending`. Older apps omit the additional flag. Once the run has ended,
check `readiness` for saved memory and use `start`, not `resume`, to continue it. `not-observed` does not mean the VM is globally stopped. Likewise, a
connected session is not a guest-health result.

`pause`, `resume` and `suspend` require a single running VM started by this app. They use
the same controls as the VM window, not guest commands. Pause keeps the VM
in memory; `suspend` saves it to disk and ends the run, and `start` continues it. The commands return when
BridgeVM accepts the request (exit 0, `requested: true` in `bridgevm.app-pause.v1`),
not when the VM has finished pausing or resuming. Use `status` to follow the
app's observation or check the VM window for a refusal. A full drive can keep
Windows paused until space is available. Exit 1 with `requested: false` means
no request was sent or the app refused it. If the control reply is lost or
invalid, the CLI exits 1 and omits `requested` because the app may have acted.
Check the VM before trying again; the CLI does not resend the request.

The runtime endpoint belongs to the same macOS account and the selected native
library. It uses a fixed private namespace; there is no release socket or
environment override. When the native command runs, an unavailable owner produces
structured runtime-unobserved output with exit 1. It does not create a library or
launch an app to obtain a response.

| Exit | Inventory (`list` / `inspect`) | `readiness` | `status` | Create / install / start / pause / resume / suspend / stop |
| --- | --- | --- | --- | --- |
| 0 | Complete query | Launch prerequisites ready | Complete owner observation, including `not-observed` | Requested host control accepted or its command-specific proof confirmed |
| 1 | Unavailable or incomplete inventory; discovery/exec failure | Blocked, unavailable configuration, or unsupported backend | Owner query unavailable; discovery/exec failure | Unavailable, refused, terminal failure, timeout, or missing required proof |
| 2 | Invalid command, option, path or ID | Invalid usage | Invalid usage | Invalid usage |

An existing but empty library returns an empty complete inventory. A missing
library also returns an empty `list` result without creating a directory;
`inspect` for a missing ID reports failure. JSON success is a query result, not
evidence that a VM is running.

With `--json`, a command that can't run at all, such as `inspect` or `readiness`
with an unknown ID, or any invalid usage, prints no JSON: its sentence goes to
standard error and the exit code says which kind it was.
`status`, `start`, `pause`, `resume`, `suspend`, `stop` and `install` print their JSON result whenever they
reach the app, success or not. Scripts read standard output only after checking
the exit code.
