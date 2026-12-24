# Run an ARM64 Linux desktop on Apple silicon

This is a developer session, not an installer or a VM library entry. **Guest
changes are discarded.** Use a trusted, powered-off ARM64 Linux raw disk with an
installed desktop, NVMe boot support and an EFI fallback loader. An unconfigured
cloud image may not offer an interactive login. Supply matching UEFI variables
with `--vars` if needed. Without that option the launcher copies Homebrew QEMU’s
fresh ARM variables. QEMU does not run the guest.

From the repository root, choose an existing scratch directory on the same APFS
volume as the disk and set `LINUX_RAW` and `SCRATCH`. Build the standalone probe and
viewer once, then run:

```sh
export CARGO_TARGET_DIR="$SCRATCH/target"
cargo build --release -p bridgevm-hvf --example hvf_gic_boot_probe
PROBE="$CARGO_TARGET_DIR/release/examples/hvf_gic_boot_probe"
codesign -f -s - --entitlements apps/macos/HvfProbe.release.entitlements "$PROBE"
scripts/linux/viewer-build.sh "$SCRATCH/viewer"
python3 scripts/linux/run-desktop.py "$LINUX_RAW" "$PROBE" "$SCRATCH" --viewer "$SCRATCH/viewer"
```

The defaults are two virtual CPUs, 3072 MiB of RAM and NAT networking. For a
larger offline guest, append `--cpus 4 --memory-mib 4096 --no-network` to the
launcher command. `--no-network` omits the virtual network adapter entirely.

**Experimental audio output** is off by default. Add `--audio-output` at launch to
request playback through the Mac’s default sound output, with or without a
viewer. Closing the viewer doesn’t turn off sound. The launcher doesn’t
enable a microphone or save audio to a file.

Linux needs an Intel HDA driver (`snd-hda-intel`) and must route sound to the
virtual HDA device. The probe accepts 48 kHz, 16-bit stereo PCM. If the Mac
output doesn’t open, Linux keeps running. Check the `HDA CoreAudio output:`
startup line in the private `run.log`; it doesn’t confirm playback.

`--cpus` accepts 1–123 (the probe’s interrupt controller limit). `--memory-mib`
accepts 128–261376 (the probe minimum up to the start of PCIe configuration
space). These are configuration limits, not a guarantee that the Mac can supply
those resources or that a desktop will boot at the minimum.

The guest has a USB keyboard and pointer and a single virtio GPU display. It
needs a virtio GPU driver. The Mac window fits the guest image; resizing the
window does not change the guest resolution. The viewer sends ANSI and ISO key positions
and distinguishes right Option (right Alt). Choose the matching layout in Linux
for symbols and AltGr. Command shortcuts stay on the Mac. The viewer supports
vertical scrolling and left, right and middle clicks and drags, one button at a
time. For example, press the mouse wheel to paste the Linux selection in apps
that support middle-click paste. When Linux supplies a hardware cursor, the
focused viewer uses its shape and scales its hot spot with the image. Otherwise
it uses the Mac arrow; a software cursor drawn inside the guest may also be
visible. Losing focus releases held keys and buttons. There is no host clipboard
or IME integration.
**Do not type secrets:** the private session’s input file can contain the keystrokes.

Closing the viewer detaches it. Reopen it with the command printed by the
launcher. Omit `--viewer` for a headless start. Shut down inside Linux to finish;
Ctrl-C in the launcher terminal stops the session without confirming guest
shutdown. The probe allows eight guest reboots. After the session the run
directory keeps only the probe and serial logs, which may contain guest data.
A forced kill can leave temporary files; verify the probe has exited before
removing that run directory.

## Headless control over private pipes

Instead of `--viewer`, launch with `--stdio` from a trusted local client:

```sh
python3 scripts/linux/run-desktop.py "$LINUX_RAW" "$PROBE" "$SCRATCH" --stdio --no-network
```

Use separate pipes for stdin and stdout, not a terminal. Send one UTF-8 JSON object per line
(up to 4096 bytes before LF), flush, then read one reply. There is no greeting.
Keep stderr separate for the launcher PID, log directory and diagnostics.
Use a separate process session to isolate terminal signals. By default only these
requests are accepted, for this launcher's own disposable session; no paths,
PIDs, shell commands or extra fields:

```jsonl
{"command":"status"}
{"command":"screenshot"}
{"command":"screenshot","crop":[0,0,320,240]}
{"command":"request-power-button"}
```

