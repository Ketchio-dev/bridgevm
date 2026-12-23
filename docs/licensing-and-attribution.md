# Licensing and attribution

This is the reference for what BridgeVM owns, what it uses, and what it ships.
[`THIRD-PARTY-NOTICES.md`](../THIRD-PARTY-NOTICES.md) is the distributed
document that carries the actual obligations; this page explains the position
behind it and the checks that keep it true.

## What BridgeVM's own code is

The virtual machine monitor is maintained as BridgeVM-owned Rust code against
Apple's Hypervisor.framework and published guest-interface specifications. That
scope includes the vCPU execution loop, guest memory map, firmware and device
tables, and the virtio, NVMe, xHCI, GPU, TPM and network device models.

This repository audit can establish what is present in the current tree and
what the build ships. It cannot provide a legal guarantee about every past
development session. Current BridgeVM work therefore treats other VMM source
as out of scope and derives owned behavior from public specifications,
BridgeVM's declared contracts, tests and live receipts.

Implementing a published interface is not derivation from a particular
implementation of it. BridgeVM implements the virtio specification, the NVMe and
xHCI register interfaces, the QEMU `virt` guest platform contract that Windows
on Arm firmware expects, and Apple's framework APIs. Documents should name the
interface being implemented rather than crediting an unrelated product for it.

The practical consequence for writing: describing behaviour as "the same
mechanism product X uses" reads as an admission of copying even when the code is
original. Name the API or specification instead.

## Provenance map

| Boundary | Examples | Repository treatment |
| --- | --- | --- |
| BridgeVM-owned implementation | HVF lifecycle, memory map, PCIe/MMIO dispatch, GIC, NVMe, xHCI, virtio transports, ACPI/SMBIOS generators | Apache-2.0 source in this repository; behavior is justified by public specifications, declared contracts and BridgeVM evidence |
| Required compatibility ABI | QEMU `virt` machine contract, `qemu,fw-cfg-mmio`, `QEMU`/`QEMU CFG` protocol literals | Names and byte values remain where bundled firmware requires interoperability; isolated in the machine contract and `fwcfg.rs`, not treated as source provenance |
| Product-bundled modified third-party component | TianoCore EDK2 secure firmware | Upstream licences and copyright retained; exact local patches, pinned revisions and patch digests remain visible |
| Unmodified pinned host 3D stack | virglrenderer (all builds); DXMT, LLVM inside DXMT, MoltenVK (development builds with `BRIDGEVM_BUNDLE_3D_STACK=1` only) | Built from exact upstream commits by `scripts/build-3d-host-stack.sh`; licence texts under `docs/licenses/` |
| Graphics Lab modified component | Mesa Windows UMD | Absent from the General Preview; CI artifacts carry the upstream licence overview, complete licence archive, patch files and modification record |
| Internal-only modified component | DXVK relaxation; separate MoltenVK and SPIRV-Cross Linux graphics checks | Used only for private live validation or diagnostics; no patched binary is shipped or uploaded as a public CI artifact |
| Other unmodified third-party component | swtpm/libtpms, dynamically linked support libraries and unmodified guest payloads | Kept outside BridgeVM-owned code and distributed only with the licences and notices recorded in `THIRD-PARTY-NOTICES.md` |
| External compatibility executable | user-installed `qemu-system-*` | Launched only by the Compatibility Engine; not linked, embedded or redistributed by BridgeVM |

Changing prose does not establish code provenance. The enforceable boundary is
the tracked source, dependency graph, shipped artifact inventory, visible patch
set and repeatable licence checks.

## What is used but not written here

Third-party components are used as published binaries or libraries under their
own licences, and every one with an obligation is listed in the notices file
with its licence, linkage form and what that obligation is.

Every tracked third-party patch is registered in
[`THIRD-PARTY-PATCHES.tsv`](../THIRD-PARTY-PATCHES.tsv). The registry binds the
patch to an exact upstream revision, licence, distribution scope, licence text,
licence SHA-256 and patch SHA-256. The deterministic registry check fails on
an unregistered patch, a missing patch, an unrecognised scope, a stale digest
or a missing licence text.

