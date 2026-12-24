# BridgeVM

[![CI](https://github.com/Ketchio-dev/bridgevm/actions/workflows/ci.yml/badge.svg)](https://github.com/Ketchio-dev/bridgevm/actions/workflows/ci.yml)
[![Security and quality](https://github.com/Ketchio-dev/bridgevm/actions/workflows/security-quality.yml/badge.svg)](https://github.com/Ketchio-dev/bridgevm/actions/workflows/security-quality.yml)
[![License](https://img.shields.io/badge/license-Apache--2.0-blue.svg)](LICENSE)

**Windows 11 Arm on Apple silicon, in a native Mac app.**

BridgeVM runs Windows alongside macOS using its own
[Hypervisor.framework VMM](crates/bridgevm-hvf/), without QEMU. It is the
app's only engine.

**Current access: [General Preview v0.1.2](https://github.com/Ketchio-dev/bridgevm/releases/tag/v0.1.2) · Engineering Preview · 3D-off.**
The terminal installer and DMG both install v0.1.2, which uses an English
interface. After opening BridgeVM, choose your Windows 11 Arm installer ISO or
import an installed disk; the [setup guide](docs/install.md#what-you-need-after-installing)
walks through both. The app is ad-hoc signed and has no Apple notarization.

```sh
curl -fsSL https://raw.githubusercontent.com/Ketchio-dev/bridgevm/main/install.sh | bash
```

**[Install guide](docs/install.md)** ·
**[Build from source](docs/install.md#build-the-current-source)** ·
**[Set up Windows](docs/install.md#what-you-need-after-installing)** ·
**[Current status](STATUS.md)** · **[CLI and MCP](#automate-a-windows-test-vm)** · **[Contribute](CONTRIBUTING.md)**

<p align="center">
  <a href="docs/media/windows-hvf-import-20261126.webp">
    <img src="docs/media/windows-hvf-import-20261126.webp" alt="Windows 11 Arm desktop with the taskbar, Recycle Bin and Microsoft Edge icons, running on BridgeVM's native HVF engine with 3D off after an installed-disk import, captured at 1280×800 on an M5 development Mac on November 26, 2026" width="960">
  </a><br>
  <sub>Actual development VM · November 26, 2026 · installed-disk import on a development build with 3D off · 1280×800 lossless capture · <a href="docs/media/windows-hvf-import-20261126.webp">Open full resolution</a></sub>
</p>

## What you can try

| Area | Current scope |
| --- | --- |
| Windows desktop | Windows 11 Arm on BridgeVM's native HVF engine; create a VM from an ISO or import an installed disk. |
| VM library | Once the library holds two or more VMs, choose **Compare VMs** in the toolbar (or in the command palette, ⌘K) to sort saved VMs by name, engine, CPU count or memory. Select a row and choose **Show VM** to open its dashboard. |
| Display and input | A native Mac window, keyboard and mouse, local text composition, and configurable Command-key mapping. Window-following resolution needs the guest display driver and a VM restart (shut down, then start). Experimental, off by default: a [second display](docs/install.md#second-display) in a window of its own. |
| Mac integration | Clipboard text in both directions, a shared folder, networking and audio output. Also available, not yet release-verified: clipboard images up to 128 MiB and files copied in Finder, [dragging files out of Windows](docs/install.md#shared-folder-and-dropped-files) to Finder, [dropping files on the VM window](docs/install.md#shared-folder-and-dropped-files) to send them to the folder or app under the drop (otherwise, check the Windows desktop), **Print to Mac** (on by default), [**Open Windows links on Mac**](docs/install.md#open-windows-links-on-mac), [**Open Windows files on Mac**](docs/install.md#open-windows-files-on-mac), port forwards on the Mac's 127.0.0.1, and an opt-in microphone. Known defects: motion in the display window is not yet smooth (with the stock display driver Windows redraws at most 64 times a second, and a browser animation reached the window at about 37 frames per second on one Mac); Windows audio stuttered audibly, and no listening check has confirmed the stutter is gone. |
| Capture Mouse (experimental) | For games that turn with the mouse: in the VM window choose **View › Capture Mouse** (⌃⌘M). The Mac pointer is hidden and Windows gets the mouse’s movement; ⌃⌘M or another window in front gives it back. Needs current Guest Tools; not available for Linux. Keys are held as on a real keyboard, by their place, so W, A, S and D work with any Mac input source. Not yet tried in Windows. |
| App Windows (experimental) | While Windows runs with Guest Tools connected, choose **Virtual Machine › Enter App Windows** (⌃⌘C) in the VM window to show each open Windows app window as its own Mac window, without the Windows desktop. Move and resize the windows by Windows' own title bars and borders, or with **Window › Center**, **Fill** or **Move & Resize**; ⌘M minimizes a window to the Dock, where it shows its app's icon, and **File › Close** closes it in Windows too; all of them share one Mac display, or two with the VM's **Second display** setting (without it, take a window to another display and BridgeVM offers to move them all there); switch between them with ⌘\` or the **Window** menu; Start, Search, Quick Settings, the clipboard history and the emoji panel open above them, and the VM window's notices (low disk space, Guest Tools not responding) show in a small panel at the bottom of the screen. Click the BridgeVM icon in the Dock to open the Windows Start menu; its Dock menu lists your Windows apps. The Windows taskbar is hidden and set to auto-hide while App Windows is on, and both are set back when you leave it; choose **Virtual Machine › Show Windows Taskbar** to show it at the bottom of the screen with its tray icons and their menus. Not yet release-verified: tried on one Mac with a non-Retina display, at 100% and 125% Windows scaling. |
| VM lifecycle | Start, shut down and restart. **Shut Down** waits for Windows to close its apps. **Force Stop…** asks for confirmation because unsaved work may be lost. Persistent storage, TPM/Secure Boot workflows and [powered-off snapshots](docs/windows-arm/snapshot-scope-v1.md) are available. Also available, not yet release-verified: [snapshots of a running Windows](docs/install.md#snapshots), **Pause** and **Resume**, **Duplicate…**, **Expand Disk…**, [discarding changes at shutdown](docs/install.md#discard-changes-at-shutdown), extra [data disks](docs/install.md#data-disks), [disc images](docs/install.md#disc-images) and **Move to Another Folder…**. A paused VM stays in memory; **Suspend** saves it to disk instead, and the next start [continues it](docs/install.md#suspend) (not with 3D graphics). |

These are preview capabilities. ISO installation and installed-disk import on
a clean Mac remain the open release criterion. The
[capability matrix](docs/windows-arm/capability-matrix.md) records the evidence
for each feature.

## Try BridgeVM

**Host:** Apple silicon and macOS 15+ (the engine uses the macOS 15
Hypervisor.framework GIC). The declared host matrix is M4/M5;
M1–M3 are not yet covered. A VM installed from an ISO gets a 64 GiB disk and
6 GiB of memory by default (4 GiB on an 8 GiB Mac). The
[installation guide](docs/install.md) has the terminal installer, the DMG and
its Open Anyway step for each downloaded version. Source builds require Xcode/Swift, Rust 1.85+
and pinned native dependencies; follow the complete
[build and packaging guide](docs/install.md#build-the-current-source), because `cargo build` and `swift build` alone do not prepare a
Windows-installation app.

On first launch, or with **New VM** later, choose one of three setup paths. You
can also drop an installer ISO or a disk from Finder onto the matching card on
the first screen to open its form.

| Starting point | What you provide |
| --- | --- |
| **Install Windows** | Choose your licensed Windows 11 Arm ISO ([download from Microsoft](https://www.microsoft.com/en-us/software-download/windows11arm64); an x64 ISO is refused). Use **Download Drivers** to fetch and verify the signed Red Hat storage, serial and network drivers (about 95 MB), or open **Use drivers you already have** and choose your own signed Arm64 driver folder and SHA-256 manifest. Choose **Create**, then **Start Installation** in the VM detail view, and leave the Mac awake until installation finishes. When it does, choose **Start** and finish Windows setup in the VM window. |
| **Import a Disk** | Choose your installed Windows 11 Arm disk, select **Create**, then choose **Start** in the library. Import accepts RAW, QCOW2, Hyper-V VHDX, fixed-size VHD and Parallels `.hdd` disks, and you can drop a file or a Parallels `.pvm` on the disk field. Disk import needs no driver payload, but Windows on that disk must already have the VirtIO Serial driver (for the guest tools) and the NetKVM driver (for networking). After the first start, choose **Install Guest Tools**, shut down Windows and start it again, then run **install.cmd** from the **BVTOOLS** drive in Windows to enable clipboard sharing and shared folders. |
| **Linux (Experimental)** | Choose an ARM64 Linux installer ISO, or a RAW or QCOW2 disk with ARM64 Linux that starts with UEFI. [What works in Linux](docs/install.md#install-or-import-linux-experimental). |

Switching between the choices keeps your selections. To undo an optional UEFI
variables selection, clear its path: BridgeVM then uses default boot settings.

If **Install Windows** reports that the ISO isn’t for Arm or the setup drivers
are unusable, choose **New VM…**. BridgeVM keeps the original VM and preselects
its ISO only when the drivers need replacing.

If BitLocker protected an imported disk with another TPM, have your BitLocker
recovery key ready before the first start. Every new VM shares the Mac folder
`~/BridgeVM Shared Folders/<VM name>` as `C:\bridgevm-share` in Windows. To share another folder, shut down Windows and
change it in the VM's **Settings** under **Sharing**. Files you drop on the VM
window are copied into Windows: on a folder window they move into that folder,
on an app it opens them, and anywhere else they stay on the Windows desktop.

In **Settings**, press **⌘F** and type a setting such as **RAM**, **clipboard**
or **port forwarding**. The form scrolls to the first matching section. Choose
another match above the form, or clear the search to see the usual shortcuts.

With Windows shut down, **Settings › Hardware** shows this Mac’s memory and CPU count.
Choose **Use Defaults** to reset just the VM’s memory and CPUs to the values for a
new VM on this Mac. The change applies at the next start.

To rename a saved Windows VM, shut down Windows, open **Settings**, edit
**VM name** under **General**, and click **Done**. The VM keeps its disk,
snapshots and TPM identity.

You can choose **Finish Then Quit** during a disk import, while **New VM**
prepares the files for a Windows installation, or during a
powered-off snapshot operation. You can cancel
the quit from the progress view or VM settings. If Windows takes longer to shut
down, press Return to keep waiting or choose **Cancel Quit** to check the VM.

The [installation guide](docs/install.md) covers both paths, required bundle
resources and first-open trust. After you sign in to Windows, install the
signed guest display driver from the VM's settings. Then choose **Restart Now**
when BridgeVM offers it, or shut down the VM and start it again; restarting
Windows inside the VM is not enough. The display then follows the window size.
After Windows shuts down, choose **Open Library** in
its display window to return to that VM and start it again.

Release and source builds are ad-hoc signed. Developer ID signing and Apple
notarization remain unfinished. Standard preview packaging includes no Windows
test driver and requires no TESTSIGNING setup.

## Send text to Windows

Click where you want the text to appear in Windows. In the Mac library,
select the running VM and click **Advanced Controls** (the wrench button). Under
**Windows keyboard**, enter your draft in **Text to send to Windows**, and click
**Send**.

If Windows can't take the text as typing, BridgeVM pastes it through the
Windows clipboard instead, which replaces what was on the Windows clipboard.

For long passages, or if typing loses text, use clipboard sharing: copy the
text on your Mac and press **Ctrl+V** in the Windows editor once the Windows
agent connects. Clipboard sharing is on by default. Its setting is **Share
clipboard** under **Sharing** in the VM's **Settings**; you can switch it while
Windows runs. BridgeVM shows a notice when text is too large to share in either
direction. Copy it in smaller sections or transfer it as a file through a
shared folder.

## Engineering Preview

Current work focuses on reliable Retina/window transitions, input and clipboard
ordering, audio/display continuity, and lifecycle recovery. Experimental
[selectable virtual refresh rates](https://github.com/Ketchio-dev/bridgevm/pull/660)
are being developed with a separate Windows driver. They are not a supported
General Preview feature; a virtual Hz setting does not establish rendered FPS
or a physical display's refresh rate. GPU/3D acceleration remains a
[Graphics Lab research path](docs/distribution-channels.md).
In development builds, 3D status shows what BridgeVM offers Windows, not
whether a Windows app rendered a frame on the GPU.
That experimental path still has
[known title, tab and menu glyph defects](docs/windows-arm/evidence/windows-glyph-text-integer-attributes-20260814.md).

The dated registry snapshot below is the detailed validation record. Later code
changes need their own checks and hardware evidence.

<details>
<summary>Detailed capability status and known defects</summary>

<!-- BEGIN GENERATED: capability-summary -->
**Product state: Engineering Preview.** Runs an installed Windows 11 Arm desktop on BridgeVM's own Hypervisor.framework VMM with persistent storage, display/input, network, audio, clipboard and folder integration, TPM/Secure Boot workflows and snapshots. 3D acceleration is excluded from General Preview and v1; release-blocking evidence remains open and known defects are disclosed below.

Release scenarios met: **3 / 5**.

| ID | Scenario | State | Criteria | Known defects |
| --- | --- | --- | --- | --- |
| S1 | Get Windows running | `OPEN` | A9 (open), A1, A10 | **A9**: No retained clean-machine product-flow receipt yet proves either ISO installation or installed-disk import through the app. Both supported flows remain 3D-off. In the 3D-off configuration motion in the app's live display window is not yet smooth: with the stock display driver Windows redraws at most 64 times a second, and a browser animation reached the window at about 37 frames per second (one Mac, 2026-12-10, [#1278](https://github.com/Ketchio-dev/bridgevm/issues/1278)). Guest audio stuttered audibly: until 2026-11-03 every other 10 ms of Windows playback reached the host as silence, because the sound controller answered Windows' position reads at the 0x2084 alias with 0. Since that fix, 60-second live runs had 2-6 silent 10 ms blocks out of about 6,330, and under host load 0-8 blocks per run still repeated stale audio; at the v1.1.0 release head (2026-11-14) six such runs had 2-6 silent and 0-3 stale blocks out of about 6,400, and one of them had 2 host underrun callbacks. No listening check has confirmed the stutter is gone. |
| S2 | Use the Windows desktop | `OPEN` | A4, B4, A5, A8 | The Windows display follows the window size only after the one-time display driver install in the VM view (Red Hat virtio-win, Microsoft-signed, downloaded by the guest) and a VM restart; until then the resolution is fixed per VM before it starts (1280x800 by default, 1440x900 for a VM made with `bridgevm app create-windows` without `--resolution`, up to 2560x1600). Motion in the app window is not yet smooth: with the stock display driver Windows redraws at most 64 times a second, and a browser animation reached the window at about 37 frames per second in a 2026-12-10 measurement on one Mac, which showed every frame Windows sent ([#1278](https://github.com/Ketchio-dev/bridgevm/issues/1278)). No listening check has confirmed that the audio stutter is gone (see A9). |
| S3 | Work with the Mac | `MET` | A6, A7 | none |
| S4 | Keep the VM safe | `MET` | A19, A15, A16, A12 | none |
| S5 | Go online | `MET` | A20 | none |

Release-blocking criteria proven: **13 / 14**. Open: A9.

Other known open defects:
- **B6**: Window title, tab and menu glyphs can be blank on the experimental Windows graphics path; body text alone does not prove glyph correctness.

- Graphics future path: Vulkan is a Graphics Lab future path, excluded from General Preview and v1; D3D11 compatibility is a Graphics Lab future path, excluded from General Preview and v1.
- Guest platform: QEMU virt-compatible guest contract with documented deviations.

State reviewed 2026-12-07 at commit `70d424f3b0c0a6a72ff4fa5b8c0e508db3bb6fe2`. This block is generated from [`capabilities/windows-hvf.json`](capabilities/windows-hvf.json) by `scripts/render-capability-status.py`.
<!-- END GENERATED: capability-summary -->

</details>

## Automate a Windows test VM

Use a [current source build](docs/install.md#build-the-current-source) and its
matching checkout for these developer tools. Open the built app, then run
these read-only commands from the repository root. Replace `dev-vm` with an ID
from the list.

```sh
cli="$PWD/target/BridgeVM.app/Contents/Resources/target/release/bridgevm"
python3 scripts/vmctl.py --bridgevm "$cli" list --json
python3 scripts/vmctl.py --bridgevm "$cli" settings dev-vm --json
python3 scripts/vmctl.py --bridgevm "$cli" status dev-vm --json
```

The [native app CLI](docs/app-cli.md) manages the VM and its saved settings.
The [guest CLI](docs/vmctl.md) also lists Windows apps and windows, sends input,
runs PowerShell and captures the guest’s published 2D screen. With updated
Guest Tools it can also [read a window’s controls and press one by name](docs/vmctl.md#windows-apps),
which is experimental.

For an AI client, [connect the local MCP server](docs/agent-control.md) over
stdio. Point it to the same CLI with `--bridgevm`, set `--vm dev-vm` and start
without extra permissions. Ask **“Is Windows
running, and are Guest Tools ready?”** Then enable only the actions you need.
For example, a client can open Calculator, inspect its window and click buttons
using a cropped screenshot without a PowerShell tool. Input can still run
commands, so use a disposable VM and keep confirmations on.

## Develop the VMM

The app can also [install or import ARM64 Linux](docs/install.md#install-or-import-linux-experimental)
as an experimental VM. For a disposable Linux desktop, see the
[Linux launcher and Mac viewer](scripts/linux/README.md). This developer path
uses a clone of an installed raw disk, discards changes, and runs outside the app.

Start with [CONTRIBUTING.md](CONTRIBUTING.md) for toolchains and focused checks,
[AGENTS.md](AGENTS.md) for working rules, and the
[machine contract](docs/machine-contract/qemu-virt.md) for guest-visible behavior.

| Area | Source |
| --- | --- |
| Hypervisor.framework VMM and devices | [`crates/bridgevm-hvf/`](crates/bridgevm-hvf/) |
| Windows HVF runtime lifecycle | [`crates/bridgevm-hvf-runtime/`](crates/bridgevm-hvf-runtime/), [`runners/hvf-runner/`](runners/hvf-runner/) |
| Disk and vars media leases | [`crates/bridgevm-media/`](crates/bridgevm-media/) |
| `bridgevm` CLI (`app …` commands, `hvf` reports) | [`crates/bridgevm-cli/`](crates/bridgevm-cli/) |
| Mac app and helper boundaries | [`apps/macos/`](apps/macos/) |
| Packaging and release verification | [`apps/macos/scripts/package-hvf-control-app.sh`](apps/macos/scripts/package-hvf-control-app.sh), [`release.yml`](.github/workflows/release.yml) |
| Deterministic checks and live tests | [`scripts/`](scripts/), [`tests/integration/`](tests/integration/) |

Use focused tests while making a change. The fast project check covers
formatting, contracts and documentation; release candidates run the full check:

```sh
scripts/check-project.sh --fast
scripts/check-project.sh
```

Deterministic CI runs on GitHub-hosted runners. Windows boots, HVF behavior and
clean-machine product journeys need the corresponding
[physical-Mac tests](docs/testing/apple-silicon-live-gates.md).

For experimental macOS guest research on Apple silicon, run
[`scripts/macos/guest-host.sh`](scripts/macos/guest-host.sh) to check the host.
Use `--json` alone for framework limits and API availability, not guest compatibility.
With `--ipsw /absolute/path/to/Restore.ipsw` it builds a temporary ad-hoc signed
helper to ask Virtualization.framework about a trusted local restore image's
hardware and memory requirements. This does not install or boot macOS, or add
macOS guests to the app.

## Engine

The app has one engine, Windows HVF: Hypervisor.framework plus BridgeVM's own
device model. The earlier Apple VZ (Linux) and QEMU compatibility engines were
removed; a VM saved with one of them stays in the library, marked as no longer
supported, with its files untouched, and can be deleted from there.

Windows HVF uses a QEMU `virt`-compatible guest contract with
[documented deviations](docs/machine-contract/qemu-virt-deviations.json).
Supported disk formats and conversion steps are in the install guide's
[disk import section](docs/install.md#import-an-installed-windows-disk).

## More information

- [Documentation](docs/README.md) — guides, plans and dated engineering records.
- [Current status](STATUS.md) — priorities, evidence and known limitations.
- [Security model](docs/security/model.md) and [private vulnerability reporting](SECURITY.md).
- [Good first issues](https://github.com/Ketchio-dev/bridgevm/labels/good%20first%20issue)
  and [contribution guide](CONTRIBUTING.md).

## License

BridgeVM is licensed under [Apache-2.0](LICENSE). Third-party components retain
their own licenses; see [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md) and the
[licensing guide](docs/licensing-and-attribution.md).

Copyright © 2026 Ketchio-dev.
