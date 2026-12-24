# BridgeVM V1 snapshot scope

Status: **owner-approved for V1** (2026-07-30).

Shut down Windows and open **Settings → Snapshots** for the saved VM. Enter a
name if you want one, then choose **Create Snapshot** to save the Windows disk
and its matching boot settings. The VM's TPM is not part of a snapshot, so
restoring one leaves the TPM as it is now.

## Decision

The approved V1 scope is **cold snapshots only**:

- the VM must be powered off before create or restore;
- a snapshot contains the Windows NVMe disk image and its matching UEFI variable
  store;
- restore replaces both files as one versioned pair;
- creating/restoring a snapshot while the VM is running is rejected;
- a snapshot holds no RAM, vCPU or device state. Suspend (one saved session, used once by the next start) is
  separate: [decision](../decisions/hvf-windows-v1-suspend-decision.md).

This is the owner decision for V1 criterion B5. The product promise must call
this “Snapshot” or “Powered-off snapshot”, not “Save state” or “Suspend”, which
would imply live execution state.

## Snapshots of a running Windows (December 22, 2026)

The operator asked for every Parallels feature after this decision, so the app
can now also create a snapshot while Windows runs. The V1 criterion above and
its evidence are about powered-off snapshots and have not changed; this is not
yet release-verified.

- `SAVE <folder>` on `input.ctl` stops every vCPU, finishes and flushes disk
  writes, saves the VM as Suspend does, clones the disk and UEFI variables, and
  lets Windows run on. All of it is one moment.
- The clones become a normal snapshot with the same manifest and hashes. The
  memory (`.state`) and the TPM's volatile state (`.tpm`) are files beside it.
- Restore puts back the disk and variables first and the memory last. The next
  start continues Windows. If the memory can't be put back or used, the disk
  is still one that starts as after a power loss.
- Not available with 3D graphics, with data disks, while the Guest Tools drive
  is attached, or on a drive that can't clone files. Restore still needs
  Windows shut down.

## Why this boundary

This was the state on July 30, 2026. The section above says what changed since.

The repository has two different mechanisms that must not be conflated.

1. `create_snapshot` copies a powered-off disk/vars pair under one lease
   (`crates/bridgevm-hvf/src/snapshot_pair.rs`). This is the correct primitive
   for that pair.
2. `VirtPlatform::snapshot_state` serializes substantial device state and has a
   matching restore method (`crates/bridgevm-hvf/src/platform_virt/snapshot.rs`),
   but it is used only by probe checkpoint glue. BridgeVMControl has no product
   path that atomically captures guest RAM, all vCPU architectural state,
   CoreAudio/renderer external state, disk write ordering, and that device blob.

A live snapshot built from only the second mechanism would be unsafe: restored
Windows could observe device/RAM/disk generations that never coexisted. Calling
that a V1 snapshot would overstate what is implemented.

## V1 acceptance boundary

A future V1 implementation is complete only when it proves all of:

1. snapshot creation refuses a running VM;
2. disk and vars are copied to a temporary snapshot directory and atomically
   renamed into place together;
3. a manifest records format version, source VM identifier, byte sizes, and
   SHA-256 for both files;
4. restore verifies both hashes before replacing either live file;
5. a restored powered-off snapshot boots Windows and preserves a guest-created
   marker file;
6. interrupted create/restore leaves either the old complete pair or the new
   complete pair, never one file from each.

## Designated build on November 24, 2026

The powered-off snapshot criterion passed on the designated hosted package.
Windows restored its original file in ten independent VMs. Disk-full and
process-interruption checks preserved complete disk and UEFI vars pairs.
[Measurements and recovery limits](evidence/a19-snapshot-interruption-20261123.md#designated-build-on-november-24)

## Historical evidence boundary (2026-09-17; superseded)

Superseded: A19 has been PROVEN since the designated build on November 24,
2026 (above). This section records the state on 2026-09-17, when A19 was
still open. Use its generated entry in [current status](../../STATUS.md) for
capability wording and known defects.

The previous claim that interrupted restore satisfied item 6 was retracted
following an [eight-byte mixed-pair counterexample](evidence/a19-restore-atomicity-defect-20260912.md).
The current implementation selects a complete managed generation, so consumers
must resolve the current disk and vars through the managed-pair API.

Item 5 now has [two separate single-run observations](evidence/a19-managed-pair-20260912.md):
a normal managed restore boot and a restore/relocation boot on different code
revisions. Each has sample count 1; they are not pooled and do not close A19.
Full interrupted-operation safety, raw export and product lifecycle coverage
remain unproven. The historical assessment below is retained to show what was
previously claimed and later corrected.

The native app CLI now exposes the existing managed-pair create, verify and
restore path for one exact saved VM ID. Its deterministic checkpoint is recorded
in the [native app snapshot CLI evidence](../history/windows-hvf/native-app-snapshot-cli-deterministic-20260917.md).
This closes a command-surface gap only: no Windows boot, guest marker,
interrupted-operation sample or raw export was added, so A19 remained OPEN at
that point.

## Historical assessment (2026-08-04; superseded)

The following is the earlier assessment, not current acceptance status.

Items 1, 2, 3, 4 and 6 are implemented in
`crates/bridgevm-hvf/src/snapshot_pair.rs` and covered by 35 tests, including
the ones that would otherwise be assumed: a refused snapshot leaves no
directory, a tampered snapshot does not restore and does not touch the live
pair, and an interrupted create leaves the previous snapshot still verifying.

Two adjacent defects were fixed at the same time, because they made an atomic
pair impossible regardless of what this module did. `WritableMedia::persist`
used a truncating `fs::write` for UEFI variables, and
`DiskBackend::export_to_path` called `flush()` with no `fsync`, so its bytes
were not on disk when it returned. Both now write to a temp file, fsync,
rename, and fsync the parent.

The byte quota named in the criterion is implemented as a ceiling on the
copy-on-write overlay (`crates/bridgevm-hvf/src/nvme/disk.rs`), which
was previously unbounded: a guest writing across a 64 GiB read-only image
could consume 64 GiB of host RAM.

**Item 5 is not proven.** No powered-off snapshot has been taken of a real
Windows guest, restored, and booted to check a guest-created marker survives.
A19 therefore stays open. The mechanism is tested; the end-to-end claim is not
yet earned.

## Deferred to V2

Live save/resume requires a quiesce protocol and atomic capture of RAM, every
vCPU, all device state, renderer/3D external resources, audio, timers, and
storage. That work remains valuable, but it is explicitly outside V1 rather
than an implicit partial feature.