One patched result is product-bundled: the secure TianoCore EDK2 firmware. The
host renderer is built unpatched from a pinned commit. Two Mesa patches feed only the Windows UMD CI/Graphics Lab
artifact. One shared packager keeps its per-file licence archive, the unmodified
virtio-win KMD licence, both patches and a digest-bound modification record in
the CI, staged and finalized package. The DXVK relaxation and the separate
Linux graphics patches remain internal-validation-only. Keeping these
categories separate prevents an internal experiment from silently becoming a
product dependency.

The older `edk2-aarch64-code.fd` blob is a development-only compatibility and
regression fixture. Its original build revision was not recorded, so current
product packaging excludes it and uses only the reproducible secure firmware
with the adjacent build receipt.

## What is deliberately not shipped

- **Guest operating systems.** Windows media is the user's own, used under their
  Microsoft licence. No OS image is tracked in the repository; the `ISO/` path is
  a developer convenience excluded by `.gitignore`.
- **QEMU.** The Compatibility Engine is a real product lane, but it plans and
  launches a `qemu-system` binary the user installs. No QEMU code is linked,
  embedded or shipped, so no QEMU obligation attaches to the distribution.
- **Apple D3DMetal / Game Porting Toolkit.** Its licence prohibits
  redistribution and non-evaluation use.
- **DXMT in release builds.** Development builds carry DXMT, the render server
  and MoltenVK only when packaged with `BRIDGEVM_BUNDLE_3D_STACK=1`; release
  packaging never sets it. Shipping DXMT publicly is an operator licensing
  decision. If made, LGPL requires it to remain a separate dynamic library with
  its source offered.

## Copyleft and linkage

Rust dependencies are statically linked, so the `deny.toml` allowlist is
permissive-only. Admitting a copyleft licence there would create a
source-distribution obligation the distribution does not otherwise carry.
Nothing in the current closure is copyleft.

The LGPL components that do ship are the swtpm dependency closure. Each is a
separate `.dylib` under `Contents/Frameworks/`, linked dynamically so a user can
replace it, which is what LGPL requires. A development build with the 3D stack
adds DXMT the same way: a separate `libdxmt-native.dylib` that the render server
loads by name. LLVM is statically linked inside DXMT under its permissive
Apache-2.0 WITH LLVM-exception licence.

## How this is enforced

| Check | What it proves | Needs |
| --- | --- | --- |
| `scripts/check-attribution-honesty.sh` | The notices file still answers the provenance and guest-OS questions; no tracked OS image; no source or document claims derivation from another VMM; promised licence texts exist; `deny.toml` admits no copyleft licence | the tree |
| `scripts/check-third-party-patch-registry.sh` | Every tracked patch has exactly one scope, exact upstream revision, licence text, licence digest and patch digest; notices and licensing guidance link the registry; the notices name every commit the 3D stack build pins | the tree |
| `scripts/verify-app-third-party-notices.sh` | The bundled licence and notices match the repository byte for byte; every LGPL dylib is a separate Mach-O with a proven dynamic consumer; a bundled 3D stack carries its licence texts and keeps DXMT a separate runtime-loaded dylib; no static archives; the Rust inventory and licence-text bundle agree | a built `.app` |
| `cargo deny check` | Every dependency licence is on the permissive allowlist | the lockfile |
| `scripts/verify-rust-dependency-inventory.sh` and `scripts/verify-rust-license-bundle.sh` | The shipped inventory and licence texts cover the same package set | a generated inventory |

The tree-level attribution, patch-registry and dependency checks run in
`scripts/check-project.sh` or hosted CI. Bundle-level checks run during release
packaging, because they need an actual app.

The attribution and patch-registry rules are mutation-verified: removing a
required notices section, deleting a patch-registry row, changing a patch
digest, re-adding a copyleft licence to `deny.toml`, or adding a derivation
claim to a source file each make the relevant check fail.
