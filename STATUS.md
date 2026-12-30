# BridgeVM current status

Document status: **Current**

[General Preview v0.1.2](docs/install.md#what-you-need-after-installing) is the
current download. It runs Windows 11 Arm with 3D off. [Current source builds](docs/install.md#build-the-current-source)
also offer experimental ARM64 Linux, Suspend and live snapshots. They are not a
new release. The table below records earlier checks, not tests of today's source.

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

## Current development focus

The open release criterion is a clean-Mac run through Windows ISO installation
and installed-disk import in the app. Both paths ran on a development Mac on
November 26, 2026, including a powered-off snapshot restore. The
[registry](capabilities/windows-hvf.json) links the results. Neither run was on a
clean machine, and later builds need their own checks.

## Distribution

The [download](docs/install.md) is ad-hoc signed, not Developer ID signed or
notarized. General Preview includes no Windows kernel driver, requires no
TESTSIGNING and does not offer 3D acceleration. [Graphics Lab](docs/distribution-channels.md)
is separate and cannot satisfy the release criterion.

In v0.1.2 choose **Download Drivers** before **Create**, then **Start Installation**.
On macOS 27 this version can fail preparing the installer disk. Current source
fixes that issue, lets you choose an edition and starts installation from
**Create**. On imported disks, the source build's Guest Tools drive also supplies
serial and network drivers.

## Known limitations

- The declared Mac generations are M4 and M5. M1–M3 are not covered.
- The first Windows setup needs internet access on the Mac for signed drivers
  unless you provide them. The optional display driver downloads inside Windows.
- The download offers powered-off snapshots only. In source builds, the app
  and [`snapshot-live`](docs/cli.md#snapshots) can also [snapshot a running VM](docs/install.md#snapshots)
  on APFS without data disks. Live snapshots and [Suspend](docs/install.md#suspend)
  require 3D off and the Guest Tools drive detached. Neither is release-verified.
  Shut down before `snapshot-create`, restoring a snapshot or exporting the
  current disk. You can verify or export an existing snapshot by ID while the
  VM runs or is suspended. Before restoring a live snapshot, match the
  saved CPU count and memory in Settings. **New VM…** and **Export…**
  copy the disk and boot settings without the saved session. For a clean
  disk copy, shut the VM down before taking the snapshot. A live copy
  can miss recent writes.
- A moved legacy VM can need its original location to recover older snapshots.
  [Recovery steps](docs/cli.md#recover-a-moved-vm-with-older-snapshots).
- [Linux support](docs/install.md#install-or-import-linux-experimental) is
  experimental. Clipboard sharing is text only and shared Mac folders are read-only.
  [Nested virtualization](docs/install.md#run-kvm-inside-linux-experimental)
  is opt-in on supported Macs. Turn it off to use Suspend or live snapshots.

## Verify the repository

Use `scripts/check-project.sh --repo` for repository and documentation checks.
Release candidates need the full `scripts/check-project.sh`. Hosted CI cannot
replace a real VM or a clean-Mac install and import.

## Sources of truth

- [`capabilities/windows-hvf.json`](capabilities/windows-hvf.json) — capability
  wording and criterion state;
- [capability matrix](docs/windows-arm/capability-matrix.md) — thresholds and
  measurements;
- [documentation index](docs/README.md) — current vs plan vs evidence files;
- [`THIRD-PARTY-NOTICES.md`](THIRD-PARTY-NOTICES.md) — third-party licensing and
  redistribution boundaries.
