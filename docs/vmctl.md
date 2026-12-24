# Control a development VM from the terminal

Use the native [`bridgevm app` CLI](app-cli.md) for saved VM inventory,
start, pause, resume, suspend, status, normal shutdown and powered-off snapshots. It asks the running
app to manage its own process; it does not click the app or open a VM window.
Start the installed app once first:

```sh
open /Applications/BridgeVM.app
/Applications/BridgeVM.app/Contents/Resources/target/release/bridgevm app list
```

For development and automated checks, `scripts/vmctl.py` adds Windows guest
commands, input, display-mode requests and 2D framebuffer capture. It needs
Python 3.9+, a current installed app and its guest agent. No Python packages,
Accessibility permission, screen recording permission, SSH server in Windows
or system clipboard access are needed.

An experimental Linux VM has no Guest Tools. `screenshot`, `frame-size`, `key`,
`text`, `pointer` and `resize` work there on the VM's own screen, keyboard and mouse.
`wait-guest`, `exec`, `put-file` and `get-file` need the distribution's `qemu-guest-agent` package; `exec` then
runs a `/bin/sh` script as root. On Fedora, SELinux limits what the agent's scripts may
read and write, so a script can fail where the same line works in a terminal.
Text is limited to printable ASCII, Tab and new lines, and needs the US layout in Linux.
The result says the input was sent, not what Linux did with it.

From the source checkout, substitute the exact ID returned by `list`:

```sh
python3 scripts/vmctl.py doctor --json  # Paired executable discovery, not VM health
python3 scripts/vmctl.py list --json
python3 scripts/vmctl.py settings MY_VM --json  # Saved preferences, not live state
python3 scripts/vmctl.py snapshot-list MY_VM --json  # Inventory, not a restore check

# Optional: with the app open and Windows shut down (not suspended), save both settings.
python3 scripts/vmctl.py set-resources MY_VM --cpus 4 --memory-mib 6144 --json

# Optional: save a startup display mode (not a live resize). Use auto to clear the override.
python3 scripts/vmctl.py set-resolution MY_VM --resolution 1920x1080 --json

# Optional: map the Mac Command key to the Windows key. Use mac for Mac shortcuts.
python3 scripts/vmctl.py set-command-key MY_VM --command-key windows --json

# Optional: don't automatically start or resume this VM when BridgeVM opens.
python3 scripts/vmctl.py set-auto-start MY_VM --auto-start off --json

# Optional: disable the VM's network adapter at next boot. Use on to re-enable it.
python3 scripts/vmctl.py set-network MY_VM --network off --json

# Optional: wait for every guest disk flush to reach Mac storage on the next boot.
python3 scripts/vmctl.py set-durable-disk-writes MY_VM --durable-disk-writes on --json

# Send PowerShell only if start and wait-guest both succeed.
python3 scripts/vmctl.py start MY_VM --json &&
  python3 scripts/vmctl.py --timeout 120 wait-guest MY_VM &&
  python3 scripts/vmctl.py exec MY_VM <<'PS'
Write-Output 'Guest command works'
Get-CimInstance Win32_OperatingSystem | Select-Object Caption,OSArchitecture
PS
```

`set-command-key` delegates once to `bridgevm app set-command-key ID --command-key mac|windows`.
Keep BridgeVM open and shut Windows down fully, not just paused or suspended.
This saves the Mac keyboard mapping for the next start. `windows` maps Command
to the Windows key; `mac` restores **Mac shortcuts** (for example, ⌘C sends
Ctrl+C). It sends no input and does not change the `key` command’s syntax.

The `bridgevm.app-set-command-key.v1` receipt echoes the requested `commandKeyMode`.
Only `complete: true` confirms it. `changed: false` on success means no write
was needed. The default `mac` removes the saved override, so `settings --json`
normally omits `commandKeyMode` for it. Clearing a redundant or invalid saved
value can still report `changed: true`. A pending Command key save in the app
can block even a matching request. If the result is uncertain, read `settings`
rather than repeating the write.

To let Windows draw the pointer, keep BridgeVM open, shut down Windows fully
and run `python3 scripts/vmctl.py set-hardware-cursor MY_VM --hardware-cursor off --json`.
This forwards once to `bridgevm app set-hardware-cursor`. The saved VM must
report `virtioDisplayDriverInstalled: true`. Use `--hardware-cursor on` to restore
the default Mac pointer. This clears the saved `hardwareCursor` override, so
removing even a redundant `true` can report `changed: true`. Only `complete: true`
confirms the save. If unsure, check `settings` instead of repeating the command.
A driver change applied at the next eligible 2D start takes effect after
another Windows restart. The command itself sends no input.

