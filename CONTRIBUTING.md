# Contributing to BridgeVM

Thanks for helping make native virtualization on Apple silicon easier to use
and easier to verify. Bug reports, documentation, tests, focused fixes, and
carefully scoped features are all useful.

## Find a place to start

- Browse [open issues](https://github.com/Ketchio-dev/bridgevm/issues) or [find the code and tests for an area](#choose-the-right-area).
- Fix an unclear instruction or broken diagnostic before taking on a device
  model.
- Add a deterministic regression test for a bug you can reproduce.
- Improve an error message without widening the accepted security state.
- Read the [current status](STATUS.md) before proposing a capability claim.

Use the [issue forms](https://github.com/Ketchio-dev/bridgevm/issues/new/choose) for bugs and feature proposals. Report security
vulnerabilities privately as described in [SECURITY.md](SECURITY.md).

## Set up a development checkout

BridgeVM development targets an Apple-silicon Mac with macOS 15 or newer (the
engine needs the macOS 15 Hypervisor.framework GIC API). The
workspace requires Xcode/Swift and Rust; the minimum Rust version is 1.85, while
the deterministic project gate currently defaults to the pinned 1.97 toolchain.

The [macOS app-build CI job](.github/workflows/ci.yml) uses runner-provided
Swift on `macos-15` and `macos-26`, without pinning a Swift compiler version.
Current app source uses `nonisolated(unsafe)`, introduced in Swift 5.10;
Swift 5.9 predates that syntax. The oldest toolchain that builds the complete
app has not been validated. The package still declares `swift-tools-version: 5.9`;
that declaration has not been validated against all current app sources.

```sh
git clone https://github.com/Ketchio-dev/bridgevm.git
cd bridgevm
cargo +1.97.0 build --workspace --locked
swift build --package-path apps/macos
scripts/check-project.sh --repo
```

Windows HVF import does not need QEMU: it converts QCOW2 and VHDX disks to RAW
with BridgeVM's own converter. When `qemu-img` is installed, the converter tests
also compare against it. Native Venus, packaging, and live Windows work have
additional dependencies documented beside their scripts; do not install them
for an unrelated documentation or Rust-only change.

## Choose the right area

| Area | Main paths | Useful first check |
| --- | --- | --- |
| Rust CLI | `crates/bridgevm-cli/` | `cargo test -p bridgevm-cli --locked` |
| Windows HVF VMM | `crates/bridgevm-hvf/` | `cargo test -p bridgevm-hvf --locked` |
| Runtime lifecycle | `crates/bridgevm-hvf-runtime/`, `runners/hvf-runner/` | focused crate tests |
| Media leases | `crates/bridgevm-media/` | `cargo test -p bridgevm-media --locked` |
| macOS UI and runtime | [Swift targets and session map](apps/macos/Sources/README.md) | a focused `scripts/run-app-tests.sh --filter …` |
| Packaging | `apps/macos/scripts/package-hvf-control-app.sh`, release scripts | relevant integration smoke plus full check |
| Documentation | `README.md`, `STATUS.md`, `docs/` | `bash scripts/check-documentation-system.sh` |
| Live evidence | `scripts/live-gates/` | policy smoke first; real runs use the physical-Mac live queue |

The shipped VM process is a Cargo **example**, not the runner or the device
library. In [the probe](crates/bridgevm-hvf/examples/hvf_gic_boot_probe/),
start at `probe_runtime.rs` for VM ownership, reboot decisions and final
persistence. In its `probe_runtime/` directory, `generation_start.rs` prepares
one boot, `cpu0.rs` runs the primary vCPU and dispatches exits, and
`cpu0_mmio.rs` handles data aborts and device work. Exercise that target with
`cargo test -p bridgevm-hvf --example hvf_gic_boot_probe --locked`.

The [documentation index](docs/README.md) separates current product guides,
plans, decisions, and historical evidence.

## Make a change

1. Create a focused branch from current `main`.
2. Reproduce the problem or state the expected behavior before editing.
3. Read [AGENTS.md](AGENTS.md). It is the repository's binding evidence and
   safety policy.
4. Make a concise plan when a change crosses subsystems or affects a release,
   security, or guest-contract boundary. File count alone does not require
   approval. `PLAN.md`, `GOAL.md`, and `HANDOFF.md` are operator-owned and must
   not be staged.
5. Add or update a test at the lowest layer that can catch the regression.
6. Run focused tests before pushing. For build or CI changes, also run
   `scripts/check-project.sh --repo`.
7. Open a pull request that says what is now known, not only what was edited.

Keep each pull request reviewable. A refactor, behavior change, and capability
promotion usually deserve separate conclusions.

## Evidence levels

BridgeVM does not equate a green unit test with a working Windows guest:

1. live gate receipt at the stated sample count on real hardware;
2. live single run;
3. deterministic automated test;
4. static reasoning.

Use the strongest evidence you actually have and no stronger wording. Never
lower a threshold, rewrite a failed experiment into a pass, or use one live run
to close a multi-run gate. Capability wording comes from
[`capabilities/windows-hvf.json`](capabilities/windows-hvf.json).

Most contributions need only deterministic tests. Real Windows media, a GPU,
WindowServer, or bare-metal Hypervisor.framework work belongs in the
physical-Mac live queue; it never runs on a public pull-request runner. See the
[development system](docs/development-system.md) for the full workflow.

## Checks

Fast deterministic feedback:

```sh
scripts/check-project.sh --repo
```

Focused Rust checks:

```sh
cargo +1.97.0 fmt --all --check
cargo +1.97.0 clippy --workspace --all-targets --locked -- -D warnings
cargo +1.97.0 test --workspace --locked
```

Focused integration contracts (the argument is a name pattern):

```sh
scripts/run-contracts.sh snapshot
```

Focused Swift checks:

```sh
swift build --package-path apps/macos
scripts/run-swift-tests.sh
scripts/run-app-tests.sh
```

Full check for release candidates (opens apps and attaches disk images):

```sh
scripts/check-project.sh
```

Do not move an ordinary deterministic check to a private machine to hide a CI
failure. Hosted CI and Security and quality must pass for the exact pushed SHA.

## Safety rules that commonly surprise contributors

- Never commit Windows media, VM disks, UEFI vars, vTPM state, recovery keys,
  proprietary title content, or unredacted live receipts.
- Canonical VM images are immutable. Live work uses `cp -c` clones, with a
  separate writable disk and vars file for every parallel lane.
- Files under `scripts/win-assets/**` keep CRLF line endings.
- Security paths fail closed. A missing signer, helper, hash, or provenance
  record is an error, not permission to continue.
- Test-signed Windows graphics packages belong only to Graphics Lab. They are
  never production signing evidence and never enter the General Preview.

## Pull request checklist

Use the [pull request template](.github/PULL_REQUEST_TEMPLATE.md) to explain
what changed and why, how you tested it, and any risk to user data, security
or existing VMs. Update the docs if behavior changes. Check your diff for
private artifacts and local planning files before you push.

Maintainers may ask for a smaller change, a failing test, or a real-hardware
receipt when the claim requires it. That is evidence calibration, not a request
to make the threshold easier.

By contributing, you agree to follow the [Code of Conduct](CODE_OF_CONDUCT.md).
Contributions are accepted under the repository's [Apache-2.0 license](LICENSE).
