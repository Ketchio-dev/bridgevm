# Native owned runtime control

This reference describes the implemented macOS app ownership and stop protocols.
User commands and exit codes are in the [command-line guide](../cli.md).
The contracts below concern retained processes, cleanup observations and media leases.
They do not establish normal Windows shutdown, saved guest work, guest health,
or a release gate result. Product claims remain in
[windows-hvf.json](../../capabilities/windows-hvf.json).

## `bridgevm app` and the running app

Each library has a private folder, `/private/tmp/bridgevm-app-UID/LIBRARY`, named after the library folder's own
identity. The app that holds the folder's lock owns the library; a second copy of BridgeVM is refused. The CLI connects
to the socket in it. Both folders must belong to the user with mode 0700, and both ends check that the other runs as the
same user. This is a local account boundary, not a remote authentication protocol.

A connection carries one JSON value each way, ended by closing that direction: a
[call](../../apps/macos/Sources/BridgeVMControl/NativeRuntime/NativeRuntimeProtocol.swift) of at most 8 KiB, then its
answer. The VM ID must name a folder in the library. A call the app cannot read, or has not reached within 2 seconds,
gets no answer and does nothing.

- `start` names the VM and an operation ID. The app starts the VM's current saved configuration through the GUI start
  path, so a CLI start and a Start click share admission, readiness checks, key handling and error text. The CLI asks
  again until the VM has started, for up to 30 seconds; the app starts it once per operation ID.
- `stop` names the VM and the run's token and PID; saved settings play no part. The CLI asks again until the stop ends,
  for up to 175 seconds (60 with `force`), then says that the VM is still shutting down; the app keeps each VM's last CLI stop, so the answer outlives the run.
- `pause`, `resume`, `suspend` and `set` are sent once. After a lost answer the CLI says that it can't confirm them.
- `install`, `install-status` and `install-cancel` act on the installation the window shows.

A refusal carries one plain sentence, which the CLI prints.

The app uses the library and session it already has. It never creates a model, attaches, or looks for a replacement
process for a call, and it does not stop a VM another app started.

## The app and its runner

The app ships its own `hvf-runner`, starts it with a launch manifest and keeps both pipes.

- **stdin:** first the 32-byte vTPM key, only when the VM has encrypted TPM state. The key is never an argument,
  an environment value, a response or a log line. Any byte after it means stop. End of file means the app is gone:
  the runner presses the guest's power button, waits up to 60 seconds for it to turn off, then cancels.
- **stdout:** one JSON event per line. `ready` (the media is leased), `helperStarted` with `pid` and `generation`
  (one per guest boot), `helperReaped`, and last `complete` with `failure`: null, `mediaAdmissionFailed`,
  `startupFailed` or `helperFailed`. The runner writes `complete` only when its children are gone and the
  media is free. The app ignores lines it does not know.
- **SIGTERM or SIGINT** cancels at once.

## Stopping

A stop is complete when the runner has written `complete` without a failure **and** has exited. The presentation
state `stopped` proves neither.

If ready, the app allows a guest shutdown grace interval. Once the guest service
is observed, it appends one `shutdown.exe /s /t 0` to the guest control file. If the service is not observed
when the stop is admitted, the app first presses the guest's ACPI power button once
(`POWERBUTTON` in `input.ctl`). A confirmed Force Stop may add
one `shutdown.exe /p /f` and cancels the runner 30 seconds later. Nothing else ends a VM that is
still shutting down: past the grace the app offers Force Stop and Shut Down Again, and a CLI stop asks Windows
again. A locked Windows refuses the request, so the app lets it go again after 10 seconds. While the VM is
being suspended, a CLI stop without `force` is refused. A stop before `ready` skips the guest grace.

To cancel, the runner sends each child TERM, then KILL if needed, and reaps it.
The HVF helper treats TERM as a stop: it saves the UEFI vars and NVMe media (write-back ends with
`F_FULLFSYNC`). If it ends any other way, the runner syncs the media itself before it lets go of the leases.

Stop phases are `guestGrace`, `cancelling`, `awaitingRunnerExit`, `completed` and
`unconfirmed`. The first failure stays: a clean end after a missed deadline frees the VM for a new start,
but the stop is still reported as failed.

## Fixed bounds

| Limit | Current value and meaning |
| --- | --- |
| Guest grace | 180 seconds, after which Windows can be asked again; it never ends the VM |
| Force Stop / final observation | Up to 30 + 12 seconds |
| Child cancellation | TERM grace (8 seconds, in which the HVF helper saves its media), then KILL |

## Source and deterministic checks

- `bridgevm app`: [socket](../../apps/macos/Sources/BridgeVMControl/NativeRuntime/NativeRuntimeOwner.swift), [the app's answers](../../apps/macos/Sources/BridgeVMControl/NativeRuntime/NativeRuntimeAppHandlers.swift), [socket tests](../../apps/macos/Tests/BridgeVMControlTests/NativeRuntimeOwnerTests.swift).
- The app and its runner: [runner](../../runners/hvf-runner/src/launch_spec.rs), [its stdin](../../runners/hvf-runner/src/owner.rs), [channel](../../apps/macos/Sources/BridgeVMControl/HvfEngine/HvfOwnedRuntimeChannel.swift), [controller](../../apps/macos/Sources/BridgeVMControl/HvfEngine/HvfOwnedRunController.swift), [children](../../crates/bridgevm-hvf-runtime/src/owned_child.rs).
- CLI: [start admission](../../apps/macos/Tests/BridgeVMControlTests/LibraryModelOwnedRuntimeStartTests.swift), [waiting](../../apps/macos/Tests/BridgeVMControlTests/NativeCLIStartTests.swift).
- Lifecycle checks: [controller faults and deadlines](../../apps/macos/Tests/BridgeVMControlTests/HvfOwnedRuntimeControllerTests.swift), [retention](../../apps/macos/Tests/BridgeVMControlTests/HvfOwnedRuntimeRetentionTests.swift), [the runner through its pipes](../../runners/hvf-runner/tests/owned_run.rs), [paired Rust/native CLI route](../../apps/macos/Tests/BridgeVMControlTests/HvfOwnedRunnerCLITests.swift).

These tests use synthetic media and harmless child fixtures, including an actual
runner/CLI route without App.main or a live VM. Source and passing deterministic
tests do not replace commit-specific hosted CI or physical-hardware gate receipts.
