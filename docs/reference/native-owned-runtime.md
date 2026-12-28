# Native owned runtime control

This reference describes the implemented macOS app ownership and stop protocols.
User commands and exit codes are in the [command-line guide](../cli.md).
The contracts below concern retained processes, cleanup observations and media leases.
They do not establish normal Windows shutdown, saved guest work, guest health,
or a release gate result. Product claims remain in
[windows-hvf.json](../../capabilities/windows-hvf.json).

## `bridgevm app` and the running app

Each library has a private folder, `/private/tmp/bridgevm-app-UID/LIBRARY`, named after the library folder's own
identity (user, device and inode). The app that holds the folder's lock owns that library; a second copy cannot
open the same library. The CLI connects to `status.sock` there. Both socket folders must belong to the user with
mode 0700, and both ends check that the other runs as the same user. The app rechecks the library's identity
before admitting each call. Selecting a library in the CLI does not switch the running app to it.

A connection carries one JSON value each way, ended by closing that direction: a
[call](../../apps/macos/Sources/BridgeVMControl/NativeRuntime/NativeRuntimeProtocol.swift) of at most 8 KiB, then its
answer (at most 1 MiB). The VM ID is a single library entry name. An unreadable call or one not admitted within
2 seconds gets no answer and does nothing. A lost reply **after** admission does not undo the operation.

## Status and saved settings

`status` combines two observations. The CLI reads `vm.json` and sends its configuration digest when available.
The app reports [retained sessions](../../apps/macos/Sources/BridgeVMControl/LibraryModelRuntimeStatus.swift),
even for a removed registration. `configurationMatch` compares the retained configuration with the CLI's read;
it is `unknown` if either digest is absent. A mismatch does not transfer ownership or prevent a stop.

- `owned` identifies a runner by token and PID. Its exit may already be recorded while cleanup finishes.
- `attached-observation` is not a run the CLI can stop. `owned-exit-observed` records a past exit.
  `not-observed` says nothing about other processes. A `pendingStart` can precede a runner.
- `complete: true` means the app answered, not that the VM is running. `runtimeState: observed` includes past
  exits and pending starts. An unavailable owner gives `complete: false` and `runtimeState: unobserved`.
- For an inactive, installed HVF VM, `suspendStatePresent` reports saved memory on disk, not whether it can
  be restored. An omitted field is not evidence of a cold boot.

`settings` reads saved choices without contacting the app. `set` sends one change and the saved digest once.
The [owner](../../apps/macos/Sources/BridgeVMControl/NativeRuntime/NativeRuntimeAppSettings.swift) checks the
registration and digest before using the Settings save path. The VM must be stopped, not suspended, with Settings
closed. A lost or unconfirmed reply calls for a fresh read, not an automatic retry.

## Requests to the owner

- `start` names the VM, the `appInstanceID` from `status` and an operation ID. The app uses the current saved
  configuration and the GUI start path. The CLI polls for up to 30 seconds. Repeating an accepted operation
  cannot start the VM again, even if BridgeVM reopened. Success requires a live helper and, for a suspended VM,
  an observed resume, not a guest service response.
- `restart` targets one owned run and its observed `guestBoot`. The app rechecks both before sending
  `shutdown.exe /r /t 0` through Windows Guest Tools or `POWERBUTTON restart` to the Linux VM. The latter
  restarts on power-off within 180 seconds. CLI restart never retries, resumes a paused VM or requests a hard reset.
  Success confirms the request, not a new boot. Compare boot numbers only within the same run.
- `pause`, `resume` and `suspend` also target one owned run and confirm only request acceptance.
  `snapshot-live` submits once and polls the returned ticket, not the save request.
- `install`, `install-status` and `install-cancel` act on the installation the window shows.

## The app and its runner

The app ships its own `hvf-runner`, starts it with a launch manifest and keeps both pipes.

- **stdin:** first the 32-byte vTPM key, only when the VM has encrypted TPM state. The key is never an argument,
  an environment value, a response or a log line. Any byte after it means stop. End of file means the app is gone:
  with a live helper the runner sends `RESUME` and `POWERBUTTON` and waits up to 60 seconds before cancelling.
  Without a helper or if the write fails, it cancels immediately.
- **stdout:** one JSON event per line. `ready` (the media is leased), `helperStarted` with `pid` and `generation`
  (one per guest boot), `helperReaped`, and last `complete` with `failure`: null, `mediaAdmissionFailed`,
  `rollbackCleanupFailed`, `startupFailed` or `helperFailed`. The runner writes `complete` only when its children
  are gone and the media is free. The app ignores lines it does not know.
