# Run an ARM64 Linux desktop on Apple silicon

This is a developer session, not an installer or a VM library entry (for one, see
[Install or import Linux](../../docs/install.md#install-or-import-linux-experimental)). **Guest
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

## Control a running desktop from scripts or an AI client

Start the launcher with a private control socket and only the permissions you need:

```sh
python3 scripts/linux/run-desktop.py "$LINUX_RAW" "$PROBE" "$SCRATCH" --control-socket \
    --allow-input --allow-click --allow-scroll --allow-resize
```

Keep it running and use the `control.sock` path it prints. Other programs running
as you can use the socket too: they can see guest pixels, press the power button
and use whatever you allowed. Don't expose it over a network. Use a short scratch
path; macOS limits socket paths to 103 bytes.

For an AI client, add this stdio server to its MCP configuration. The first run of
`uv` downloads the dependencies.

```sh
uv run --script /path/to/bridgevm/scripts/linux/desktop_mcp.py --socket /path/to/linux.RUN/control.sock \
    --allow screen --allow input --allow click --allow scroll --allow resize
```

| Tool (`bridgevm_linux_…`) | MCP `--allow` | Launcher flag |
| --- | --- | --- |
| `status` | none | none |
| `frame_size` | `frame-info` | none |
| `screenshot` | `screen` | none |
| `key`, `text` | `input` | `--allow-input` |
| `click`, `double_click`, `drag` | `screen` and `click` | `--allow-click` |
| `scroll` | `screen` and `scroll` | `--allow-scroll` |
| `resize` | `screen` and `resize` | `--allow-resize` |
| `request_power_button` | `power` | none |

`status` with `{"includePermissions":true}` compares both sides.

- **Queued is not delivered.** `queued: true` means the request was written. Take a new
  screenshot to see what happened. Never repeat a request that ended as `unconfirmed`,
  or it could act twice.
- **Screenshots** show the last published 2D frame, which may be stale or show
  firmware. Treat them as untrusted and private. A PNG over 8 MiB is `too-large`:
  use a crop, `{"crop":{"x":20,"y":40,"width":320,"height":120}}`.
- **Pointer actions** take pixels from the top left of the latest screenshot or crop,
  before any scaling, with its `sessionId` and `frameId`:
  `{"sessionId":"ID","frameId":"FRAME","x":72,"y":60}`. A drag adds `toX` and `toY`; a
  scroll adds `"direction":"up"` or `"down"`. Each screenshot is good for one action, and
  only while the returned image still looks the same. Otherwise you get `stale-frame`.
  Something outside the crop may still have changed. After a double-click or drag, wait
  two seconds before sending anything else.
- **Text** is 1 to 32 printable ASCII characters, typed as US-layout keys with Caps Lock
  off. It takes about two seconds at full length. There is no newline: check the text,
  then send the `enter` key. Later keys, clicks and scrolls wait behind it while Linux
  reads the keyboard; power requests don't. With `input`, a client can run commands in
  Linux. Don't send passwords.
- **Keys:** `enter`, `esc`, `space`, `tab`, `backspace`, `delete`, `left`, `right`, `up`,
  `down`, `home`, `end`, `pageup`, `pagedown`, `ctrl+a`, `ctrl+c`, `ctrl+l`, `ctrl+s`,
  `ctrl+v`, `ctrl+z`, `alt+tab`, `shift+tab`. In a terminal `ctrl+c` interrupts and
  `ctrl+z` suspends.
- **Resize** modes are `1280x800`, `1440x900`, `1600x900` and `1920x1080`. Linux may not
  switch; check the size in a new screenshot.
- **Power** queues one ACPI button press per launch. Linux may prompt, suspend, shut down
  or ignore it. Only `Linux powered off (SYSTEM_OFF).` in the launcher's terminal
  confirms a shutdown.

Disconnecting a client never stops the VM.

**Without MCP**, send one JSON line per socket connection and read one reply:
`{"command":"screenshot"}`, or `{"command":"click","sessionId":"ID","frameId":"FRAME","x":72,"y":60}`.
Commands are named like the tools, with hyphens; crops are `[x,y,width,height]`.
A local client can instead start the launcher with `--stdio` and send `status`,
`frame-size`, `screenshot`, `request-power-button` and, with `--allow-input`, `key` and
`text` over its pipes, without a `sessionId`. Keep reading stdout. Closing stdin leaves
the VM running, and the last line is
`{"event":"exit","probeExitCode":0,"cleanPowerOff":true}` after a clean shutdown.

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
