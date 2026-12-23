# List saved snapshots and manage powered-off snapshots from the CLI

Run `bridgevm app snapshot-list dev-vm --json` to see the saved snapshots
for a VM without starting it. The `bridgevm.app-snapshot-list.v1` report has
`vmID`, `scope: "saved-snapshots"`, `complete` and `snapshots`, newest first.
Each entry includes its ID, UTC date, whether it has live state, and an optional
user label. Check `complete` before treating an empty list as no snapshots.
Listing does not verify the snapshot files or prove the VM can resume.

Shut down Windows to create, restore or export from the CLI:

```sh
bridgevm app snapshot-create dev-vm
bridgevm app snapshot-restore dev-vm
bridgevm app snapshot-export dev-vm /Volumes/Backup/dev-vm.snapshot --json
```

Use the exact ID from `bridgevm app list`. These commands operate only on a
saved, installed own-HVF Windows VM. Installation-pending and unsupported VM
entries are refused. CLI creation saves the VM's current NVMe disk and
matching UEFI variable store as one managed pair, not the VM's TPM state.
Create and export both resolve
the selected managed generation, so an export after restore cannot silently copy
stale logical originals. Export atomically publishes `disk.raw`, `vars.fd`, and
`manifest.json`, whose hashes are computed from the copied files.
The destination must be absent, an
empty directory or a prior snapshot of exactly those files; anything else, even
Finder metadata, is refused and left intact. Restore uses the newest snapshot
(the app's snapshot list can restore an older one) and verifies it before
selecting the pair. The media lease refuses an active runtime rather than waiting.

If the newest snapshot was [taken in the app while Windows was running](install.md#snapshots),
restore also tries to stage its saved memory and any accompanying volatile TPM
state for the next start. Check the text output or the optional JSON `warning`
field even on exit 0. If that step failed, the disk and boot settings have
already been restored (`complete: true`), but Windows will start as after a
power loss. Do not automatically repeat the restore.

The export destination is the only media path accepted on the command line. It
must be absolute and outside the managed VM bundle. Disk and vars paths come
from the exact saved app-library entry; secrets remain off argv. The bundled
helper must be a canonical regular executable in the BridgeVM installation.
If an export reports a staging directory it cannot identify, choose a fresh
output path or move that directory aside before retrying.

On an exFAT drive, give each export a new folder name. macOS can add hidden
metadata files alongside the disk and UEFI variables. BridgeVM preserves the
earlier export when the folder contains these files.

For create, restore and export, text output describes the host operation and its limitation. JSON uses
`schema: "bridgevm.app-snapshot.v1"` with the operation, exact VM ID,
library path, snapshot path, completion state and refusal reason when present.
A refusal BridgeVM recognizes (the VM is running, there is no snapshot, the
drive is full) gives the app's sentence as the reason and the helper's own
text as `detail`.

Ctrl-C (SIGINT) or SIGTERM stops the running helper and waits for it: the
VM's disk and vars, a new snapshot and an export destination are each left as
they were or complete (a restore leaves the old pair or the snapshot), never a
mix. The command then reports `canceled` (JSON `cancelSignal`) and exits 130
or 143. A canceled create or export also removes its partial copy, the hidden
`.NAME.staging` folder next to the destination.

A restore gives back the disk space of the disk it replaces: the VM's original
disk file keeps its size but no longer holds data, because BridgeVM always uses
the restored copy from then on.

A VM on an exFAT drive can restore a snapshot only once. Each later restore
must swap the folder that holds the restored copy in one step, which exFAT
can't do, so it is refused and the VM is left as it was. Move the VM to an
APFS drive to restore again.

Exit codes are 0 for a completed host operation, 1 for refusal or failure,
130 or 143 when canceled, and 2 for invalid usage. Success does not prove
Windows boots after restore, a guest marker survived, or A19 is complete. Those claims require the live sample and
interruption evidence in the [V1 snapshot scope](windows-arm/snapshot-scope-v1.md).

## Recover a manually moved VM with older snapshot storage

Older snapshot storage binds the managed disk and UEFI variables to their
original absolute paths. If an externally moved VM reports
`unbound managed media exists`, shut it down and return the entire VM bundle
to its exact original location. Use the saved registration for that location.
Run `bridgevm app snapshot-export ID OUTPUT` with a fresh absolute destination
outside the bundle. A successful export confirms that BridgeVM matched the selected
pair and upgraded its storage identity. You can then move the VM through the
app.

If the original location or registration is unavailable, preserve the
moved bundle and recover the complete VM and its registration from a backup.
