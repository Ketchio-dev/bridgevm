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
