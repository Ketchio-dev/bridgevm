# BridgeVM

[![CI](https://github.com/Ketchio-dev/bridgevm/actions/workflows/ci.yml/badge.svg)](https://github.com/Ketchio-dev/bridgevm/actions/workflows/ci.yml)
[![Security and quality](https://github.com/Ketchio-dev/bridgevm/actions/workflows/security-quality.yml/badge.svg)](https://github.com/Ketchio-dev/bridgevm/actions/workflows/security-quality.yml)
[![License](https://img.shields.io/badge/license-Apache--2.0-blue.svg)](LICENSE)

**Windows 11 Arm on Apple silicon, in a native Mac app.**

BridgeVM runs Windows alongside macOS using its own
[Hypervisor.framework VMM](crates/bridgevm-hvf/), without QEMU. The current
source also runs ARM64 Linux, as an experiment.

**Current access: [General Preview v0.1.2](https://github.com/Ketchio-dev/bridgevm/releases/tag/v0.1.2) · Engineering Preview · 3D-off.**
The terminal installer and DMG install the same ad-hoc-signed, unnotarized Mac
app. You'll need Apple silicon, macOS 15 or later, and your own Windows 11 Arm
ISO or installed disk. [First steps for v0.1.2](docs/install.md#what-you-need-after-installing)
include the separate driver download and a known ISO setup problem on macOS 27.

```sh
curl -fsSL https://raw.githubusercontent.com/Ketchio-dev/bridgevm/main/install.sh | bash
```

Open BridgeVM from Applications after the installer finishes.

**[Install guide](docs/install.md)** ·
**[Build from source](docs/install.md#build-the-current-source)** ·
**[Set up Windows](docs/install.md#what-you-need-after-installing)** ·
**[Current status](STATUS.md)** · **[CLI and MCP](#automate-a-test-vm)** · **[Contribute](CONTRIBUTING.md)**

<p align="center">
  <a href="docs/media/windows-hvf-import-20261126.webp">
    <img src="docs/media/windows-hvf-import-20261126.webp" alt="Windows 11 Arm desktop with the taskbar, Recycle Bin and Microsoft Edge icons, running on BridgeVM's native HVF engine with 3D off after an installed-disk import, captured at 1280×800 on an M5 development Mac on November 26, 2026" width="960">
  </a><br>
  <sub>Actual development VM · November 26, 2026 · installed-disk import on a development build with 3D off · 1280×800 lossless capture · <a href="docs/media/windows-hvf-import-20261126.webp">Open full resolution</a></sub>
</p>

## What you can try

The download, v0.1.2, runs Windows 11 Arm:

| Area | In v0.1.2 |
| --- | --- |
| Windows desktop | Create a VM from an ISO or import an installed disk, on BridgeVM's own HVF engine. |
| Display and input | A native Mac window, keyboard and mouse, local text composition, and configurable Command-key mapping. The display follows the window size once the guest display driver is installed and the VM has been shut down and started. |
| Mac integration | Clipboard text in both directions, a shared folder, networking and audio output. Not yet release-verified: clipboard images and files, dropping files on the VM window, **Print to Mac**, **Open Windows links on Mac**, port forwards and an opt-in microphone. |
| VM lifecycle | Start, shut down, restart and **Force Stop**, persistent storage, TPM/Secure Boot workflows and [powered-off snapshots](docs/windows-arm/snapshot-scope-v1.md). Not yet release-verified: **Pause**, **Duplicate…**, **Expand Disk…** and **Move to Another Folder…**. |

Motion in the display window isn't always smooth. Windows audio has stuttered;
we haven't confirmed by listening that the problem is gone. See [known limits](STATUS.md#known-limitations).

The [current source](docs/install.md#build-the-current-source) adds these features.
They are not in v0.1.2 or release-verified.

| New in the current source | What it does |
| --- | --- |
| Windows setup | Choose an ISO edition in the app or [list and select it in the CLI](docs/cli.md#create-and-install-windows). **Create** downloads and checks drivers and starts installation. [Import an installed disk from the CLI](docs/cli.md#import-an-installed-windows-disk) as well as the app. **Install Guest Tools** includes serial and network drivers. |
| [Linux VMs](docs/install.md#install-or-import-linux-experimental) (experimental) | [Create a VM for an ARM64 Linux ISO](docs/cli.md#create-a-linux-vm-experimental) or import a UEFI disk [from the CLI](docs/cli.md#import-an-installed-linux-disk-experimental) or in the app. Share text with `spice-vdagent`, read a Mac folder at `/media/Mac` on recent systemd desktops, and drop files into Linux with `qemu-guest-agent`. On supported Macs, try [KVM inside Linux](docs/install.md#run-kvm-inside-linux-experimental). |
| [App Windows](docs/install.md#app-windows) (experimental) | Show each Windows app in its own Mac window. [Find and pin apps](docs/install.md#open-a-windows-app) from the Dock or menu bar. Open a pin from the library to start or resume Windows. |
| [Picture in Picture](docs/install.md#picture-in-picture) | Keep the VM in a small, resizable window above your other work. |
| [Second display](docs/install.md#second-display) (experimental) | A second Windows monitor in a window of its own. Off by default. Not with 3D graphics. |
| [Keyboard and trackpad](docs/install.md#send-a-key-to-the-vm) | Send keys missing from a Mac keyboard. With current Windows Guest Tools, pinch to zoom or use a macOS page swipe for Back and Forward in supported apps. |
| [Screenshots](docs/install.md#save-a-screenshot) and [library previews](docs/install.md#library-previews) | Save a Windows or Linux display as a PNG, [pin VMs](docs/install.md#pin-a-vm), check [Mac resource use](docs/install.md#mac-resource-use) or opt in to a small picture of the main screen in the library. |
| [Capture Mouse](docs/install.md#capture-mouse) (experimental) | Press ⌃⌘M to turn with the mouse in a Windows game. Press it again to release the pointer. |
| [Gamepad](docs/install.md#use-a-gamepad) (experimental) | Opt in under **Settings › Hardware** to send one Mac controller to Windows as a generic USB gamepad. Games that require XInput may not recognize it. |
| [Camera](docs/install.md#use-your-mac-camera) (experimental) | Add a USB camera to Windows, then connect your Mac camera for this session. Tested with synthetic video only. |
| [Sound](docs/install.md#clipboard-printing-and-sound) | Adjust playback volume or mute just one running VM. |
| [Open a Mac file in Windows](docs/install.md#open-a-mac-file-in-windows) | Choose **Open With › BridgeVM** in Finder to open a copy. You can start or resume Windows from the same dialog. |
| [Suspend](docs/install.md#suspend) and [live snapshots](docs/install.md#snapshots) | **Suspend and Quit** keeps your open apps. **Virtual Machine › Take Snapshot** or [snapshot-live](docs/cli.md#snapshots) saves a restore point while the VM runs. Both compress saved memory and need 3D off. Choose **New VM…** beside a snapshot to copy its disk and boot settings. You can also [pause automatically](docs/install.md#pause-on-minimize) on minimize or after five minutes out of view. |
| Disks and files | [Reclaim unused space in Windows](docs/install.md#system-disk-space), [duplicate to another folder](docs/install.md#duplicate-a-vm), [data disks for Windows and Linux](docs/install.md#data-disks), [disc images](docs/install.md#disc-images), [discarding changes at shutdown](docs/install.md#discard-changes-at-shutdown), [VDI, dynamic VHD and single-file growable VMDK](docs/install.md#import-an-installed-windows-disk) and [Parallels disk import](docs/install.md#parallels-disks), [dragging files out of Windows](docs/install.md#shared-folder-and-dropped-files) and [**Open Windows files on Mac**](docs/install.md#open-windows-files-on-mac). |
| [Control by an AI client](docs/agent-control.md) | A local MCP server lets Claude Code, Codex or another client start a VM, look at its screen and use its apps. Windows apps can be used by the names of their controls; Linux by screenshot, keyboard and mouse, and by command with `qemu-guest-agent`. |

These are preview capabilities. ISO installation and installed-disk import on
a clean Mac remain the open release criterion. The
[capability matrix](docs/windows-arm/capability-matrix.md) records the evidence
for each feature.

## Try BridgeVM

The declared host matrix covers M4 and M5; M1–M3 are not covered. On the
[v0.1.2 welcome screen](docs/install.md#what-you-need-after-installing):

- **Install Windows** → **Choose ISO…** → **Download Drivers** → **Create** →
  **Start Installation**. When it finishes, choose **Start**.
- **Import an existing disk** → choose a RAW, QCOW2, fixed-size VHD or VHDX disk →
  **Import** → **Start**. Shut down the source VM first. Unlike current source
  builds, v0.1.2 Guest Tools don’t supply the VirtIO serial and network drivers.

In a **source build**, choose a card in the empty library or open **New VM**:

- **Install Windows**: select a licensed [Windows 11 Arm ISO](https://www.microsoft.com/en-us/software-download/windows11arm64),
  not x64. Choose your edition if prompted, then **Create**. Keep the Mac awake. When setup
  finishes, choose **Start** and sign in. Guest Tools install at first sign-in.
- **Import a Disk**: select an [installed Windows disk](docs/install.md#import-an-installed-windows-disk),
  choose **Create**, then **Start**. Have the recovery key ready if the disk uses
  BitLocker. If offered **Install Guest Tools**, follow the prompts, then run
  **install.cmd** on the **BVTOOLS** drive in Windows.
- **Linux (Experimental)**: choose an ARM64 installer ISO or installed disk. For a
  BridgeVM export, select the folder to verify and import both the disk and boot settings.
  Choose **Create**, then **Start**. [Linux setup and limitations](docs/install.md#install-or-import-linux-experimental).

To reuse an existing setup, choose **From Snapshot…** in **New VM**.
Pick a VM and a [snapshot](docs/install.md#snapshots) to start an independent
copy with networking, clipboard and folder sharing off.

Before **Create**, you can turn off **Share clipboard** and, for Windows,
**Share a folder**. **Advanced settings** lets you choose a location, memory, CPUs and, for an ISO,
disk size. The CLI also accepts [`--location`](docs/cli.md#choose-where-the-vm-files-go)
for new VMs and imports. New disks default to 64 GiB. Memory defaults to 6 GiB, or 4 GiB on
an 8 GiB Mac.

Leave **Discard changes at shutdown** off during setup. Once Windows connects,
[install the display driver](docs/install.md#display-drivers-after-setup) and choose
**Restart Now** to make the desktop follow the VM window. By default, new Windows
VMs sync files both ways between `C:\bridgevm-share` and
`~/BridgeVM Shared Folders/<VM name>`. [Windows can change or delete these Mac files](docs/install.md#shared-folder-and-dropped-files).
To keep Windows edits on the VM, choose **Mac to Windows only** in **New VM**
or shut down Windows and change **Direction** in **Settings › Sharing**.
In a current source build, **Settings › Sharing › Add Folder…** also lets
you copy other Mac folders to Windows. Each goes into its own folder under
`C:\BridgeVM Copies`. With the VM display active, use **Virtual Machine ›
Shared Folder** (or **Shared Folders**) to open either side.
Check **Settings › Sharing › Recent folder copies** for completed transfers.

## Send text to Windows

Click where you want the text to appear in Windows. In a current source build,
choose **Virtual Machine › Send Text…** in the Mac menu bar. Return adds a
line. Click **Send** or press **⌘Return** to send the draft.

In v0.1.2, select the running VM in the library and click **Advanced Controls**
(the wrench button). Under **Windows keyboard**, enter your draft in **Text to
send to Windows** and click **Send**.

Check what appeared in the editor before sending or pasting again.
If only part arrived, select that part before replacing it.

BridgeVM may paste through the Windows clipboard, replacing its contents even
when clipboard sharing is off. In current source builds, switching VMs keeps an
unsent draft in memory for the same session. Changing the disk or UEFI file clears it.

For long passages, or if typing loses text, use clipboard sharing: copy the
text on your Mac and press **Ctrl+V** in the Windows editor once the Windows
agent connects. Clipboard sharing is on by default. Its setting is **Share
clipboard** under **Sharing** in the VM's **Settings**; you can switch it while
Windows runs. BridgeVM shows a notice when text is too large to share in either
direction. Copy it in smaller sections or transfer it as a file through a
shared folder.

## Engineering Preview

General Preview excludes 3D acceleration. Only [development builds](docs/install.md#build-the-current-source)
with the optional 3D stack offer it. The Windows 3D indicator reports what the VM
offers, not what an app rendered. [Some text can be missing](docs/windows-arm/evidence/windows-glyph-text-integer-attributes-20260814.md).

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

## Automate a test VM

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

The [command-line guide](docs/cli.md) goes from starting a VM to stopping it:
[rename a VM](docs/cli.md#saved-settings), open apps, press controls by name (experimental), send input, run scripts, copy
files and take screenshots. You can also [list, rename, verify and export saved snapshots](docs/cli.md#snapshots)
without shutting down the VM. In the app, choose [**Settings › Snapshots**](docs/install.md#snapshots)
to verify a snapshot or export its disk and boot settings.
The [MCP server](docs/agent-control.md) can also verify a snapshot with
`--allow snapshot-verify` without gaining permission to create one.

For an AI client, [connect the local MCP server](docs/agent-control.md). It is
read-only until you allow more; input can run commands, so use a disposable VM
and keep confirmations on. A client can open
a Windows app, press its buttons by name and read the result without a screenshot.
Experimental Linux VMs work by screenshot, keyboard and mouse.

## Develop the VMM

For a disposable Linux desktop outside the app, see the
[Linux launcher and Mac viewer](scripts/linux/README.md). It
uses a clone of an installed raw disk and discards changes.

Start with [CONTRIBUTING.md](CONTRIBUTING.md) for toolchains and focused checks,
[AGENTS.md](AGENTS.md) for working rules, and the
[machine contract](docs/machine-contract/qemu-virt.md) for guest-visible behavior.

| Area | Source |
| --- | --- |
| Hypervisor.framework VMM and devices | [`crates/bridgevm-hvf/`](crates/bridgevm-hvf/) |
| Windows HVF runtime lifecycle | [`crates/bridgevm-hvf-runtime/`](crates/bridgevm-hvf-runtime/), [`runners/hvf-runner/`](runners/hvf-runner/) |
| Disk and vars media leases | [`crates/bridgevm-media/`](crates/bridgevm-media/) |
| `bridgevm` CLI (`app …` commands) | [`crates/bridgevm-cli/`](crates/bridgevm-cli/) |
| Mac app and helper boundaries | [`apps/macos/`](apps/macos/) |
| Packaging and release verification | [`apps/macos/scripts/package-hvf-control-app.sh`](apps/macos/scripts/package-hvf-control-app.sh), [`release.yml`](.github/workflows/release.yml) |
| Deterministic checks and live tests | [`scripts/`](scripts/), [`tests/integration/`](tests/integration/) |

Use focused tests while making a change. The repository check covers documentation, scripts and claims. Release candidates run the full check:

```sh
scripts/check-project.sh --repo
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

The app has one engine: Hypervisor.framework plus BridgeVM's own device model,
for Windows and experimental Linux VMs. The earlier Apple VZ (Linux) and QEMU compatibility engines were
removed; a VM saved with one of them stays in the library, marked as no longer
supported, with its files untouched, and can be deleted from there.

It uses a QEMU `virt`-compatible guest contract with
[documented deviations](docs/machine-contract/qemu-virt-deviations.json).
Supported disk formats and conversion steps are in the install guide's
[disk import section](docs/install.md#import-an-installed-windows-disk).

## More information

- [Documentation](docs/README.md) — guides, plans and dated engineering records.
- [Current status](STATUS.md) — priorities, evidence and known limitations.
- [Security model](docs/security/model.md) and [private vulnerability reporting](SECURITY.md).
- [Report a bug or request a feature](https://github.com/Ketchio-dev/bridgevm/issues/new/choose).
- [Contribute](CONTRIBUTING.md) — find the right code and tests for your change.

## License

BridgeVM is licensed under [Apache-2.0](LICENSE). Third-party components retain
their own licenses; see [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md) and the
[licensing guide](docs/licensing-and-attribution.md).

Copyright © 2026 Ketchio-dev.
