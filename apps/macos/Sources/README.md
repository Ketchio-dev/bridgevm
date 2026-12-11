# BridgeVM macOS sources

`apps/macos/Package.swift` is one SwiftPM package. Its name, `BridgeVMApp`, is
historical; it stays because it prefixes the app's resource bundle
(`BridgeVMApp_BridgeVMControl.bundle`) that the packager copies into the app.

## Targets

- `BridgeVMControl/` is the shipped app, packaged as `BridgeVM.app`. It holds
  the SwiftUI/AppKit library, create/import/install sheets, VM display and
  settings, and:
  - `HvfEngine/`: drives the Windows HVF runtime (the bundled
    `hvf_gic_boot_probe` and `hvf-runner`), the BVAGENT guest channel,
    clipboard/share, window inventory and Windows ISO installation;
  - `NativeRuntime/`: the app-owned runtime and install control used by both
    the GUI and the command line;
  - `NativeCLI/`: the command-line verbs the `bridgevm app …` CLI forwards to
    the app;
  - `AppUIHost*`: a DEBUG-only UI host (`BRIDGEVM_APP_UI_HOST`) for the UI
    contract tests; a release build with that flag does not compile.
- `BridgeVMWindowProtocol/` parses guest window rows, changes and replies.
  `BridgeVMControl` decides which windows to show and owns the AppKit windows.
- `BridgeVMRuntimeIO/` owns file and pipe framing, log cursors, change
  notifications and control writes. It has no app dependency. The app decides
  when a command is allowed; the transport never starts a VM or retries a
  partial command.
- `BridgeVME2EContract/` validates the isolated work directories and request
  keys shared by the app and the end-to-end driver. The driver does not depend
  on the window protocol or runtime I/O.
- `BridgeVMProductE2E/` is the product end-to-end driver (T17/T19/A9 lanes). The
  packager installs it inside the app as a separate helper app; it drives the
  real app through Accessibility and is not a user-facing feature.

HVF is the app's only engine. A saved VM whose `backendKind` names a removed
engine (`fast-vz`, `qemu-compat`) is listed as unsupported
(`BackendKind.unsupported`, `UnsupportedEngineBackend`): it cannot start and its
files are never changed automatically, but the user can still delete it.

## Tests

- `Tests/BridgeVMControlTests` and `Tests/BridgeVMProductE2ETests` are XCTest
  targets. Without Xcode,
  `scripts/run-xctest-shim-suites.sh` runs them under a small XCTest shim.
  `scripts/run-control-xctest.sh` runs the app product-flow selection with
  Apple XCTest.
- `Tests/BridgeVMAppUIHostTests` checks the DEBUG UI host contracts of
  `BridgeVMControl`.
- `Tests/*SwiftTests` are swift-testing suites run by `scripts/run-swift-tests.sh`.

## Build and package

```sh
swift build --package-path apps/macos
```

builds every product for development. The distributable app comes from
`apps/macos/scripts/package-hvf-control-app.sh`; see
[Build the current source](../../../docs/install.md#build-the-current-source)
for its native dependencies and usage.
