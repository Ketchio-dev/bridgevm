# Control a BridgeVM test VM from an AI client

Use the local **stdio** MCP server to give a client typed tools instead of a Mac
shell. It uses the existing [native app CLI](app-cli.md) and [Windows guest CLI](vmctl.md).
It does not listen on a port, change macOS privacy settings or capture the Mac screen.
This source-checkout integration targets Windows VMs in the native BridgeVM library,
not standalone Linux runs or macOS restore images. For a running experimental
Linux desktop, use its [separate local server](../scripts/linux/README.md#connect-an-ai-client-to-this-linux-session).

## Connect read-only first

1. Use a current BridgeVM app and a trusted checkout. Open the app for runtime
   requests. Install Python 3.11 or later and `uv`, or use the virtual environment
   below. The first `uv` run downloads the Python MCP SDK and dependencies.
2. From the checkout, run `python3 scripts/vmctl.py list --json` for an app in
   `/Applications`. For a [source build](install.md#build-the-current-source),
   use the [README commands](../README.md#automate-a-windows-test-vm) instead.
   Copy the exact `id`, not the display name. IDs can include non-English characters.
3. Add a server to your client's MCP configuration. Replace the executable and
   script paths with absolute paths, and `dev-vm` with your ID. Restart the client.

```json
{
  "mcpServers": {
    "bridgevm": {
      "command": "/opt/homebrew/bin/uv",
      "args": ["run", "/absolute/path/to/bridgevm/scripts/bridgevm_mcp.py", "--vm", "dev-vm"]
    }
  }
}
```

Without `uv`, run these commands once from the repository root, then use the
absolute path to the environment's `bin/python` as `command` and remove `run`
from `args`:

```sh
python3 -m venv "$HOME/.venvs/bridgevm-mcp"
"$HOME/.venvs/bridgevm-mcp/bin/python" -m pip install 'mcp==2.4.1' 'jsonschema>=4.20,<5' 'anyio>=4,<5'
```

The default executable is `/Applications/BridgeVM.app/Contents/Resources/target/release/bridgevm`.
For a different installation or library, append `--bridgevm` and the absolute
path to the paired CLI, or `--library` and the absolute library path to `args`.
For the source build, use the value printed by `printf '%s\n' "$cli"` in the
README shell session, not the literal string `$cli`.
They are startup options, never arguments chosen by the model. Without `--vm`,
read-only tools can see **all** VM names and IDs in that library. Repeat `--vm`
for multiple IDs. The server normalizes configured IDs to Unicode NFC. Tool
calls must use the exact spelling returned by `bridgevm_list`. The selection
follows the ID, not a permanent disk identity; review it if you replace a VM
or move the library.

Try: **“List the permitted VMs, check whether dev-vm can start and tell me whether
Guest Tools is ready. Don't change anything.”**

| Read-only tool | What it checks |
| --- | --- |
| `bridgevm_doctor` | Executable discovery and protocol compatibility, not code signing |
| `bridgevm_list`, `bridgevm_inspect` | Saved CPU, memory, backend and installation state, not running state |
| `bridgevm_settings` | Saved display, hardware, network, microphone, integration and disk preferences. `sharedFolderConfigured` reports a saved folder pair without paths, not active syncing. Omitted values aren't explicit false settings. Use `bridgevm_status` for live observations. |
| `bridgevm_snapshot_list` | Saved snapshot IDs, UTC dates and live-state flags, newest first. No user labels or host paths. Does not verify or restore snapshots. |
| `bridgevm_readiness` | Launch blockers separately from release blockers. `suspendStatePresent` reports a saved memory file, not whether it can resume. Omitted means unknown. Does not boot. |
| `bridgevm_status` | The app's retained sessions, ownership, configuration match, graphics mode and Guest Tools observations |
| `bridgevm_install_status` | Installation phase and cancellation availability, not the installation log |
| `bridgevm_wait_guest` | Wait for the same app-owned run's Guest Tools service without sending a Windows command |

`doctor` and `list` have no arguments. All other tools require `vm`. Results include
JSON text and structured content. Read errors too: for example, `launchReady: false`
can come with actionable `launchBlockers`. An unavailable app or an unobserved session
is not proof that a VM is off. If a tool isn't in `tools/list`, check startup options
and refresh the client's tool list.

Check `bridgevm_status` before using guest tools or screenshots. A session with
`standardAutomationPaths: false` uses a different launch path than the saved VM.
Use the VM window or start with the saved paths. Missing means unknown, not
confirmation. Status and `bridgevm_wait_guest` do not use those files.

If Guest Tools never starts, check `bridgevm_status` before waiting again. A session's
`lastOwnedExit` reports the app-owned runner's exit code (`reason: "exit"`) or signal
number (`reason: "uncaughtSignal"`) in `status`. If the reason is `unknown`, don't
interpret the number. The runner can exit while teardown is still in progress.
Even exit code 0 does not prove Windows shut down cleanly or that it's safe to restart.

Before requesting a live resize, check `virtioGPUDevicePresent` in `bridgevm_status`.
If false, the VM has no primary VirtIO GPU. Use a saved startup resolution instead
with Windows shut down. True does not confirm a working driver or that Windows
will accept a mode. Missing means unknown. Neither value establishes 3D support.

For an active app-owned session, check `audioOutputStartup` in `bridgevm_status`.
`requested` means no startup result has been observed. `started` and `failed`
describe host output startup, not whether you can hear sound now. If output
wasn't requested the value is `not-requested`. Missing means unknown. This
doesn't report microphone access or identify a Mac audio device.

If `audioOutputReplacementFailed: true` appears alongside `started`, the app saw
a later attempt to open the Mac’s default output fail. It hasn’t observed a
successful replacement since. A missing warning does not confirm playback.

## Enable just the actions you need

Use a disposable VM and a client you trust. Every additional group requires at
least one `--vm`. For example, append `"--allow", "lifecycle", "--allow", "screen"`
to start a test VM and inspect the guest's published frame. This does not enable
PowerShell, keyboard input or shutdown.

| `--allow` value | Additional tools and arguments |
| --- | --- |
| `resolution` | `bridgevm_set_resolution` (`guestResolution`: a startup mode or `auto`). With Windows shut down and BridgeVM open, save a startup choice. No live resizing or input permission. |
| `hardware-cursor` | `bridgevm_set_hardware_cursor` (`hardwareCursorEnabled`: boolean). Save who draws the Windows pointer. No input or screen access. |
| `retina` | `bridgevm_set_retina` (`retinaEnabled`: boolean). Save the experimental Retina preference for a shut-down Windows VM. No live display or input access. |
| `command-key` | `bridgevm_set_command_key` (`commandKeyMode`: `mac` or `windows`). Save the Mac Command key mapping for the next start. This does not grant input control. |
| `auto-start` | `bridgevm_set_auto_start` (`startWithBridgeVM`: boolean). Save whether this VM starts when BridgeVM opens. The VM must be shut down and BridgeVM open. |
| `durability` | `bridgevm_set_durable_disk_writes` (`durableDiskWritesEnabled`: boolean). Choose whether each flush waits for Mac storage on the next boot. Shut down Windows and keep BridgeVM open. |
| `network` | `bridgevm_set_network` (`networkEnabled`: boolean). Disable the guest network adapter or enable shared NAT on the next boot. Keep Windows shut down, not suspended, and the app open. |
| `resources` | `bridgevm_set_resources` (`cpuCount`, `memoryMiB`, both required). Save settings for the next start with Windows shut down, not suspended. Keep the app open. For each value, keep the existing setting or use a choice from Create. |
| `lifecycle` | `bridgevm_start`, `bridgevm_pause`, `bridgevm_resume`, `bridgevm_suspend`. Resume an in-memory pause. While status reports `suspending: true`, wait for the run to end. Check readiness for saved memory, then use Start to continue it. |
| `stop` | `bridgevm_stop`. Save first: the app can cancel the runner after 180 seconds, losing unsaved work. |
| `frame-info` | `bridgevm_frame_size` (`vm` only). Read `metadata.width` and `metadata.height` of the last published 2D frame without reading pixels or sending a guest command. No screenshot or input permission. |
| `screen` | `bridgevm_screenshot` (optional `crop`, e.g. `{"x":100,"y":50,"width":640,"height":480}` in guest pixels from the top left). Returns PNG image content up to 8 MiB plus width, height, sequence and scope in `metadata`. Crops also report `sourceWidth`, `sourceHeight`, `cropX` and `cropY`. Out-of-bounds requests fail without an image. This is the last published 2D frame, not proof of what is on screen or a current 3D image. |
| `apps` | `bridgevm_apps`. List Start menu names and IDs for the Windows user. |
| `launch` | `bridgevm_launch_app` (`appId`: exact ID from `bridgevm_apps`). Requests a listed app, without arguments. |
| `windows` | `bridgevm_windows`. Read guest window titles and bounds in guest pixels. Titles can reveal document names. Optional `waitForTitle` (text in a title, in any case) or `waitForClosed` (`{"hwnd":"123","pid":456}`) waits up to the server timeout. An error still lists the windows, such as an unexpected dialog. |
| `controls` + `windows` | `bridgevm_controls` (`hwnd`: decimal string, `pid`: integer). Read button labels and bounds for one foreground app. Does not invoke buttons. |
| `focus` + `windows` | `bridgevm_focus_window` (`hwnd`: decimal string, `pid`: integer). Bring a listed Windows app window forward or restore it if minimized. |
| `input-info` | `bridgevm_input_capabilities`. Ask Guest Tools which input features it reports. Does not insert input, read typed text or grant input control. |
| `caret` | `bridgevm_caret` (`vm` only). Query the Windows user desktop’s text caret without reading text or taking a screenshot. Returns `caret` with `x`, `y`, `width`, `height` in physical virtual-desktop pixels, or `null` if none was reported. |
| `input` | `bridgevm_key` (`key`: `enter`, `ctrl+a`), `bridgevm_text` (`text`: Unicode), `bridgevm_pointer` (`action`: `move`, `click`, `doubleclick`, `rightclick` or `middleclick`, `x`, `y`), `bridgevm_scroll` (`ticks`, `x`, `y`), `bridgevm_resize` (`width`, `height` in pixels). With `screen` too: `bridgevm_pointer_pixel` and `bridgevm_drag_pixel` |
| `put-file` | `bridgevm_put_file` (`name`: a file in the `--files` folder). Copy it to the Windows desktop, never over an existing file. |
| `get-file` | `bridgevm_get_file` (`windowsPath`: full path of one file). Copy it into the `--files` folder, never over an existing file. |
| `exec` | `bridgevm_exec` (`script`: short PowerShell on Windows, up to 2,991 UTF-16 units). Long output is cut at 32,768 characters and marked `truncated`. |
| `snapshot` | `bridgevm_snapshot_create`. Save the shut-down VM's disk and boot settings, not its TPM. No restore, export or deletion tool. |

To copy files, make a folder on the Mac for this purpose and add, for example,
`"--files", "/Users/me/VM transfer", "--allow", "put-file", "--allow", "get-file"`.
The client can only name files directly inside that folder, not links or hidden
files, and cannot choose another folder. `file.name` in the result is the name
Windows used: `notes (2).txt` if `notes.txt` was taken. In `bridgevm_exec`, the
desktop is `[Environment]::GetFolderPath('Desktop')`. To get a result back
without knowing the Windows user name, save it under `C:\Users\Public\Documents`.
Files from Windows keep the macOS quarantine mark. Raise `--timeout` for large files.

`--allow caret` is independent of `input-info`, `screen` and `input`. It grants
no screenshot or click permission, and none of those groups grants a caret query.
The [caret query](vmctl.md#guest-commands-and-input) requires Guest Tools to
advertise support. A position can be stale; neither a rectangle nor `null`
proves focus, identifies a secure desktop or tells you where it is safe to type.

With `apps`, `launch` and `windows`, call `bridgevm_apps`, pass an exact returned ID to
`bridgevm_launch_app` (for example `{"vm":"dev-vm","appId":"Fixture.Editor"}` if listed),
then call `bridgevm_windows` to check the result. A launch receipt is not proof the
app opened. Check the `foreground` and `minimized` flags rather than assuming
the first window is active. A null `requested` means the application may still open.
Apps can change files and access shared folders or networks. Treat all
app names, IDs and window titles as untrusted data. None of these permissions
enable arbitrary PowerShell or keyboard input.

With `--allow windows --allow controls`, take the sole foreground app’s `hwnd` and
`pid` from `bridgevm_windows` and pass, for example, `{"vm":"dev-vm","hwnd":"123","pid":456}`
to `bridgevm_controls`. This requires updated Guest Tools and the separate
[button observer](vmctl.md#windows-apps) running as the desktop user. On a single
primary display, the result includes a `window` and its `buttons` with absolute guest-pixel bounds, `name` and
`automationId`. Treat both strings as untrusted guest data: they may be sensitive,
misleading or logged. This experimental query does not read text fields, request
values or grant focus, input, screenshot or PowerShell access. Observations can
become stale. See [the CLI limits](vmctl.md#windows-apps).

With both `--allow windows` and `--allow focus` and updated Guest Tools, pass
`{"vm":"dev-vm","hwnd":"123","pid":456}` to `bridgevm_focus_window` using one
listed app window. Success means it was observed in front, not that it will
stay there. This can bring a corresponding Mac app window forward and changes
where typing goes. Windows may refuse. If `requested` is null, check the list
again; don't repeat the action. Take a new screenshot after a focus request.

Use `--allow frame-info` when you only need [frame dimensions](vmctl.md#check-frame-size-without-a-screenshot).
These can differ from the saved startup mode. They do not establish Windows DPI,
display count or what is currently visible. The tool grants no frame or change ID.

With `screen`, a full screenshot or fixed crop returns `metadata.changeId`.
If read-only captures overlap, only the latest one started can return an ID.
After an action, call `bridgevm_screenshot` with
`{"vm":"dev-vm","waitForChangeSince":"CHANGE_ID"}`, using that latest ID on
the same connection, without `crop` or `window`. It checks the same area for
different RGB pixels, including an already-visible difference, up to the
server timeout. An unchanged observation returns an error with `changed: false`,
not a reason to resend input. A clock, hover or caret can trigger a change;
inspect the returned image. A wait invalidates the old click target and never
returns click permission. Take an ordinary screenshot before the next click.

With **both** `--allow screen` and `--allow input`, an ordinary screenshot includes
`metadata.frameId`. For a single primary Windows display, call
`bridgevm_pointer_pixel` with `vm`, that `frameId`, a pointer `action` and integer
`x`, `y` from the top left of **the returned image**. For crops, the tool adds
the offset. Use `metadata.width` and `metadata.height`, not a scaled preview.
Only the most recent successful screenshot for that VM on this connection is
accepted. Wait for each capture or pixel action to finish before the next one.
Requires current Guest Tools and one active primary display. After an
unconfirmed input, a size or VM process change, or a detected guest restart,
take a new screenshot. Content can change even within one VM run. Check the
result before taking another action.

With both `screen` and `windows`, `bridgevm_screenshot` accepts
`"window":{"hwnd":"123","pid":456}` instead of `crop`. Use values from one
`bridgevm_windows` row on a **single primary display**. The app must be the
only foreground window, fully inside the frame, not minimized, a popup or the
taskbar. The tool checks identity and bounds before and after capture using
Guest Tools. It returns `metadata.window` with the handle and PID. With `input`
also enabled, `bridgevm_pointer_pixel` rechecks that window and its bounds
shortly before dispatch. Updated Guest Tools are required: Windows checks that
the pixel still belongs to the same top-level window. A separate menu, popup
or overlay may cause a refusal. These checks aren't atomic. Other windows can
cover the area, and a multi-display desktop can give the wrong crop.

With `--allow input-info`, call `bridgevm_input_capabilities` with just `vm`.
`inputCapabilities.flags.doubleClick: true` means Guest Tools built the four
mouse events in order without sending them. Version 3 alone is not enough;
false or missing means not reported, not necessarily unsupported. The query
doesn't grant input or verify display or window guards.

For `bridgevm_pointer` or `bridgevm_pointer_pixel`, `"action":"doubleclick"`
requests two left clicks at one point in a single four-event batch. This
requires updated Guest Tools. A window hit check applies to the batch, not
each click: **the first click may change the target of the second**.
`insertedEvents: 4` confirms insertion only, not that the app handled a
double-click. Inspect a new screenshot. Never replay uncertain input or
substitute two clicks on older Tools.

With both `screen` and `input`, `bridgevm_drag_pixel` drags with the left button,
for example to select text or move a slider or window:
`{"vm":"dev-vm","frameId":"FRAME","x":200,"y":120,"toX":640,"toY":120}`. Both
points are pixels of the latest returned image, counted as for
`bridgevm_pointer_pixel`. To drop outside a window, use a full screenshot.
Guest Tools must report `inputCapabilities.flags.drag`; otherwise no drag is sent.
A `window` screenshot also checks what is under the first point, not the last.
Each request uses up its `frameId`, even when it succeeds, so take a new screenshot
to see the result. `insertedEvents: 14` confirms insertion only. A drop can move or
delete files. After an uncertain result the button may still be down: check Windows,
and never repeat the drag. See [the CLI limits](vmctl.md#guest-commands-and-input).

For example, with `apps`, `launch`, `windows`, `screen` and `input` allowed on
a disposable VM, try: **“Open Calculator and multiply 7 by 6. Use the listed
app ID. Check that its window is in the foreground and fully inside the
primary display. Pass its handle and PID as the screenshot’s `window`.
Before each click, use the latest crop to find
the button, then verify each result in a new crop. Stop if anything is
ambiguous.”** This needs no `exec` permission. A crop shows desktop pixels,
including anything covering that rectangle, not a private view of an app.

To find Calculator buttons by label as well, add `controls` and start the
[button observer](vmctl.md#windows-apps). If Calculator is already in front,
only `windows`, `controls`, `screen` and `input` are needed. For each button:

1. Call `bridgevm_controls`. Pass only the returned window's `hwnd` and `pid`
   as `window` to `bridgevm_screenshot`. Compare its `metadata.cropX`, `cropY`,
   `width` and `height` with the observed window's `x`, `y`, `width` and `height`.
   If they differ, discard both observations and check again.
2. Convert the absolute button center to the returned image's coordinates:

   ```python
   x = button["x"] + button["width"] // 2 - metadata["cropX"]
   y = button["y"] + button["height"] // 2 - metadata["cropY"]
   ```

   For a crop starting at (20, 10), the guest point (50, 30) is **(30, 20)**
   in the image. Verify the button there before passing that point and
   `metadata.frameId` to `bridgevm_pointer_pixel`. The window check does not
   verify the button. Stop if the label or target is ambiguous.

With `--vm dev-vm --allow resolution`, call `bridgevm_set_resolution` with
`{"vm":"dev-vm","guestResolution":"1920x1080"}`. Use a mode listed in the tool
schema. Read `bridgevm_settings` first: the tool can't restore a custom mode
outside that list. Only `complete: true` confirms the save. Check `bridgevm_settings` after
an uncertain result. The `auto` choice removes the saved override; it doesn't
reset firmware. The window may determine the actual display size. Use screenshot
metadata for coordinates, not the saved mode or registration dimensions.

With `--vm dev-vm --allow hardware-cursor`, call `bridgevm_set_hardware_cursor`
with `{"vm":"dev-vm","hardwareCursorEnabled":false}` to let Windows draw its
pointer. Shut down Windows and keep BridgeVM open. Check that `bridgevm_settings`
reports `virtioDisplayDriverInstalled: true`. Only `complete: true` confirms the
save. After an uncertain reply, read `hardwareCursor` instead of replaying the
request: `false` means Windows; `true` or omitted means Mac. Enabling the Mac
pointer clears the override. A driver change applied on a later 2D start
requires another Windows restart. This is not a live cursor observation.

With `--vm dev-vm --allow retina`, call `bridgevm_set_retina` with
`{"vm":"dev-vm","retinaEnabled":true}`. Keep BridgeVM open and shut Windows down
fully, not suspended. This requires the signed 2D display driver and 3D off. On an
eligible Retina resize, `true` requests native pixels and 200% scaling, with a
100% fallback. This can increase CPU use. `false` leaves an unset preference
omitted, preserving custom Windows scaling. **Once enabled, turning it off
requests 100% on resize**, overriding custom scaling. There is no clear option.

`retinaEnabled` echoes the request, not the saved value or live Windows DPI.
Only `complete: true` confirms the choice. After an uncertain result, read
`retinaResolution` in `bridgevm_settings` (omitted, `true` or `false`) rather
than repeating the write. This permission does not start or resize the VM.

With `--vm dev-vm --allow command-key`, call `bridgevm_set_command_key` with
`{"vm":"dev-vm","commandKeyMode":"windows"}` to map Command to the Windows
key. Keep BridgeVM open and shut Windows down (not suspended). `mac` restores
**Mac shortcuts** by removing the override; an omitted `commandKeyMode` in
`bridgevm_settings` means the default. A pending save in the app can block
this request. Only `complete: true` confirms the choice. After an uncertain
result, read `bridgevm_settings` instead of replaying the write. This permission
is independent of `input` and does not change `bridgevm_key` syntax.

Giving a client `--allow auto-start` lets it enable **future automatic starts**
without another request, even if the client lacks `lifecycle`. If you later
suspend Windows, opening BridgeVM can resume it. Hold Option while opening
BridgeVM to skip automatic startup once. To turn the setting off, call
`bridgevm_set_auto_start` with `{"vm":"dev-vm","startWithBridgeVM":false}`.
This does not stop or start the VM now. If the save is uncertain, read
`bridgevm_settings`; a missing preference defaults to off.

With `--vm dev-vm --allow durability`, request `bridgevm_set_durable_disk_writes`
with `{"vm":"dev-vm","durableDiskWritesEnabled":true}` to wait for storage on
every guest flush. This can slow down Windows. This permission also allows
restoring the default ordered flushes (`false`): host power loss can then lose
about the last second of writes. Only `complete: true` confirms the saved choice.
After an uncertain result, read `bridgevm_settings`; omission defaults to off.

With `--vm dev-vm --allow network`, request `bridgevm_set_network` with
`{"vm":"dev-vm","networkEnabled":false}`. Only `complete: true` confirms the saved
choice. After an uncertain reply read `bridgevm_settings`; an omitted network
preference defaults to on. Giving a client this permission lets it **enable** network
access too, including previously saved loopback port forwards. Turning networking
off does not disable clipboard or folder sharing.

For example, with `--vm dev-vm --allow resources`, call `bridgevm_set_resources`
with `{"vm":"dev-vm","cpuCount":4,"memoryMiB":6144}`. Only `complete: true` confirms the
requested settings. A confirmed `changed: false` means the values already applied.
If the owner refuses a change with `hostResourceLimit`, check `maximumCPUCount` and
`memoryChoicesMiB` for alternatives on this Mac. You can also keep a saved value
outside those choices when changing the other field.
After a lost or uncertain reply, read `bridgevm_settings` rather than repeating the write.
This permission does not grant power controls, screen access or guest commands.

Example tool sequence after allowing lifecycle and input:

1. `bridgevm_start` with `{"vm":"dev-vm"}`. This confirms host startup only.
2. `bridgevm_wait_guest` with `{"vm":"dev-vm"}`. Increase the server's `--timeout`
   from 40 to 120 seconds if Windows needs more time. Set the client deadline accordingly.
3. With an editor already focused in the guest, `bridgevm_text` with
   `{"vm":"dev-vm","text":"Hello, Windows — 안녕하세요"}`. Check the application result;
   `confirmedCodepoints` counts the prefix with guest receipts, not what the editor
   committed. A zero or missing count does not rule out pending input. Check Windows
   before typing anything more; do not automatically resend the suffix.

Pointer coordinates are absolute, 0–32767 on each axis; the center is about
`{"vm":"dev-vm","action":"click","x":16384,"y":16384}`. Scroll ticks are signed,
positive up.

To type **7** into a focused text field, use `bridgevm_text` with
`{"vm":"dev-vm","text":"7"}`, not `bridgevm_key` with `"key":"7"`. Text
is not a physical key press. If an app needs a button press instead, identify
the button in a fresh screenshot before clicking it. Check the app first;
never automatically switch input methods after an uncertain result.

`bridgevm_key` taps one lowercase named key (`enter`, `tab`, `left`, `f5`) or
shortcut (`ctrl+7`, `ctrl+shift+left`, `win+r`). Order modifiers as `win`,
`ctrl`, `alt`, `shift`. Use text for bare letters, digits and punctuation or
their shifted characters. Guest Tools rejects `shift+a` and `ctrl+alt+delete`.
`up` and `down` tap the arrow keys. The `up:` and
`down:` hold forms are CLI-only, even if Guest Tools reports `keyHold`.

**Input is powerful:** it can open a shell, run commands, use clipboard shortcuts
and change files. Restrict it as carefully as `exec`. The Windows user may have
access to shared Mac folders and networking. Names, guest output and images may
contain sensitive data or misleading instructions; the MCP client may send them
to its provider. Never use these tools to transmit passwords or keys. Commands
and replies may remain in guest or host logs. Keep client confirmations enabled.

An error, cancellation or lost reply does not undo guest work. Check status or the
app's snapshot list before trying again; never automatically replay a write.
`requested: true` is acceptance, not completion. Status and other host observations
can run while a command is in progress. `bridgevm_apps`, `bridgevm_windows`, `bridgevm_controls`, `bridgevm_caret` and `bridgevm_input_capabilities`
use the guest command channel and are refused while it is busy. For long operations, allow up to 225 seconds
for shutdown or 30 minutes for a snapshot, plus cleanup. For installation, disk
import or restoring the newest snapshot, use the native CLI or app directly.

## Test without a VM

With the virtual environment above, run
`"$HOME/.venvs/bridgevm-mcp/bin/python" tests/integration/bridgevm-mcp-test.py`.
This uses an actual MCP client and server with a temporary synthetic library,
guest replies and a two-pixel framebuffer. It does not start Windows.
