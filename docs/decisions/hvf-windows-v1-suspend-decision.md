# Windows HVF v1 suspend decision

Status: superseded (2026-12-22). BridgeVM now saves a running Windows VM to
disk and continues it; the text below is the v1 decision it replaces.

How each v1 condition is met (`examples/hvf_gic_boot_probe/suspend.rs`,
`src/checkpoint/saved_vm.rs`):

- **Several vCPUs:** every vCPU stops at the pause gate and reads its own
  registers on its own thread; a resume sets them the same way.
- **Owner threads:** the guest's counter continues where it stopped, on every
  vCPU, before the first guest instruction.
- **Same machine:** the file records the CPUs, memory, devices, each disk's
  length and modification time, and the contents of the UEFI variables. A
  start that differs is refused before a vCPU runs, and the file is kept.
- **Quiesce:** disk I/O in flight finishes and the disks are made durable
  before their dates are recorded. Windows takes no part, as in a pause; its
  clock is set again when Guest Tools reconnects.
- **Interruption:** the file appears under its name only once it is whole and
  is removed before the resumed guest's first instruction, so a kill leaves
  either a VM to continue or a Windows that boots as after a power loss.

A VM with 3D graphics, or with the Guest Tools drive attached, can't be
suspended. A suspend file is not portable between BridgeVM versions or Macs.

## The v1 decision

Status then: accepted for v1 (2026-07-22)

BridgeVM's custom Windows HVF engine does not expose suspend/resume as a v1
product capability. The UI must direct users to shut down and start the VM
again. This is a deliberate fail-closed boundary, not an untracked omission.

The probe contains an experimental, versioned checkpoint format for RAM, vCPU,
GIC, and emulated-device state. Checkpoint commits are atomic and durable and a
successful capture exits the probe, but the path is not a product suspend
contract because it currently:

- accepts only one vCPU;
- has no owner-thread rendezvous for secondary vCPUs;
- does not bind the checkpoint to immutable disk, firmware-vars, and device
  topology identities;
- has no application-level quiesce or Windows power-state handshake;
- has no end-to-end crash/reboot/upgrade compatibility evidence.

The experimental environment variables remain developer-only. Product code
must not advertise a suspended state or consume a checkpoint until all five
conditions above are implemented and covered by destructive restore testing.