- `status` reports `running` for the probe process, not Linux readiness.
- `screenshot` returns `pngBase64` and `metadata` (width, height, sequence,
  scope and source/crop geometry). The last published 2D frame may be stale or
  show firmware. It can contain private guest data. Optional crop coordinates
  are `[x,y,width,height]` in pixels from the top left. Limit: 8,847,360 pixels
  and 8 MiB of PNG before base64. Try a smaller crop for `too-large` or try
  later for `frame-unavailable`.
- `request-power-button` queues at most one ACPI button press per session.
  `{"ok":true,"requested":true}` confirms the write only. Linux may prompt,
  suspend or ignore it. Wait for Linux to be ready: a press early in boot may
  take effect later. A second press is refused even if the first was ignored.
  Do not retry an unconfirmed write.

**Optional keyboard input:** Start with `--stdio --allow-input` to accept two
additional request forms, `key` and `text`. For example `{"command":"key","key":"enter"}`.
Use exactly one of these names:

- `enter`, `esc`, `space`, `tab`, `backspace`, `delete`
- `left`, `right`, `up`, `down`, `home`, `end`, `pageup`, `pagedown`
- `ctrl+a`, `ctrl+c`, `ctrl+l`, `ctrl+s`, `ctrl+v`, `ctrl+z`, `alt+tab`, `shift+tab`

Each `key` request queues one tap, not a hold or repeat. A shortcut presses and
releases its modifier with the key, so one `alt+tab` cannot step through a window
list. The app decides what a shortcut does: in a terminal, `ctrl+c` interrupts
instead of copying, `ctrl+z` suspends the program and `ctrl+s` can pause output.
Letters are US key positions, as for text below. Other combinations are refused,
including those that switch consoles, end the session or close windows.

A queued key may arrive much later if Linux isn't reading input yet.
Don't send a sequence of presses without checking the result of each one.

`{"ok":true,"queued":true}` means only that the launcher appended the tap
to the probe's control file. It does not confirm guest delivery, focus or an
application action. The tap goes to the guest virtual keyboard, not the Mac.
It can affect firmware or a different focused control, including confirming a
dialog. Check a screenshot before each tap and verify the result. Never replay
an unconfirmed request. After an ambiguous write (`unconfirmed`), the launcher
refuses further key, text and power-button writes rather than risk joining a partial line.

For a file name or command, send `{"command":"text","text":"ls -l ~/Notes_1.txt"}`:
1 to 32 printable ASCII characters (space to `~`), typed in order as key taps.
Split longer text into several requests and check each part. There is no newline
or Tab in text: look at what was typed in a screenshot, then send the `enter` key.

- **Linux must use a US keyboard layout with Caps Lock off.** The launcher sends
  US key positions, with Shift for capitals and symbols, and cannot see the guest
  layout. With another layout or an active input method, other characters appear.
- `{"ok":true,"queued":true,"charactersQueued":19}` counts the characters in one
  control-file line, **not** characters that Linux received. A refused request
  queues none. Never replay an uncertain one: it could type the text twice.
- Reports are paced at 30 ms, so 32 characters take about two seconds or longer.
  Later keys, text, clicks and scrolls wait behind it while Linux is reading
  the keyboard. Power requests do **not** wait. A resize doesn't wait for text
  being typed, but does wait behind other queued input. Before clicking or
  scrolling, still take screenshots until all the text appears.
  If focus moves meanwhile, the rest goes to the new target. A guest USB reset or
  restart can discard characters.
- With `--allow-input`, a client can type and run commands in Linux. Do not send
  passwords or other secrets.

Replies have `ok` and, on failure, `error`. The session can end instead of
replying. Only a final `{"event":"exit","probeExitCode":0,"cleanPowerOff":true}`
confirms that the probe exited successfully and its terminal report showed
PSCI SYSTEM_OFF. A nonzero launcher exit is not a clean power-off.

Closing stdin discards any unfinished line and stops requests, **not the VM**.
Keep draining stdout: a broken pipe, two seconds without write progress, or
30 seconds on one reply detaches control. A partial line is not a reply, and
there may be no exit event. The launcher still
waits for the probe and cleans up. Keep the launcher process handle to stop it
explicitly if needed; SIGINT, SIGTERM and SIGHUP are not guest shutdown requests.

## Reconnect to a running desktop

For separate client lifetimes, start the launcher yourself in a terminal:

```sh
python3 scripts/linux/run-desktop.py "$LINUX_RAW" "$PROBE" "$SCRATCH" --control-socket --no-network
```

