# Native owned runtime control

This reference describes the implemented macOS app ownership and stop protocols.
User commands and exit codes are in the [command-line guide](../cli.md).
The contracts below concern retained processes, cleanup observations and media leases.
They do not establish normal Windows shutdown, saved guest work, guest health,
or a release gate result. Product claims remain in
[windows-hvf.json](../../capabilities/windows-hvf.json).

## Two protocol boundaries

| Boundary | Transport | Schema and operations |
| --- | --- | --- |
| CLI → running app | Private Unix socket, one request per connection | Read-only status v1; separate control v4 `stop` / `stopStatus`; start v2 `start` / `startStatus` |
| App → retained runner | The runner's stdin and stdout | The vTPM key and a stop in; one JSON event per line out |

The existing status request `bridgevm.app-runtime-request.v1` and response
`bridgevm.app-runtime.v1` retain their `app-observation` scope and APIs.
Control uses `bridgevm.app-runtime-control-request.v4` and
`bridgevm.app-runtime-control.v4`, with scope `app-owned-runtime-control`, on the
same endpoint. The command result `bridgevm.app-stop.v2` is a separate CLI envelope.

App messages prefix each JSON payload with its four-byte big-endian length.
Both ends are BridgeVM binaries, so decoders ignore unknown fields, key order
and spacing; the size limits still apply. The app routes a request by its
`schema` field.

## App admission and durable operations

The endpoint is selected from the account and the physical library directory
identity. Its private directories and socket are checked by retained file identity,
type, owner and mode; peers must have the same effective UID. The owner checks its
permanent lock file (regular, 0600, owned by the account, one link) once when it
takes the `flock`, and holds that lock for the whole app session. Each request is
decoded and checked once by the server (frame size, schema, library identity, a
VM ID that names a folder in the library); handlers trust it afterwards, and the CLI
trusts the answer. This is a
local account ownership boundary, not a remote authentication protocol.

A start request names only the library, VM ID, app instance and operation ID. The
app starts the VM's current saved configuration through the GUI start path, so a
CLI start and a Start click share admission, readiness checks, key handling and
error text. Start failures carry that path's sentence in the observation's
`failure`. Start and stop refusals use only `ownerChanged`, `operationUnknown`
(the CLI then retries its admission) and `refused`, and always carry one plain
sentence in `reason`, which the CLI prints.

A stop request binds the library identity, canonical VM ID, app instance UUID,
run token and retained runner PID; the app stops only the retained run with that
token and PID. Saved settings play no part, so later registration edits neither
retarget nor refuse it. Missing registrations can still have retained runs. Install
requests (`bridgevm.app-install-control-request.v2`) likewise name only the library,
VM ID, app instance and operation ID; the app installs the VM's current saved
configuration.

The MainActor router uses an existing model
and exact retained session, without creating a model, attaching, scanning for a
replacement process, or launching the app. Unsupported legacy launches and attached
observations are refused. Multiple owned candidates are ambiguous. An attached
observation cannot be hidden by selecting an older, completed owned run.

The ledger reserves the operation before callbacks or effects. Repeating an ID
with its exact target returns the retained operation; reusing it for another
target is refused. A fresh ID for the same retained target returns the canonical
existing operation ID, which subsequent `stopStatus` requests must use.
Tickets remain queryable after client disconnect, model removal or later session
replacement. They live only in that app instance; no restart recovery is implied.
An unknown `stopStatus` never creates an operation, and a reentrant request during
reservation has no extra effect. The start and stop ledgers keep the newest 256
finished operations for status queries and drop older finished ones; operations
still in progress are always kept, and history never refuses a new request.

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
one `shutdown.exe /p /f` and cancels the runner 30 seconds later. The CLI's stop
cancels the runner when the grace ends; the app's Shut Down and quit keep
waiting and offer Force Stop instead. A stop before `ready` skips the guest grace.

To cancel, the runner sends each child TERM, then KILL if needed, and reaps it.
The HVF helper treats TERM as a stop: it saves the UEFI vars and NVMe media (write-back ends with
`F_FULLFSYNC`). If it ends any other way, the runner syncs the media itself before it lets go of the leases.

Stop phases are `guestGrace`, `cancelling`, `awaitingRunnerExit`, `completed` and
`unconfirmed`. The first failure stays: a clean end after a missed deadline frees the VM for a new start,
but the stop is still reported as failed.

## Fixed bounds

| Limit | Current value and meaning |
| --- | --- |
| App request / response payload | 8,192 / 65,536 bytes |
| App exchanges | 2 seconds each; four admitted connection slots, retained until handler and I/O finish |
| App ledger | Newest 256 finished operations per app instance; in-progress ones are always kept |
| Guest grace / final observation | Up to 180 + 12 monotonic seconds; cancellation can shorten, never extend, the deadline |
| CLI wait | One 210-second monotonic deadline including initial status; individual exchanges keep their 2-second bound |
| Child cancellation | TERM grace (8 seconds for the HVF helper, which saves its media; 2 for swtpm), then KILL |

CLI transport retries preserve the target and admitted operation. A lost submit
reply is queried before retrying the same unconfirmed admission ID. The wait never
falls back to an attached runtime or starts an owner. A late reply is not success.

## Source and deterministic checks

- Outer schemas: [control DTOs](../../apps/macos/Sources/BridgeVMControl/NativeRuntime/NativeRuntimeControlProtocol.swift); request checks and routing: [router](../../apps/macos/Sources/BridgeVMControl/NativeRuntime/NativeRuntimeRequestRouter.swift).
- Admission and waiting: [start ledger](../../apps/macos/Sources/BridgeVMControl/NativeRuntime/NativeRuntimeStartLedger.swift), [app router](../../apps/macos/Sources/BridgeVMControl/NativeRuntime/NativeRuntimeAppControlRouter.swift), [operation ledger](../../apps/macos/Sources/BridgeVMControl/NativeRuntime/NativeRuntimeStopLedger.swift), [CLI waiter](../../apps/macos/Sources/BridgeVMControl/NativeCLI/NativeCLIStopWaiter.swift).
- The app and its runner: [runner](../../runners/hvf-runner/src/launch_spec.rs), [its stdin](../../runners/hvf-runner/src/owner.rs), [channel](../../apps/macos/Sources/BridgeVMControl/HvfEngine/HvfOwnedRuntimeChannel.swift), [controller](../../apps/macos/Sources/BridgeVMControl/HvfEngine/HvfOwnedRunController.swift), [children](../../crates/bridgevm-hvf-runtime/src/owned_child.rs).
- Boundary checks: [socket contracts](../../tests/integration/native-runtime-transport-contract.py), [start admission](../../apps/macos/Tests/BridgeVMControlTests/LibraryModelOwnedRuntimeStartTests.swift), [CLI waiting](../../apps/macos/Tests/BridgeVMControlTests/NativeCLIStopTests.swift).
- Lifecycle checks: [controller faults and deadlines](../../apps/macos/Tests/BridgeVMControlTests/HvfOwnedRuntimeControllerTests.swift), [retention](../../apps/macos/Tests/BridgeVMControlTests/HvfOwnedRuntimeRetentionTests.swift), [the runner through its pipes](../../runners/hvf-runner/tests/owned_run.rs), [paired Rust/native CLI route](../../apps/macos/Tests/BridgeVMControlTests/HvfOwnedRunnerCLITests.swift).

These tests use synthetic media and harmless child fixtures, including an actual
runner/CLI route without App.main or a live VM. Source and passing deterministic
tests do not replace commit-specific hosted CI or physical-hardware gate receipts.
