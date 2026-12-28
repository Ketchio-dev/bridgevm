# BridgeVM macOS sources

[Package.swift](../Package.swift) keeps the historical package name
`BridgeVMApp` because it prefixes the resource bundle the packager copies
into the app (`BridgeVMApp_BridgeVMControl.bundle`).

## Targets

- [BridgeVMControl](BridgeVMControl/) is the shipped app, packaged as
  `BridgeVM.app`. It holds the SwiftUI/AppKit library, VM creation and import,
  display and settings. These directories are part of the same target:
  - [HvfEngine](BridgeVMControl/HvfEngine/) drives the bundled `hvf-runner`
    and `hvf_gic_boot_probe`, the Windows BVAGENT channel and ISO installation.
    [Experimental Linux guests](BridgeVMControl/HvfEngine/HvfLinuxGuest.swift)
    share the engine, session and display, but do not use BVAGENT.
  - [NativeRuntime](BridgeVMControl/NativeRuntime/) manages library ownership
    and handles runtime and install requests in the open app.
  - [NativeCLI](BridgeVMControl/NativeCLI/) implements `bridgevm app …`.
- [BridgeVMWindowProtocol](BridgeVMWindowProtocol/) parses guest window rows,
  changes and replies. `BridgeVMControl` decides which windows to show and
  owns the AppKit windows.
- [BridgeVMRuntimeIO](BridgeVMRuntimeIO/) owns file and pipe framing, log
  cursors, change notifications and control writes. It has no app dependency.
  The app decides when a command is allowed; the transport never starts a VM
  or retries a partial command.
- [BridgeVME2EContract](BridgeVME2EContract/) validates the isolated work
  directories and request keys shared by the app and the end-to-end driver.
  It is the only other SwiftPM target the driver depends on.
- [BridgeVMProductE2E](BridgeVMProductE2E/BridgeVMProductE2EMain.swift) is the
  packaged Accessibility helper for end-to-end tests. Its entry point selects
  `T17ProductRunner` for ISO installation or `A9ImportProductRunner` for
  installed-disk import. It is not a user-facing feature.

HVF is the app's only engine. A saved VM whose `backendKind` names a removed
engine (`fast-vz`, `qemu-compat`) is listed as unsupported
(`BackendKind.unsupported`, `UnsupportedEngineBackend`): it cannot start and its
files are never changed automatically, but the user can still delete it.

## App and CLI entry points

[BridgeVMControlMain](BridgeVMControl/BridgeVMControlMain.swift) calls
[NativeRuntimeAppOwner.prepareOrExit](BridgeVMControl/NativeRuntime/NativeRuntimeAppOwner.swift)
before starting SwiftUI.

- For `--cli`, [ControlCommandDispatch](BridgeVMControl/ControlCommandDispatch.swift)
  runs [NativeCLI](BridgeVMControl/NativeCLI/NativeCLI.swift) and exits. For
  requests sent to the running app, follow
  [NativeRuntimeAppHandlers](BridgeVMControl/NativeRuntime/NativeRuntimeAppHandlers.swift).
- For a GUI launch, the app takes ownership of the library, then
  [BridgeVMControlApp](BridgeVMControl/BridgeVMControlApp.swift) uses
  [LibraryStartupCoordinator](BridgeVMControl/LibraryStartupCoordinator.swift)
  to load the model for [ContentView](BridgeVMControl/ContentView.swift).

## Where a running VM changes state

Start at [HvfEngineSession](BridgeVMControl/HvfEngine/HvfEngineSession.swift).
It owns the observable state, timers and bound VMM channel. A normal `poll()`
reads one batch of `run.log`. Paste and caret replies run first, then agent
events and window updates. The session checks the runner before flushing
resize and ordered input. Preserve that order when adding a consumer.

The [Session directory](BridgeVMControl/HvfEngine/Session/) groups extensions
of the same main-actor session and their supporting types. Launch, input and
rendering helpers also live directly in [HvfEngine](BridgeVMControl/HvfEngine/).

| Change | Start here |
| --- | --- |
| Start a VM from the GUI or CLI | `requestGUIStart` in [HvfGUIStartAdmission](BridgeVMControl/HvfEngine/HvfGUIStartAdmission.swift), then [HvfGUIStartWorker](BridgeVMControl/HvfEngine/HvfGUIStartWorker.swift) |
| Attach, stop, quit or wait for the runner | `HvfSessionLifecycle` and `HvfEngineSessionOwnedStop` |
| Replay an existing run or drain diagnostics at shutdown | `HvfSessionRunLog`: the cursor and open command frame have the same lifetime |
| Handle Guest Tools starting or Windows rebooting | `HvfEngineSessionAgentEvents`: a guest reset closes the command gate; re-READY alone does not |
| Send a Windows agent command, including one waiting behind input | `HvfSessionAgentControl`: check service readiness at the actual write |
| Change key, paste, pointer or resize behavior | `HvfSessionInput` and `HvfSessionDisplay` |
| Switch between basic and ordered Windows input | [HvfSessionInputRouter](BridgeVMControl/HvfEngine/HvfSessionInputRouter.swift) chooses the route; `HvfSessionInputDriver` polls it and `HvfOrderedInputQueue` tracks confirmations |
| Trace frames shared by the VM window and App Windows | [HvfFramebufferFrameSource](BridgeVMControl/HvfEngine/HvfFramebufferFrameSource.swift) |
| Save clipboard or network settings | `HvfSessionPreferences` and `HvfLibraryPreferenceSave` |

## Tests

- [BridgeVMControlTests](../Tests/BridgeVMControlTests/) and
  [BridgeVMProductE2ETests](../Tests/BridgeVMProductE2ETests/) are XCTest
  targets. [scripts/run-app-tests.sh](../../../scripts/run-app-tests.sh) builds
  their helper binaries and forwards extra arguments to `swift test`.
- [BridgeVMControlSwiftTests](../Tests/BridgeVMControlSwiftTests/) uses Swift
  Testing outside SwiftPM. [scripts/run-swift-tests.sh](../../../scripts/run-swift-tests.sh)
  compiles each suite with the files listed in its first-line `// sources:` header.

## Build and package

```sh
swift build --package-path apps/macos
```

builds every product for development. The distributable app comes from
[package-hvf-control-app.sh](../scripts/package-hvf-control-app.sh); see
[Build the current source](../../../docs/install.md#build-the-current-source)
for its native dependencies and usage.