- **SIGTERM or SIGINT** cancels at once.

## Stopping

A stop is complete when the runner has written `complete` without a failure **and** has exited. The presentation
state `stopped` proves neither.

`stop` selects a single owned run by token and runner PID, never by saved settings. With no owned run,
a pending start or attachment prevents falling back to a past exit. The app retains each VM's last CLI stop
so polls for that run can still get its result after exit. The CLI polls for up to 175 seconds (60 with `--force`).
It reports `stillShuttingDown` only if the wait expires with `guestGrace` as the last phase observed.
Ending the wait does not cancel the run.

The app requests resume before stopping a paused VM. It refuses a normal CLI stop during suspension.
Before `ready`, it skips guest grace and cancels the runner. Otherwise:

- Windows gets `shutdown.exe /s /t 0` when the guest service starts. If the service is already ready, the app
  sends it immediately. If not, or if the agent goes silent, the app can also press the ACPI power button.
- Linux gets `POWERBUTTON` first. After grace, a retry can send `BVQGA shutdown` through the Linux agent
  without a desktop prompt, falling back to the power button.
- Grace expiry allows **Shut Down Again** or a CLI poll to ask again, not to cut power. A Windows lock
  refusal (1271) allows another attempt after 10 seconds.
- Force Stop sends `shutdown.exe /p /f` if the Windows service is ready and allows up to 30 seconds before
  cancelling the runner. Without that service or if the write fails, cancellation is immediate.

To cancel, the runner sends each child TERM, then KILL if needed, and reaps it.
The HVF helper treats TERM as a stop: it saves the UEFI vars and NVMe media (write-back ends with
`F_FULLFSYNC`). After cancellation or an unclean helper exit, the runner also tries to sync the media
before releasing the leases.

Stop phases are `guestGrace`, `cancelling`, `awaitingRunnerExit`, `completed` and
`unconfirmed`. The first failure stays: a clean end after a missed deadline frees the VM for a new start,
but the stop is still reported as failed.

## Fixed bounds

| Limit | Current value and meaning |
| --- | --- |
| Guest grace | Normally 180 seconds before the guest can be asked again; expiry never ends the VM |
| Force Stop / final observation | Up to 30 + 12 seconds |
| Child cancellation | TERM grace (8 seconds, in which the HVF helper saves its media), then KILL |

## Source and deterministic checks

- `bridgevm app`: [socket](../../apps/macos/Sources/BridgeVMControl/NativeRuntime/NativeRuntimeOwner.swift), [the app's answers](../../apps/macos/Sources/BridgeVMControl/NativeRuntime/NativeRuntimeAppHandlers.swift), [socket tests](../../apps/macos/Tests/BridgeVMControlTests/NativeRuntimeOwnerTests.swift).
- The app and its runner: [runner](../../runners/hvf-runner/src/launch_spec.rs), [its stdin](../../runners/hvf-runner/src/owner.rs), [channel](../../apps/macos/Sources/BridgeVMControl/HvfEngine/HvfOwnedRuntimeChannel.swift), [controller](../../apps/macos/Sources/BridgeVMControl/HvfEngine/HvfOwnedRunController.swift), [children](../../crates/bridgevm-hvf-runtime/src/owned_child.rs).
- CLI: [start admission](../../apps/macos/Tests/BridgeVMControlTests/LibraryModelOwnedRuntimeStartTests.swift), [waiting](../../apps/macos/Tests/BridgeVMControlTests/NativeCLIStartTests.swift), [status and restart](../../apps/macos/Tests/BridgeVMControlTests/HvfRuntimeStatusOwnedTests.swift), [stop selection](../../apps/macos/Tests/BridgeVMControlTests/NativeCLIStopTargetTests.swift), [saved changes](../../apps/macos/Tests/BridgeVMControlTests/NativeCLISetTests.swift).
- Lifecycle checks: [controller faults and deadlines](../../apps/macos/Tests/BridgeVMControlTests/HvfOwnedRuntimeControllerTests.swift), [retention](../../apps/macos/Tests/BridgeVMControlTests/HvfOwnedRuntimeRetentionTests.swift), [the runner through its pipes](../../runners/hvf-runner/tests/owned_run.rs), [paired Rust/native CLI route](../../apps/macos/Tests/BridgeVMControlTests/HvfOwnedRunnerCLITests.swift).

These tests use synthetic media and harmless child fixtures, including an actual
runner/CLI route without App.main or a live VM. Source and passing deterministic
tests do not replace commit-specific hosted CI or physical-hardware gate receipts.
