# Control a saved Windows installation from the CLI

```sh
bridgevm app install dev-vm
bridgevm app install-status dev-vm --json
bridgevm app install dev-vm # only after failed/cancelled becomes terminal
bridgevm app readiness dev-vm
# After starting and shutting down the new VM once in the app:
bridgevm app start dev-vm
bridgevm app status dev-vm
bridgevm app stop dev-vm
bridgevm app install-cancel dev-vm
```

Use the exact ID from `bridgevm app list`; retry only after terminal failure or cancellation.
A compatible app must already own the library. These commands open no window or other lifecycle.

`install` starts or reuses the pending installation request saved when the VM was
created. Required ISO and signed payload inputs must already be sealed in its bundle.
It accepts no ISO, password, recovery key, unattended secret or driver path.
When creating from the CLI, pass `--fetch-drivers` to seal the drivers during
creation. [Create a Windows VM from the CLI](app-cli-create.md)

The app binds the operation to its current instance, canonical library and exact VM ID,
and installs that VM's current saved configuration. If `vm.json` changed since the app
last read it, the app reads the library once, as the manual refresh does. It admits only a
saved own-HVF Windows VM whose `installPending` value is true. An ambiguous registration,
running VM, UI-started installation, storage mutation, or other reserved work refuses admission.

Plan construction runs outside the main actor because older requests may need ISO hashing. The app reserves the operation first and retains that
reservation if the CLI disconnects. Before creating a session it checks the app
owner, library identity, saved configuration, request metadata, and plan again.
A changed input produces a terminal failure and no installation session.

`install-status` reads the retained phase, cancellation availability, failure and
a bounded tail of recent host installation logs. After the app reports `done`, that
result is recent history in the running app, not a permanent receipt. It may be
forgotten when the app quits, admits more work, or no longer finds the same VM
bundle. `install-cancel` requests cancellation only while the retained operation
permits it. Cancellation during
plan preparation prevents session creation. Once finalization or recovery owns
installation media, the existing recovery rules decide what must be preserved;
the CLI cannot force-delete media or journals.

The initial `install` command returns after the running app accepts or finds the operation;
`Installation started.` never means Windows installation finished. Repeating the same
internal operation ID is idempotent, and concurrent clients observe the retained operation.
A later explicit invocation creates a retry only after the previous operation is terminal
and the VM is still pending installation.

Text and JSON report app-owned host installation state, not guest boot, display readiness, driver behavior or a release criterion. Automated
protocol and model tests likewise do not replace live hardware evidence.

JSON uses `schema: "bridgevm.app-install-command.v2"` and
`scope: "app-owned-install"`. It includes the command, VM and library identity,
app instance, requested operation ID, disposition, observation and refusal when
available. Observation phases are `preparingPlan`, `validating`,
`preparingSource`, `installing`, `finalizing`, `recovering`, `cancelling`, `done`,
`failed`, and `cancelled`.

Exit codes are 0 when the requested control exchange is accepted or observed, 1
when it is refused or unavailable, and 2 for invalid usage. An `install` response
already carrying a failed or cancelled observation returns 1. A successful exit
from `install` means work was accepted or found; it never means Windows finished
installing.
