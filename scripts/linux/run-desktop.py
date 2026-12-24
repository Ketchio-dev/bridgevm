#!/usr/bin/env python3
"""Run a disposable copy of a trusted, powered-off ARM64 UEFI Linux desktop on Apple Silicon.

Use a signed hvf_gic_boot_probe and a disk bootable from NVMe (EFI/BOOT/BOOTAA64.EFI
with fresh vars). Pass --viewer to open the Mac window, or attach it later.
Closing the window detaches it. Power off in Linux to finish; Ctrl-C stops the probe.
All guest writes are discarded. Only run.log and serial.log survive.
"""

import argparse
from contextlib import ExitStack
import ctypes
import os
from pathlib import Path
import shlex
import shutil
import stat
import subprocess
import sys
import tempfile

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS / "live-gates"))
from stop_signals import defer_stop, stoppable  # noqa: E402


def clone_disk(source, disk):
    # Unlike cp -c, clonefile never falls back to copying a whole disk across volumes.
    source = source.resolve(strict=True)
    if not source.is_file():
        sys.exit("Expected a regular Linux raw disk file.")
    if ctypes.CDLL(None, use_errno=True).clonefile(os.fsencode(source), os.fsencode(disk), 0):
        raise OSError(ctypes.get_errno(), "Cannot clone disk; use scratch on the same APFS volume")
    # Finder's Locked flag is inherited too. Only change the private clone.
    flags = disk.stat().st_flags
    if flags & stat.UF_IMMUTABLE:
        os.chflags(disk, flags & ~stat.UF_IMMUTABLE)
    disk.chmod(0o600)


def venus(prefix):
    prefix = prefix.resolve()
    lib = prefix / "lib"
    server = prefix / "libexec/virgl_render_server"
    icd = prefix / "share/vulkan/icd.d/MoltenVK_icd.json"
    files = (server, icd, lib / "libvirglrenderer.dylib", lib / "libMoltenVK.dylib")
    if ":" in str(prefix) or not all(p.is_file() for p in files) or not os.access(server, os.X_OK):
        print("Cannot use Venus; continuing in 2D. Pass the scripts/build-3d-host-stack.sh prefix.", file=sys.stderr)
        return {}
    return dict(
        BRIDGEVM_LINUX_VENUS="1", BRIDGEVM_VIRTIO_GPU_3D="1",
        BRIDGEVM_VIRTIO_GPU_3D_PROTOCOL="venus", BRIDGEVM_VIRTIO_GPU_HOSTMEM_MIB="512",
        DYLD_FALLBACK_LIBRARY_PATH=lib,
        VK_ICD_FILENAMES=icd, RENDER_SERVER_EXEC_PATH=server,
    )


def stop(child, timeout):
    if child is not None and child.poll() is None:
        child.terminate()
        try:
            child.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            child.kill()
            child.wait()