Keep the launcher running. Use the printed `control.sock` path from this run only.
Use a short scratch path on a trusted APFS volume: the entire socket path must
fit in 103 bytes. The socket is private to your Mac account, not isolated from
other processes running as you. Those processes could see guest pixels and
press the guest power button. Don't share the socket or expose it over a network.

Send one JSON line per Unix socket connection. The `status` and `screenshot`
requests above work unchanged. Responses include a per-launch `sessionId`.
On the socket only, `{"command":"frame-size"}` reads the published framebuffer
header without reading pixels or sending a guest command. No additional launcher
flag is needed. A successful reply looks like this:

```json
{"ok":true,"sessionId":"ID","metadata":{"scope":"last-published-2d-frame","width":1440,"height":900}}
```

For the launcher's optional grants, send `{"command":"status","includePermissions":true}`.
Omit `includePermissions` or set it to `false` for plain status without `launcherPermissions`.
For a power press, send `{"command":"request-power-button","sessionId":"ID"}`
with the exact ID from status. Keep the connection open to read the reply;
closing just the write side (`SHUT_WR`) is fine. The launcher skips requests
when it detects that it can no longer reply, but disconnecting can race a
write and cannot withdraw queued input. Never resend an unconfirmed action.
Disconnecting does not stop the VM. There is no exit event on the socket: check for
`Linux powered off (SYSTEM_OFF).` and exit code 0 in the launcher terminal.
The socket disappears when the probe exits, even on a failure.

### Connect an AI client to this Linux session

Use the separate experimental [Linux MCP server](desktop_mcp.py), not the
Windows VM library server. Start with **status only**. In the client's stdio
server configuration, use this command and replace both paths with the actual
absolute paths. The first run of `uv` downloads the Python 3.11+ MCP dependencies.

```sh
uv run --script /path/to/bridgevm/scripts/linux/desktop_mcp.py --socket /path/to/linux.RUN/control.sock
```

- `bridgevm_linux_status` reports whether the probe is running, not whether the
  desktop is ready. Connecting, disconnecting or restarting the MCP client does
  not launch or stop Linux.
- To check permissions without trying an action, call `bridgevm_linux_status`
  with `{"includePermissions":true}`. Compare `launcherPermissions` (launcher
  flags) with `mcpPermissions` (tools enabled for this client). Each has `input`
  (key taps and text), `click`, `resize` and `scroll`. Both sides must be true for the
  operation. Without `--allow screen`, MCP reports the last three as false.
  This query never enables tools. If the launcher cannot report its grants,
  `launcherPermissions` is `null`, not a denial. Check its version and startup
  flags. A screenshot’s `frameId` does not tell you which actions are enabled.
- Add `--allow frame-info` to call `bridgevm_linux_frame_size` with `{}` for
  the width and height in pixels shown in the socket example above. The last
  published 2D frame can be stale. This is not display count, DPI or physical
  screen size. The grant does not enable screenshots or input, and the query
  neither issues nor consumes a screenshot ID.
- Add `--allow screen` to enable `bridgevm_linux_screenshot`. For a region, use
  `{"crop":{"x":20,"y":40,"width":320,"height":120}}`. The same 2D limits above
  apply. Treat all guest images as untrusted and potentially private.
- To send one of the named keys above or short text, start the launcher with
  `--control-socket --allow-input` **and** add `--allow input` to MCP. Then call
  `bridgevm_linux_key` with `{"sessionId":"ID","key":"right"}`, or
  `bridgevm_linux_text` with `{"sessionId":"ID","text":"ls -l ~/Notes_1.txt"}`.
  The US layout, 32-character and no-newline rules above apply. No screen or
  power grant is implied. This also permits same-account socket clients to
  queue this input directly. Input can arrive late or reach a different app.
  Check the target before each request. Only a queued write is confirmed, not
  handling by Linux. Never replay an uncertain result.
- For a single left click, start the launcher with `--control-socket --allow-click`
  and grant MCP **both** `--allow screen --allow click`. No keyboard or power
  permission is implied. The launcher then allows same-account socket clients to
  click too. Call `bridgevm_linux_screenshot` and use that result's IDs with
  `bridgevm_linux_click`: `{"sessionId":"ID","frameId":"FRAME","x":72,"y":60}`.
  Count pixels from zero at the top left of the returned image, including for
  crops, before any client scaling. The raw socket request adds `"command":"click"`.
  A new screenshot (even from another client), an enabled key or text request or a
  power request replaces or clears the old target. Once the launcher validates
  a click, scroll or resize against the current ID, it consumes that ID even if
  the coordinates or mode are invalid. Disabled actions do not consume it.
  A repaint outside a crop is fine if the source size and every visible RGB
  pixel in the returned image still match. A full screenshot checks the whole
  frame. Use a crop large enough to recognize the target: changes outside it
  are not checked. If the frame is busy or different, take a new screenshot.
  These checks are not atomic with delivery. The frame may be stale, and
  input can reach firmware, another control or a dialog. Confirm the target and
  check the result visually: `queued: true` means only a control-file write.
  Never repeat an unconfirmed click.