**Experimental Retina resolution:** Keep BridgeVM open and shut Windows
down fully, not suspended. The VM needs the signed 2D display driver with 3D
off. Check the saved preference first:

```sh
python3 scripts/vmctl.py settings MY_VM --json
python3 scripts/vmctl.py set-retina MY_VM --retina on --json
```

`set-retina` forwards once to `bridgevm app set-retina ID --retina on|off`.
It does not start the VM, resize a live display or observe Windows DPI. On an
eligible Retina resize, `on` requests native pixels and 200% scaling. Very large
windows and non-Retina displays fall back to 100%. This can use more CPU.

The `bridgevm.app-set-retina.v1` receipt has `scope: "saved-configuration"`,
`vmID` and the **requested** boolean `retinaEnabled`. Only `complete: true`
confirms the choice. `changed: false` on success means no write was needed.
A refusal can include `unavailableReason`. If `changed` is omitted, the outcome
is uncertain: read `settings` rather than repeating the request.

The saved field is `retinaResolution`: omitted leaves Windows scaling alone,
`true` enables Retina and `false` requests 100% on resize. Choosing `off` when
unset leaves it omitted. **After enabling Retina, `off` overrides custom Windows
scaling**; it does not clear the preference.

For a pending installation, `python3 scripts/vmctl.py install-status MY_VM --json`
reads the open app’s [installation status](app-cli-install.md) without starting
or cancelling anything. These native reports can include local paths and recent
installation logs. Keep them private; the [MCP tools](agent-control.md) omit them.

`start` confirms host startup, not Windows readiness. `wait-guest` polls only
`status --json` and follows the app and VM run identified by the first poll.
It exits 0 only when that run is connected and the app reports
`guestServiceStarted: true` for this boot. It never starts or resumes the VM
or sends a guest command. The deadline (default 40 seconds) includes the
status queries.

A pause, stopped or replaced run, unavailable status, or timeout returns a
nonzero exit code. Older apps that report only a connection cannot confirm
service startup, so `wait-guest` fails there; existing guest commands still
accept that connection. Success is a point-in-time observation, not a guest
health check. Each later command checks the current run independently.

## Machine-readable guest results

Add `--json` after `wait-guest`, `apps`, `launch-app`, `put-file`, `get-file`, `windows`, `controls`, `press-control`, `set-field`, `exec`,
`input-capabilities`, `caret`, `key`, `text`, `pointer`, `resize`, `frame-size` or `screenshot`.
Global options such as `--timeout` still
go before the command.

```sh
python3 scripts/vmctl.py --timeout 120 wait-guest MY_VM --json
printf '%s' 'Hello, Windows' | python3 scripts/vmctl.py text MY_VM --stdin --json
python3 scripts/vmctl.py screenshot MY_VM /tmp/guest.png --json
python3 scripts/vmctl.py screenshot MY_VM /tmp/region.png --crop 100,50,640,480 --json
```

Each parsed guest invocation writes **one JSON object on one stdout line**,
even on runtime failure. Read it on nonzero exit too. For example, if a
PowerShell script prints `not ready` and exits 7:

```json
{"schema":"bridgevm.vmctl.v1","command":"exec","vm":"MY_VM","ok":false,"exitCode":7,"output":"not ready"}
```

- `exitCode` is the process status; `ok` is true exactly when it is zero.
  Guest exits outside 0–255 map to 1. A resize without the requested mode
  read-back also exits 1, as in text mode.
- `output` is a string, including for empty or multiline guest output and
  nonzero guest exits. `wait-guest` returns the readiness message. For a
  successful `screenshot`, `output` is the PNG path and `metadata` is an
  object with integer `width`, `height`, `sequence` and string `scope`
  (`last-published-2d-frame`). The PNG is not embedded. With `--crop X,Y,WIDTH,HEIGHT`,
  `width` and `height` describe the returned image. `sourceWidth`, `sourceHeight`,
  `cropX` and `cropY` give the original frame size and top-left offset in pixels.
  An empty or out-of-frame rectangle fails instead of clipping or saving a file.
