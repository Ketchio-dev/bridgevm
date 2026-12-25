# Security Model

BridgeVM treats every guest as untrusted.

## What the environment may decide

A release build must run only what the signed bundle contains. One environment
override would otherwise let something outside it choose the repository the app
reads from, so it exists in debug builds only:

| Override | What it would let an outside party choose |
|---|---|
| `BRIDGEVM_REPO_ROOT` | Which checkout the app reads scripts and assets from. |

This is enforced by absence rather than by a runtime check: a string that is not
in the release object cannot be read by any code path there.
[`scripts/check-release-overrides.sh`](../../scripts/check-release-overrides.sh)
proves it, and refuses to pass when a name is missing from the debug build too,
since that would make the comparison vacuous. It runs in the `swift` CI job
against a real release build.

## The virtual TPM

The TPM is libtpms, running inside the VMM process. Until December 2026 it was a
separate swtpm process of the same user. The change removes a program, two
sockets and its libraries, and it has a cost: the TPM's secrets and the key of
its state now share a process with the device models that handle guest input. A
guest that took over the VMM could read them. With swtpm it could already send
the TPM any command, but not read its memory.

- **State.** `metadata/vtpm` holds the TPM encrypted with AES-256-CBC and
  authenticated with HMAC-SHA256, in swtpm's file format. State that does not
  open (a wrong key, a damaged file, a failed read) stops the start and is left
  as it is. A new TPM is made only when there is no permanent state file.
  A power loss leaves the old or the whole new file; the last changes are flushed
  to the drive when the VM stops, restarts or is suspended.
- **Key.** One random key per VM, in the user's Keychain. The app hands it
  to `hvf-runner` over standard input. A release runner starts only the VMM inside
  its own app, after `codesign` has verified the whole bundle, and hands the key
  to each VMM process the same way. It never enters arguments, the
  environment or a file.
- **Library.** In the app the VMM loads only `Contents/Frameworks/libtpms.0.dylib`.

## Guest-facing firmware contracts

Two firmware-surface defects in the Windows HVF path were found by external
review of the probe's HVC dispatch. The full contracts are in
[the TRNG and PSCI contract page](../windows-arm/smccc-trng-psci-contract.md);
state is tracked in
[`capabilities/windows-hvf.json`](../../capabilities/windows-hvf.json).

- **A12 — SMCCC TRNG. Fixed.** `TRNG_RND32`/`TRNG_RND64` were served by a
  deterministic function of the vCPU exit counter while `TRNG_FEATURES`
  advertised the calls as supported, so a guest seeding a CSPRNG from this
  interface received predictable output. Entropy now comes only from
  `SecRandomCopyBytes`, with no fallback: provider failure returns `NO_ENTROPY`
  and a platform without a provider returns `NOT_SUPPORTED`. `TRNG_FEATURES`
  reports only implemented functions, and `PSCI_FEATURES` no longer answers for
  the TRNG namespace.
- **A13 — PSCI state reporting. Fixed.** `CPU_ON` reported `ALREADY_ON` for a
  CPU that was only `OnPending`, and `AFFINITY_INFO` ignored the requested
  affinity level while collapsing both `OnPending` and unknown targets into
  `OFF`, so a conforming guest could read incorrect CPU state. The state table,
  affinity levels and error codes now follow DEN 0022, and the state check and
  transition share one critical section.

**Key provenance rule.** Any Windows, vTPM or BitLocker image produced before
the TRNG fix is classified `pre-secure-trng-development-only`. Guest key
ancestry is not observable from the host, so an audit that only sees timestamps
cannot promote such an image. Development images are not deleted, but release
media and its protectors must be regenerated.

Default rules:

- Clipboard sync is allowed but should support direction controls and expiry.
- Shared folders require user-approved paths.
- Guest-to-host command execution is disabled.
- Host-to-guest command execution is disabled by default.
- Agent updates must be signed before they are accepted.
