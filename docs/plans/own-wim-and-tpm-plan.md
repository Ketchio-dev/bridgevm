# Plan: no copyleft parts in the shipped app

Two groups of outside parts in the release app are copyleft: `wimlib-imagex`
(GPL-3.0-or-later), and GLib, GObject, GIO, GModule, json-glib and libintl
(LGPL-2.1-or-later), which ship with PCRE2 only because the `swtpm` program
needs them. Both groups go. virglrenderer, libepoxy, EDK2, libtpms and OpenSSL
stay: they are permissive.

## 1. wimlib: avoid the need (first, less risk)

Used for: two commands in `scripts/build-hvf-windows-scripted-source.sh`.

| Command | Why it was needed | Instead |
| --- | --- | --- |
| `split install.wim` | `install.wim` is over FAT32's 4 GiB file limit | The installer disk gets a second, exFAT partition that holds `install.wim` as it is. macOS writes exFAT and Windows PE reads it. The firmware still boots from the FAT32 partition. |
| `update boot.wim 2` | puts `winpeshl.ini`, `bvinstall.cmd`, `bvdiskpart.txt` and `bv-file-compare.exe` into Windows PE | `boot.wim` stays as Microsoft made it. The files sit on the FAT32 partition. Windows Setup reads its documented answer file, `sources\autounattend.xml`, whose `windowsPE` pass runs `bvinstall.cmd` (`RunSynchronous`) before Setup shows or changes anything. |

No WIM reader, writer or codec is needed, and Windows' own `dism` still applies
the image.

Main risk: Setup may not look for the answer file on an NVMe disk. The first
live boot decides that. If it does not, the disk is offered as removable media.

Deleted: the wimlib builder, bundler, verifier and their contract test,
`HvfWindowsWimlib.swift`, `winpeshl.ini`, the `--wimlib-runtime` packaging
option and the release step.

Proof: a real Windows 11 Arm installation from the ISO through the product's
source builder and install script, to the success marker and the first boot of
the installed system.

## 2. swtpm: libtpms inside the VMM process

Used for: one `swtpm` process per run, two Unix sockets, and the encrypted state
files `tpm2-00.permall` and `tpm2-00.volatilestate`.

Instead: a `Tpm2Backend` in `bridgevm-hvf` that calls libtpms directly. The TIS
frontend does not change.

- **State.** Same file names, same format (swtpm's header and TLVs, AES-256-CBC,
  HMAC-SHA256 checked before decryption) and same lock file, so existing VMs open
  unchanged. AES and HMAC come from macOS CommonCrypto. A file that exists but
  does not open is an error that stops the start: libtpms makes a new TPM only
  when there is no permanent state file at all, as today. Writes go to a
  temporary file, are flushed, then renamed.
- **Key.** Keychain to app to `hvf-runner` over standard input, as now. The
  runner then writes it to the VMM's standard input instead of swtpm's. Never in
  arguments, environment or files. A guest reset starts a new VMM process, so the
  runner keeps the key until the run ends, then clears it.
- **Reset, suspend, snapshot.** A boot removes unused volatile state and
  power-cycles the TPM. A suspend or running snapshot writes the volatile file. A
  resume loads it and removes it when the resume is final.
- **Trade-off.** The TPM's memory moves from a process of the same user into the
  VMM, which also handles guest input.

Deleted: the swtpm child, its sockets, readiness wait, runtime directory, orphan
cleanup, control protocol and command-line options, the swtpm helper check in the
app, and the bundler for swtpm's library closure. The app then carries libtpms
and libcrypto beside the renderer's two libraries.

Proof: a test opens state written by swtpm 0.10.1; a wrong key or damaged file
is refused and left as it was. Live: a disposable Windows VM whose TPM state came
from swtpm starts on the new backend, suspends, resumes, and is snapshotted and
restored, with the TPM present and the same endorsement key throughout. Test
keys only.

## Then

Notices, licence texts, packaging and verification scripts match what ships. The
app check then refuses any LGPL or GPL library in a release bundle.