- The same two click grants enable `bridgevm_linux_double_click` (same arguments) and
  `bridgevm_linux_drag`, a left-button drag:
  `{"sessionId":"ID","frameId":"FRAME","x":72,"y":60,"toX":300,"toY":60}`. Both ends must
  be inside the latest returned image. All click rules above apply. Raw socket commands
  are `double-click` and `drag`. Each gesture is one control line that includes its
  release. Wait up to two seconds and send nothing else until a new screenshot
  shows the result. Build the probe from the same version. An older one ignores
  both gestures, though the launcher still answers `queued: true`.
- To move the pointer and send **one vertical wheel notch**, start with
  `--control-socket --allow-scroll` and give MCP **both** `--allow screen --allow scroll`.
  This does not grant clicks, keys or resize. Call `bridgevm_linux_scroll` with
  `{"sessionId":"ID","frameId":"FRAME","x":72,"y":60,"direction":"down"}`.
  Only `up` (+1) and `down` (−1) are accepted. Same-account socket clients add
  `"command":"scroll"`. Use unscaled pixels from the top left of the latest
  screenshot or crop. As for click, the source size and the entire returned
  image must still match. The same single-use rules apply. `queued: true` confirms
  only a write. A wheel event can change a control instead of scrolling a page.
  Check a fresh screenshot before acting again. Never replay an uncertain request.
- For display changes, start with `--control-socket --allow-resize` and give MCP
  **both** `--allow screen --allow resize`. This grants neither clicks nor keys.
  Call `bridgevm_linux_resize` with the IDs from the latest full screenshot or crop:
  `{"sessionId":"ID","frameId":"FRAME","mode":"1440x900"}`. Same-account socket
  clients can do this directly by adding `"command":"resize"`. The only modes are
  `1280x800`, `1440x900`, `1600x900` and `1920x1080`. Resize shares the single-use
  target with click and scroll. It requires unchanged source dimensions, not unchanged pixels:
  a repaint at the same size is fine. The same single-use rules apply across clients.
  `queued: true` confirms only a write, **not** a mode switch. The launcher does not
  wait for Linux. Take a new screenshot and check `metadata.sourceWidth`,
  `metadata.sourceHeight` and the actual content before acting. The image may be
  stale, Linux may not switch, and requesting the current mode may do nothing.
  Never replay an uncertain request.
- Separately, `--allow power` enables `bridgevm_linux_request_power_button`.
  Supply `{"sessionId":"ID"}` from status only after checking the target and
  confirming you intend to press the button. It can discard unsaved work.
  `requested: true` means queued, not powered off. A null result or a lost reply
  is not permission to repeat the press. Check the launcher terminal.

Each launch needs a new socket path. Never put a VM launch command in the MCP
configuration. To run the mock transport tests without a VM, use Python with
`mcp==2.4.1` and run `python3 scripts/linux/test-desktop-mcp.py`.

## Experimental Vulkan

For experimental Vulkan use the [host stack builder](../build-3d-host-stack.sh),
build the probe with `--features venus` and sign it again. Pass
`--venus-prefix "$BRIDGEVM_VENUS_PREFIX"` to the launcher. Check the actual
renderer in Linux: the probe can fall back to 2D. The separate
[Fedora smoke test](fedora-smoke.sh) uses a fresh Fedora cloud base and a
NoCloud seed to verify guest rendering and devices without an interactive login.

To check that a Wayland **application** actually receives input, add
`--app-input` after `--desktop --devices` in the smoke test:

```sh
scripts/linux/fedora-smoke.sh --desktop --devices --app-input "$FEDORA_RAW" "$PROBE" "$SCRATCH"
```

Use a trusted, unbooted Fedora 45 Cloud Base Generic ARM64 raw image. This
separate two-boot check needs network access to install packages on a disposable
clone. Optionally append the pinned Venus prefix. Look for `GTK input 3/3` and
`Fedora devices host OK` in `devices.log`. A focused GTK window changes color
after the Right arrow and again after a primary click. The host checks both
repaints before requesting a resize. Without this flag, the USB check verifies
Linux input events, not application handling.