def run_probe(probe, env, log, viewer, console=None):
    # Closing a viewer only detaches it. Keep the guest alive for a new connection.
    child = window = None
    try:
        with defer_stop():
            child = subprocess.Popen([probe.resolve()], env=env, start_new_session=True,
                                     stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT)
        if console:
            return console.serve(child)
        if viewer:
            try:
                with defer_stop():
                    window = subprocess.Popen(viewer, start_new_session=True, stdin=subprocess.DEVNULL)
            except OSError as error:
                print(f"Viewer unavailable ({error}); the VM is still running. Attach with the command above.",
                      file=sys.stderr)
        while window is not None:
            try:
                return child.wait(timeout=1)
            except subprocess.TimeoutExpired:
                if window.poll() is not None:
                    print("Viewer closed. The VM is still running; use the command above to reconnect.", flush=True)
                    window = None
        return child.wait()
    finally:
        stop(window, 5)
        stop(child, 60)


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("disk", type=Path, help="installed Linux raw disk, not an installer")
    parser.add_argument("probe", type=Path, help="path to the signed native HVF probe")
    parser.add_argument("scratch", type=Path, help="existing directory on the disk's APFS volume")
    parser.add_argument("--vars", type=Path, default=Path("/opt/homebrew/share/qemu/edk2-arm-vars.fd"),
                        help="copy this matching UEFI variable store instead of fresh Homebrew QEMU vars")
    parser.add_argument("--cpus", type=int, default=2, help="virtual CPUs, 1–123 (default: 2)")
    parser.add_argument("--memory-mib", type=int, default=3072, help="guest RAM in MiB, 128–261376 (default: 3072)")
    parser.add_argument("--no-network", action="store_true", help="omit the guest network adapter (default: NAT)")
    parser.add_argument("--audio-output", action="store_true",
                        help="request Linux playback on the Mac’s default output (off by default, no microphone)")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--viewer", type=Path, help="open this viewer executable (built with viewer-build.sh)")
    mode.add_argument("--stdio", action="store_true", help="headless JSON lines on stdin/stdout (see scripts/linux/README.md)")
    mode.add_argument("--control-socket", action="store_true", help="print a private session socket for local tools")
    parser.add_argument("--allow-input", action="store_true", help="allow named key taps and short US-layout text with --stdio or --control-socket")
    parser.add_argument("--allow-click", action="store_true", help="allow one left click, double-click or drag per screenshot with --control-socket")
    parser.add_argument("--allow-resize", action="store_true", help="allow a display mode request with --control-socket")
    parser.add_argument("--allow-scroll", action="store_true", help="allow one vertical wheel notch per screenshot with --control-socket")
    parser.add_argument("--venus-prefix", type=Path, help="pinned host stack used to build the probe with --features venus")
    args = parser.parse_args()
    if args.allow_input and not (args.stdio or args.control_socket):
        parser.error("--allow-input requires --stdio or --control-socket")
    if args.allow_click and not args.control_socket:
        parser.error("--allow-click requires --control-socket")
    if args.allow_resize and not args.control_socket:
        parser.error("--allow-resize requires --control-socket")
    if args.allow_scroll and not args.control_socket:
        parser.error("--allow-scroll requires --control-socket")
    if args.stdio and os.isatty(1):
        parser.error("--stdio needs a pipe for stdout. Use --viewer for an interactive session.")
    # ProbeConfig clamps CPUs to machine::MAX_CPUS and requires at least 128 MiB.
    # RAM must fit between machine::RAM_BASE and machine::PCIE_ECAM.base.
    if not 1 <= args.cpus <= 123:
        parser.error("--cpus must be between 1 and 123")
    if not 128 <= args.memory_mib <= 261376:
        parser.error("--memory-mib must be between 128 and 261376")
    run = Path(tempfile.mkdtemp(prefix="linux.", dir=args.scratch.resolve()))
    display, control = run / "display.fb", run / "input.ctl"
    log = run / "run.log"
    try:
        with tempfile.TemporaryDirectory(dir=run) as media, ExitStack() as files:
            disk, nvram = Path(media) / "disk.raw", Path(media) / "vars.fd"
            clone_disk(args.disk, disk)
            shutil.copyfile(args.vars, nvram)
            console = viewer = None
            if args.stdio or args.control_socket:
                sys.path.insert(0, str(SCRIPTS))
                if args.control_socket:
                    from desktop_socket import SocketConsole
                    console = SocketConsole(files, display, control, allow_input=args.allow_input,
                                            allow_click=args.allow_click, allow_resize=args.allow_resize,
                                            allow_scroll=args.allow_scroll)
                else:
                    from desktop_stdio import Console
                    console = Console(files, display, control, allow_input=args.allow_input)
                print(f"Launcher PID: {os.getpid()}\nLogs: {run}", file=sys.stderr, flush=True)
            else:
                control.touch(mode=0o600)
                print(f"Logs: {run}")
                attach = [str(args.viewer.resolve()) if args.viewer else "viewer", str(display), str(control)]
                print("Attach viewer:", shlex.join(attach), flush=True)
                if args.viewer:
                    viewer = attach
            env = dict(
                PATH=os.environ["PATH"], HOME=os.environ["HOME"],
                BRIDGEVM_AARCH64_UEFI_CODE=SCRIPTS.parent / "crates/bridgevm-hvf/firmware/edk2-aarch64-secure-code.fd",
                BRIDGEVM_AARCH64_UEFI_VARS=nvram, BRIDGEVM_AARCH64_UEFI_VARS_WRITABLE="1",
                BRIDGEVM_NVME_DISK=disk, BRIDGEVM_NVME_DISK_WRITABLE="1",
                BRIDGEVM_BOOT_PROBE_STOP_ON_LINUX="0", BRIDGEVM_BOOT_PROBE_WATCHDOG_DISABLED="1",
                BRIDGEVM_RESET_GENERATION="0",  # Stop the probe if this launcher disappears.
                BRIDGEVM_BOOT_PROBE_SERIAL_OUT=run / "serial.log",
                BRIDGEVM_SMP_CPUS=str(args.cpus), BRIDGEVM_RAM_MIB=str(args.memory_mib),
                # GNOME keeps a separate ramfb as a second monitor the viewer can't see.
                # Use the same virtio GPU for firmware and Linux so absolute input maps to one screen.
                BRIDGEVM_VIRTIO_GPU="1",
                BRIDGEVM_DISPLAY_EXPORT_FB=display, BRIDGEVM_DISABLE_XHCI="0", BRIDGEVM_INPUT_CONTROL=control,
                BRIDGEVM_LINUX_KEYBOARD="1",
            )
            if args.audio_output:
                env.update(BRIDGEVM_HDA="1", BRIDGEVM_HDA_COREAUDIO="1")
            if not args.no_network:
                env.update(BRIDGEVM_VIRTIO_NET="1", BRIDGEVM_VIRTIO_NET_BACKEND="nat")
            if args.venus_prefix:
                env.update(venus(args.venus_prefix))
            with log.open("wb") as output:
                status = run_probe(args.probe, env, output, viewer, console)
    finally:
        for path in (control, display, run / "display.cursor", run / "display.fb.iosurface"):
            path.unlink(missing_ok=True)
        if not any(run.iterdir()):
            run.rmdir()
    report = [SCRIPTS / "hvf-terminal-report.sh", "--require-system-off", log]
    clean = status == 0 and subprocess.run(report, stdout=subprocess.DEVNULL if console else None).returncode == 0
    if args.stdio:
        console.send({"event": "exit", "probeExitCode": status, "cleanPowerOff": clean})
    if clean and args.control_socket:
        print("Linux powered off (SYSTEM_OFF).")
    if not clean:
        print(f"No clean Linux power-off confirmed. Check {log}.", file=sys.stderr)
        return status or 1
    return 0


if __name__ == "__main__":
    try:
        sys.exit(stoppable(main))
    except OSError as error:
        sys.exit(str(error))