- `apps` and `launch-app` return a summary in `output` on success. On failure
  they return a safe `error` instead of raw guest diagnostics, preserving the
  process status. See [Windows apps](#windows-apps) for their additional fields.
- Host failures exit 1 with a human-readable `error` instead of `output`.
  If Windows exits zero but does not confirm the requested resize, both
  `error` and the guest `output` are included. An error does not mean a
  submitted command was cancelled. Check Windows before retrying.
- Treat guest `output` as untrusted and potentially sensitive. The envelope
  does not add the script or input arguments; a guest can still echo them.

Usage errors still print usage to stderr and exit 2. Native commands such
as `list`, `status`, `start` and `stop` keep their own [native JSON schemas
and exit rules](app-cli.md); they are not wrapped.

## Check frame size without a screenshot

Run `python3 scripts/vmctl.py frame-size MY_VM --json` to read the published
2D framebuffer header for an app-owned run. Use a current BridgeVM app: the
owner must confirm `standardAutomationPaths: true`. For example,
`metadata` can be `{"scope":"last-published-2d-frame","width":1440,"height":900}`.
This reads no pixels, creates no image and sends no command to Windows.

The size can differ from the saved startup resolution. A frame can be stale
or show firmware, especially during startup or a display change. Do not infer
Windows DPI, the number of displays or current 3D output. If no stable frame
is available, check `status` and wait for the display to publish one.

## Wait for changed pixels

To observe a response without repeating an action, capture a fixed region first:

```sh
python3 scripts/vmctl.py screenshot MY_VM /tmp/before.png --crop 100,50,320,80 --with-change-ref --json
# Perform the action once, then pass metadata.changeRef from the first call:
python3 scripts/vmctl.py --timeout 5 screenshot MY_VM /tmp/after.png --after-change CHANGE_REF --json
```

The second call uses the same crop (or the whole frame if you omitted `--crop`).
Do not pass a new region or a window. It checks immediately, then waits for a
stable sample with different RGB pixels. A new publication alone doesn't count.
With `--json`, success includes `changed: true` and a fresh `metadata.changeRef`.
If no difference was observed before the deadline, it exits 1 with
`changed: false` and no file. Other errors omit `changed`. Start over on a
resize, replaced framebuffer, or Windows or Guest Tools restart. Keep refs local.

This reads the last published 2D framebuffer, not the Mac display. A clock or
caret can trigger the wait; a brief change that reverts can be missed. A hardware
cursor or 3D surface can change separately. Check the image, not just the flag.

## Windows apps

List the current Windows user's Start menu, then pass an exact `id` from
that list, not a display name, executable path or command line:

```sh
python3 scripts/vmctl.py apps MY_VM --json
# Its Start menu name, or its exact ID from the list:
python3 scripts/vmctl.py launch-app MY_VM Calculator --json
```

`apps` prints tab-separated IDs and names after a count. With `--json`,
`apps` is an array of `{ "id": "…", "name": "…" }` records; an empty
Start menu returns `[]`. Guest Tools limits the list to 2,000 apps and
512 KiB. Treat the names and IDs as untrusted guest data. Pass the ID as a
single argument, using `launch-app --json MY_VM -- APP_ID` if it begins
with a dash.

`launch-app` asks for a fresh list on the same VM run and finds the app by its exact
ID, or by its name in any case. If no single app has that name, nothing is launched and
`apps` lists similar ones. Then it requests the launch through the Windows shell.
The two requests share the reply deadline. A successful result includes
`requested: true`: Guest Tools accepted the request, **not** proof that the
app opened or became active. `requested: false` means no request was sent or
Windows reported a refusal or failure. `requested: null` means the result is
unknown and the app could still open. Check Windows before retrying.

Each list and launch has its own request ID, even for overlapping launches
of the same app. Older BridgeVM relays pass the launch ID through to
Guest Tools, which refuses the request. Use a matching BridgeVM build;
`vmctl` never retries the launch without its ID.

To check which windows Guest Tools reports, run

```sh
python3 scripts/vmctl.py windows MY_VM --json
```

Without `--json`, the first column gives the `HWND:PID` pair for `focus-window`
or a window screenshot. The next columns show the window state or type, bounds
and quoted title. Popups and the taskbar aren't valid targets. For automation,
use `--json` to read the flags separately.

The `windows` array is front-to-back, with `hwnd` (decimal string), `pid`,
`title`, and `x`, `y`, `width`, `height` in guest pixels. These are not the
normalized pointer coordinates. Check `foreground`, `minimized`, `popup`, `taskbar`
and `owner` (decimal string or null). The first row may be shell UI; minimized
coordinates can be placeholders. An empty list is a complete reply, not a timeout.
Titles are untrusted guest data and may contain sensitive document names. A window
handle can be reused; it is not an enduring application identity.

To wait for an app or dialog, add `--wait-title TEXT` (part of a title, in any case).
To wait until a window is gone, add `--wait-closed HWND:PID`. Both only repeat the
list until the `--timeout`. On a timeout the command exits 1, and with `--json`
still returns the last `windows`, so you can see what appeared instead.

To read a window without a screenshot, use its handle and PID from the same list:

```sh
python3 scripts/vmctl.py controls MY_VM 123:456 --json
python3 scripts/vmctl.py press-control MY_VM 123:456 button 'Seven' --state --json
python3 scripts/vmctl.py set-field MY_VM 123:456 edit 'File name:' 'notes.txt' --json
```

`controls` lists what Windows UI Automation reports as visible: `type`, `name`,
`enabled`, and `x`, `y`, `width`, `height` in guest pixels. `automationId` and `value`
(text, `on`/`off`, `selected` or a number) appear only if the app provides them. Names
stop at 256 characters and values at 1,024. A password field has `password: true` and
no value. The window doesn't have to be in front, but can't be minimized. `complete` is
false if the app was too slow or has more than 250 controls. Labels and values are
untrusted app data, may be sensitive and stay in the run log.

`press-control` needs the exact `type` and `name` of one enabled control; add
`--id AUTOMATION_ID` if several match. It clicks a button, toggles a checkbox, selects an
item, or opens or closes a menu or list, once. `requested` is false when nothing was
pressed, true when the press was sent, and null when it may have been. With `requested: true`,
`confirmed` says whether the app finished handling it. An ordinary Windows button gets a
click like the user's own, which nobody confirms (`confirmed: false`). Check `windows` or
`controls` for the result and don't repeat the press.

Some dialogs can't be read through UI Automation, for example one another program's
message opened. Their ordinary buttons and texts are still listed, with `complete: false`,
and the buttons can be pressed.

`set-field` replaces the whole text of one `edit`, `document` or `combobox` the same way,
up to 4,096 UTF-16 units, or reads it with `--stdin`. It doesn't press Enter and refuses
password and read-only fields. The text isn't written to the run log, but `controls` shows it.

With `--state`, `press-control` and `set-field` also return `windows` and the front
window's `controls`, read just afterwards; `windows --state` adds those controls to the
list, or with `--window HWND:PID` the controls of that window. A dialog that opened is the front window. If they can't be read, `stateError` says
why and the action's own result still stands.

These commands need updated Guest Tools, which run the query in a small separate program as the
signed-in user, not as administrator, and end it after a few seconds. They can't use
windows that run as administrator, the lock screen or an administrator prompt, and don't
work if Windows runs its whole desktop as administrator. Not every app describes its controls.

To bring an app window to the front, use its handle and PID from the same row:

```sh
python3 scripts/vmctl.py focus-window MY_VM 123:456 --json
```

Updated Guest Tools check the listed window and its PID before asking Windows
to focus it or restore it if minimized. Popups and the taskbar aren't targets.
Success requires observing it as the sole foreground window, not minimized.
`requested` is false if already in front, not sent or refused; true on observed
success after a request. A null value means the request may still take effect.
Check `windows` again rather than resending. Windows can refuse focus, and
another user or client can change it immediately. In App Windows mode this
can also bring the corresponding Mac window forward.

On a **single primary display**, crop the desktop to a foreground app window.
Replace the example handle and PID with values from the same row of `windows`:

```sh
python3 scripts/vmctl.py screenshot MY_VM /tmp/app.png --window 123:456 --with-run-ref --json
```

Use `--window HWND:PID` instead of `--crop`. This requires running Guest Tools.
The window must be fully inside the frame, not minimized, a popup or the taskbar.
The CLI checks foreground identity and bounds before and after capture. It returns
`metadata.window` (`hwnd` and `pid`) alongside the usual crop metadata. This is a
desktop crop, not a private window image: overlapping content may be visible.
Checks are not atomic and cannot guarantee fresh pixels or detect every focus
change. Multiple displays can give the wrong crop.

To recheck a window before input, add `--expect-window HWND:PID:X,Y,WIDTH,HEIGHT`
to `pointer` with both `--pixels` and `--expect-run` (below). Use the saved crop
origin and size, the **source** frame dimensions and an absolute pixel inside
the crop. This requires **updated Guest Tools**. Windows checks foreground,
process, bounds and which top-level window is under the pixel just before
inserting the input. If Windows identifies a different top-level window there
(such as a separate menu or drop-down), the request is refused. This check
can miss disabled overlays, isn't atomic and can't confirm app delivery.
Each window operation shares one `--timeout` across its checks. If a click is
unconfirmed, check Windows rather than resending it.

## Copy a file in or out

```sh
python3 scripts/vmctl.py put-file MY_VM ~/Documents/notes.txt --json
python3 scripts/vmctl.py get-file MY_VM 'C:\Users\Public\Documents\result.txt' /tmp/result.txt --json
```

`put-file` copies to the Windows user's desktop, as dropping the file on the VM
window does. It never replaces a file: `file.name` is the name Windows used,
such as `notes (2).txt`, or null with an app too old to report it. `get-file`
copies one file, not a folder, to a new Mac path and keeps the macOS quarantine
mark. File contents don't go into the run log. Use a longer `--timeout` for
large files. If `put-file` times out, the file may still arrive: check the
desktop before copying again.

In a Linux VM both need `qemu-guest-agent`. `put-file` saves to the desktop, or else the
home folder, of the user signed in at the screen, as that user. If nobody is, or Linux
doesn't allow it, the file goes to `/var/tmp/bridgevm`, where every Linux user can read
it. `file.folder` and `file.name` give the full path. `get-file` reads as root.

## Guest commands and input

`python3 scripts/vmctl.py input-capabilities MY_VM --json` asks Guest Tools
what it supports without inserting input or running a PowerShell command.
On success, `inputCapabilities` contains `version` (3), `actions` (`text`,
`key`, `pointer`), `maxPayloadBytes` (65536 per request) and boolean `flags`:
`shiftEnterSpace`, `ctrlShiftChords`, `modifierChords`, `printScreen`,
`keyHold`, `scrollUnits`, `pointerModifiers`, `middleButton`, `xButtons`
(back and forward), `doubleClick`, `relativePointer`, `physicalKeys`, `caret`, `queuedTextDispatch` and `drag`. False
means not reported. Unknown extensions are ignored. This does not test focus, a
particular key combination or whether an app will accept input.

`python3 scripts/vmctl.py caret MY_VM --json` asks for the text caret on the
Windows user desktop. It requires a running VM whose app reports Guest Tools
service startup and sends one `CARET` query. Success returns `caret` as a rectangle
such as `{"x":120,"y":340,"width":0,"height":18}` in physical Windows
virtual-desktop pixels. Width can be zero. `"caret":null` means Guest Tools
explicitly reported none; it can also mean the application did not respond.
Missing support, a malformed reply or an observed restart is an error, not
`null`. There is no fallback or retry. This does not read text or the screen,
insert input, identify the focused control or check the secure desktop. The
position may already be stale; it is not a screenshot or a verified click target.

Other examples:

```sh
python3 scripts/vmctl.py status MY_VM --json
python3 scripts/vmctl.py exec MY_VM --file /absolute/path/check.ps1
python3 scripts/vmctl.py key MY_VM win+r
python3 scripts/vmctl.py text MY_VM 'notepad.exe'
python3 scripts/vmctl.py key MY_VM enter
python3 scripts/vmctl.py pointer MY_VM click:16000x16000
python3 scripts/vmctl.py pointer MY_VM rightclick:16000x16000
python3 scripts/vmctl.py resize MY_VM 2560x1600
python3 scripts/vmctl.py screenshot MY_VM /tmp/guest.png
# Pause keeps the VM in memory. Check status after each request.
python3 scripts/vmctl.py pause MY_VM
python3 scripts/vmctl.py status MY_VM
python3 scripts/vmctl.py resume MY_VM
python3 scripts/vmctl.py status MY_VM
python3 scripts/vmctl.py stop MY_VM --json
```

For a game that reads mouse movement, `pointer MY_VM moveby:40,-10` moves by mouse
counts, right and down positive, up to 32767 each. Use `here` in place of the
position to click or scroll without moving: `press:here`, `release:here`,
`scrollunits:120,0@here`. Both need the `relativePointer` flag. With
`physicalKeys`, `key MY_VM down:w` holds a letter, digit or punctuation key until
`key MY_VM up:w`; always send the `up:`. Some games ignore injected input.

By default, pointer coordinates span the Windows primary display from 0 to
32767 on each axis. With a single primary display, use `--pixels WIDTHxHEIGHT`
for a zero-based pixel in the **uncropped** screenshot, measured from the top
left. Add the crop origin if you measured a point inside a crop. For example:

```sh
python3 scripts/vmctl.py screenshot MY_VM /tmp/view.png --with-run-ref --json
# After inspecting the image, use its full dimensions and metadata.runRef:
python3 scripts/vmctl.py pointer MY_VM click:37x51 --pixels 1280x800 --expect-run RUN_REF --json
```

Pixel input supports `move`, `click`, `doubleclick`, `rightclick` and `middleclick`.
The tool checks the frame size before dispatch. Current Guest Tools must also
confirm a single active Windows display with matching primary resolution. Older tools reject
this form; there is no automatic fallback. The optional `--expect-run` checks
the app and VM process and looks for guest restart markers since capture.
These checks cannot guarantee that displayed content is still current.
Inspect the result rather than automatically repeating a click.

To check double-click support without sending input, look for
`inputCapabilities.flags.doubleClick: true` in `input-capabilities --json`.
Guest Tools built the four mouse events in order without inserting them.
Version 3 alone doesn't establish support. Older builds can handle a double-click
without reporting the flag. This check doesn't verify display or window guards.

For a left double-click, use `pointer MY_VM doubleclick:16000x16000` or
replace `click` with `doubleclick` in the pixel example. Updated Guest Tools
insert four events (down, up, down, up) at the same point in one `SendInput`
batch. No modifier suffix or second-display prefix is accepted. With
`--expect-window`, the hit check runs before the batch, not between clicks.
**The first click may change the target of the second.** `insertedEvents: 4`
in `--json` confirms the insertion receipt, not that the app recognized or
handled a double-click. Check a new screenshot. The CLI never falls back to two
clicks on older Tools or replays uncertain or partial input.

To drag with the left button, name the first and last pixel of one screenshot:

```sh
python3 scripts/vmctl.py pointer MY_VM drag:200x120,640x120 --pixels 1280x800 --expect-run RUN_REF --json
```

This selects text or moves a slider or window. `--pixels` and `--expect-run` are
required. Older Guest Tools refuse a drag without sending any input. The display check applies as for a click, and `--expect-window`
checks the window under the **first** pixel only. The last pixel can be elsewhere.
Guest Tools presses, moves in 12 steps and releases; the pauses alone take about a
third of a second.
No step starts more than 1.5 seconds after the press. If a move fails or Windows
stalls, the drag ends where it is and Guest Tools tries up to three times to
release the button. `insertedEvents: 14` confirms insertion only. Dropping
something can move or delete files. If the error says Windows may still hold
the button, check Windows first. `pointer MY_VM release:XxY` lifts it, but drops
whatever is being dragged at that point, so choose a safe one. It takes 0..32767
coordinates, not pixels. The CLI never repeats a drag.

`text` sends Unicode through the guest agent without using the clipboard.
Supply either a literal argument or `--stdin`, not both. `--stdin` reads UTF-8
through EOF without putting the text in the argument list. It preserves a
leading BOM, CRLF, whitespace and trailing newlines; use `printf '%s'` when
no final newline is wanted. The same 1–65,536 UTF-16 code unit limit applies
to both sources. For a literal starting with `-`, use
`python3 scripts/vmctl.py text --json MY_VM -- '--example'`.

With a current agent and compatible ARM64 editor, it dispatches text on the
focused editor thread after earlier queued keys. A writable RichEdit control
(Windows 11 Notepad, RichEdit 5) takes one undoable selection replacement per
request; other compatible controls receive Unicode character messages. Each
request carries up to 64 KiB of UTF-8 without splitting a Unicode scalar or a
CRLF pair. Older agents and unsupported editors retain receipt-paced
codepoints. That path can still corrupt long commits in some Windows apps.
The whole operation shares one reply deadline, and an unknown result is never
automatically replayed. If a Windows or Guest Tools restart is observed during
the operation, the CLI stops instead of continuing in a new session. This does
not lock focus or undo input already sent. A receipt read together with a
restart is not counted. After text validation, `--json` includes
`confirmedCodepoints` on success and failure, including a timeout after a
confirmed prefix. This counts Unicode codepoints, not UTF-16 units or
visible characters. It does not prove what the application consumed. An
unconfirmed request may still take effect. Check Windows before retrying so
you don't duplicate text.

Use `text MY_VM 7` to type a digit, not `key MY_VM 7`. Text sends characters,
not physical key presses. `key` taps a lowercase named key (`enter`, `space`,
`left`, `f5`), a modifier (`win`) or a shortcut (`ctrl+7`, `win+r`). Use
modifiers once each in `win`, `ctrl`, `alt`, `shift` order, as in
`ctrl+shift+left`. Letters, digits and punctuation need a non-Shift modifier
in a shortcut (`ctrl+minus`); use `text` for literal characters, including
uppercase letters. Guest Tools cannot send `ctrl+alt+delete`.

`up` and `down` tap arrows. With `keyHold` support, the CLI also accepts
`down:ctrl` and `up:ctrl` as separate requests. Pair each hold with a release
of the same action; a held modifier can affect later input. Prefer a single
shortcut when possible. Both `key` and `pointer` require a matching receipt
for the full event count. This confirms insertion, not application handling.
Check Windows after uncertain input; never automatically resend or substitute
text for a failed key request.

`exec` runs PowerShell as the existing guest agent user, with that user's
permissions. `--file` reads UTF-8 with or without a BOM and preserves line
endings, including those inside strings. The exit code goes back to the shell (unsupported exit values
map to 1). Commands and their output remain in the VM's local run log, so do
not use it to transmit passwords or keys. `--timeout 120` before the command
extends the default 40-second reply wait. A timeout does not cancel guest work
and never resends it automatically.

Current Guest Tools use a private console with UTF-8 output for these requests.
Older versions can replace non-ASCII output with question marks. The reply
combines stdout and stderr. PowerShell's progress records are left out.
A native utility that writes another encoding can still produce garbled text.

Windows' `cmd.exe` command-line limit also bounds encoded PowerShell source.
For a larger script, copy it through the shared folder and invoke that guest
path from a short command. Replies over 8 MiB are refused; write large results
to the shared folder instead.

Guest operations require one live app-owned own-HVF run whose saved
configuration still matches. If Advanced Controls uses different disk, firmware,
evidence or control paths, a current app reports `standardAutomationPaths: false`.
Commands that use those files refuse the run rather than reading a previous frame
or writing to the wrong channel. Older apps omit this check: use the saved paths.
The tool checks the run identity before writing
and after receiving a reply, and reads only new command-specific output.
When the app reports a paused VM, the tool does not queue new guest commands,
input or display changes. Choose **Resume** in BridgeVM first. You can still
capture the last frame. Older apps do not report a pause; a pause after a
command is sent does not cancel it.
It uses the existing local `hvf.ctl` developer channel, not a new network
listener. Start/stop retain the native CLI's ownership and cleanup behavior.
This is a source-checkout developer tool, not an additional packaged app API.

Screenshots read the last complete published **2D** framebuffer using its
sequence guard and save a new PNG without overwriting another file. They do
not capture the Mac desktop, app chrome or hardware cursor, and a published
frame can be stale or black if the guest display is asleep. A successful
capture is not a guest-health or display-correctness check. 3D/IOSurface
capture is outside this command. `resize` updates the VMM's display geometry
and asks Windows to use it, following the same channel as the app window.
It can resynchronize the display after a guest restart while the VM window
was closed. The app also reapplies an explicit saved startup resolution after
guest restart when no display window has been laid out. Once a window opens,
its size and Retina scale take precedence. Live resizing needs the guest display
driver. If BridgeVM rejects the size, check the driver and requested dimensions,
or shut down Windows and use `set-resolution` for the next start. A timeout is
not a refusal: check the display before making another request.

Optional short command, from the source checkout:

```sh
chmod +x scripts/vmctl.py
mkdir -p "$HOME/.local/bin"
ln -s "$PWD/scripts/vmctl.py" "$HOME/.local/bin/bvctl"
bvctl status MY_VM --json
```

The chosen directory must be on PATH. Existing destinations are not replaced.
Use `--bridgevm /absolute/path/to/bridgevm` for another installed package and
`--library /absolute/library/path` for a library already managed by that app.
Keep these global options before the command. See `--help` for all commands.
