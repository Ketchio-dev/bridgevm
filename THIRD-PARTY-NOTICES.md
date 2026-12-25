# Third-Party Notices

BridgeVM's own source code is licensed under the Apache License, Version 2.0;
see [`LICENSE`](LICENSE). The components below retain their respective
third-party licenses and notices. Copyleft components are distributed only in
the separately replaceable or standalone forms described below.

## Provenance of BridgeVM's own code

BridgeVM's virtual machine monitor is maintained as BridgeVM-owned Rust code
against Apple's Hypervisor.framework and published guest-interface
specifications. That includes the vCPU execution loop, guest memory map,
firmware and device tables, and the virtio, NVMe, xHCI, GPU, TPM and network
device models.

Where BridgeVM implements a published interface — the virtio specification, the
NVMe and xHCI register interfaces, the QEMU `virt` guest platform contract that
the current firmware expects, or Apple's framework APIs — protocol names and
required byte values are kept for interoperability. BridgeVM-owned behavior is
maintained from public specifications, declared contracts, tests and live
receipts. Those who write BridgeVM code do not read the source of QEMU or other
GPL-licensed VMMs; a separate reader may describe its behaviour to them in plain
words, without code. Permissively licensed projects
may be read to understand a design, and any code taken from one is listed below.

This notice describes the current source and distribution boundary. It does not
claim that wording alone proves historical code provenance. The repository's
tracked source, dependency graph, visible patch set and packaged licence
inventory are the auditable record.

The third-party components listed below are the parts BridgeVM genuinely does
not write. Some are used unmodified and some carry clearly identified BridgeVM
patches; none is relabelled as BridgeVM-owned code.

[`THIRD-PARTY-PATCHES.tsv`](THIRD-PARTY-PATCHES.tsv) is the machine-readable
patch inventory. It records every tracked patch, exact upstream revision,
licence, licence-text and patch digests, and one of three distribution scopes:

- `product-bundled`: the patched result is present in a shipped app or firmware
  image. This applies to the TianoCore EDK2 firmware patches.
- `graphics-lab-artifact`: the patched result may appear in the Windows UMD CI
  artifact or Graphics Lab package, but is absent from the General Preview.
  This applies to the two Mesa patches.
- `internal-validation-only`: the patch is retained for diagnostics or live
  validation and is not applied to a product or public CI binary. This applies
  to the DXVK relaxation and the separate Linux graphics validation patches
  for MoltenVK and its SPIRV-Cross dependency. Those two patches use the
  [pinned components’ Apache-2.0 licence](docs/licenses/MoltenVK-Apache-2.0.txt).

The product firmware build receipt contains the exact EDK2 patch digest. The
packaged host 3D stack (virglrenderer, DXMT, LLVM, MoltenVK) carries no BridgeVM patch:
`scripts/build-3d-host-stack.sh` builds each component unmodified from the
pinned upstream commit listed below and refuses any other checkout.
The Windows UMD CI artifact and every staged/finalized Graphics Lab package
carry Mesa's upstream licence overview, a complete upstream `licenses/`
archive, the exact virtio-win driver licence, the two BridgeVM patches and a
digest-bound modification record beside the resulting binaries.

## Host-side (macOS app / VMM)

| Component | License | Linkage | Obligation |
|---|---|---|---|
| virglrenderer with Venus and Neptune (upstream `https://github.com/utmapp/virglrenderer` at `dd0652b13e589c4c124ea79123a3adcd85173f4f`, unmodified) | MIT | dynamic library (`libvirglrenderer.dylib`), loaded by the VMM process; its `virgl_render_server` helper is bundled only in development builds packaged with `BRIDGEVM_BUNDLE_3D_STACK=1` | ship license text, keep copyright notices |
| DXMT, Direct3D 11 on Metal (upstream `https://github.com/utmapp/dxmt` at `1fe2e752c98207518a99c9322482f63ebb9f0232` with its submodules, unmodified; Copyright Feifan He for CodeWeavers; includes Microsoft's DXBCParser, MIT, and directx-native, Apache-2.0) | LGPL-2.1-or-later | separate dynamic library (`libdxmt-native.dylib`) that the render server loads by name at runtime; bundled only in development builds packaged with `BRIDGEVM_BUNDLE_3D_STACK=1`, absent from release builds | ship the LGPL text and notices (`docs/licenses/DXMT-LGPL-2.1-or-later.txt`), keep it a separate replaceable dylib, offer the corresponding source (the pinned upstream revision) |
| LLVM 15.0.7 (upstream `llvmorg-15.0.7`, `8dfdcc7b7bf66834a761bd8de445840ef68e4d1a`) | Apache-2.0 WITH LLVM-exception | static libraries linked inside `libdxmt-native.dylib` (DXMT's shader converter); never shipped on their own | ship the licence text beside DXMT |
| MoltenVK (upstream `https://github.com/utmapp/MoltenVK` at `b5680e33d7dca891667adea0b4c35ffe905d1a66`, unmodified; includes SPIRV-Cross and SPIRV-Tools, Apache-2.0, and cereal, BSD-3-Clause) | Apache-2.0 | dynamic library loaded at runtime by the render server; bundled (`libMoltenVK.dylib` plus `Resources/vulkan/icd.d/MoltenVK_icd.json`) only in development builds packaged with `BRIDGEVM_BUNDLE_3D_STACK=1`; other builds use the host's own Vulkan driver | if bundled: ship the licence texts (`docs/licenses/MoltenVK-Apache-2.0.txt`) |
| Vulkan-Headers / venus protocol headers / directx-native headers | Apache-2.0 / MIT / Apache-2.0 | build-time headers | none beyond notice |
| Locked Rust crate dependencies | licenses recorded per package (permissive allowlist enforced by `deny.toml`) | statically linked into BridgeVM executables as permitted by each package license | ship the generated `rust-dependencies.tsv` inventory and applicable attribution |
| libtpms 0.10.2 (the TPM 2.0 itself; Copyright IBM Corporation, with TCG reference code) | BSD-3-Clause and the TCG licence | bundled dynamic library (`libtpms.0.dylib`), loaded by the VMM process | ship license text (`Resources/licenses/libtpms-LICENSE.txt`) |
| swtpm 0.10.1 (upstream `https://github.com/stefanberger/swtpm`, Copyright IBM Corporation) | BSD-3-Clause | not shipped. BridgeVM keeps TPM state in the file format swtpm defines, taken from its source; the implementation (`crates/bridgevm-hvf/src/tpm_state.rs`) is BridgeVM's | ship license text (`docs/licenses/swtpm-BSD-3-Clause.txt`) |
| wimlib-imagex 1.14.5 | GPL-3.0-or-later | separately executed bundled command-line helper; not linked into BridgeVM | ship the exact GPL text, complete corresponding source archive and build recipe beside the binary; preserve the user's right to replace and redistribute it |
| OpenSSL (libcrypto) | Apache-2.0 | bundled dynamic library | ship license + notice |
| libepoxy | MIT | bundled dynamic library | ship license text |
| TianoCore EDK2 secure firmware volume (with the registered TPM PPI patch) | BSD-2-Clause-Patent | bundled firmware image (`Resources/firmware`) | ship license text and exact build/patch receipt |

macOS system frameworks (Hypervisor, AppKit, Security, AudioToolbox, OpenGL,
libSystem, libiconv, libobjc) are Apple system libraries used under the macOS
SDK terms; they are not redistributed.

## Guest-side (Windows driver / tools payload)

| Component | License | Form | Obligation |
|---|---|---|---|
| viogpu3d KMD (arehnman/kvm-guest-drivers-windows `4c27e477e6560cea724d848b98149f03cb1f2083`) | BSD-3-Clause | signed `.sys` + INF in a Graphics Lab driver package; absent from General Preview | ship exact licence text, keep copyright notices and source revision |
| Mesa (Venus/Neptune/VirGL guest UMDs) | per-file; the BridgeVM-patched files are MIT | guest DLLs in Graphics Lab or internal validation; no driver payload in General Preview | ship the upstream licence overview and complete licence archive with any distributed binary, identify the exact patches |
| viostor, vioser and NetKVM drivers (the same virtio-win archive as viogpudo below) | BSD-3-Clause | not bundled: the app downloads the archive for a new Windows VM or Install Guest Tools, refuses other bytes, and puts the drivers on the setup disk or the BVTOOLS drive (`HvfWindowsDriverPayloadFetch.swift`) | licence text on the BVTOOLS drive (`drivers/LICENSE.txt`) and in `docs/licenses/virtio-win-BSD-3-Clause.txt` |
| viogpudo display driver (Red Hat virtio-win prewhql 0.1-299, Microsoft attestation-signed, `Win11/ARM64`) | BSD-3-Clause | not bundled: on the user's action the guest downloads `https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/upstream-virtio/attestation-virtio-win-prewhql-0.1-299.zip` (94,849,704 bytes, SHA-256 `ff393c5338c35d1606a0108d2d818a29be48de373be7aac95b632aa5a46aead0`), refuses other bytes and installs only `viogpudo.inf`/`.cat`/`.sys` with `pnputil` (`HvfDisplayDriverInstall.swift`) | none while BridgeVM does not redistribute it; licence text in `docs/licenses/virtio-win-BSD-3-Clause.txt` |
| viogpu3d 3D driver package (viogpu-wddm v0.6 release asset `viogpu3d-arm64x-signed.zip`, provider Turing Software, Microsoft attestation-signed, ARM64X: `viogpu3d.sys`, `vgpusrv.exe`, `viogpuap.exe` and the Neptune Direct3D and Venus Vulkan user-mode drivers) | BSD-2-Clause (kernel driver and tools); the user-mode drivers are built from Mesa (MIT) | not bundled: on the user's action (Install 3D Driver) the guest downloads `https://github.com/utmapp/viogpu-wddm/releases/download/v0.6/viogpu3d-arm64x-signed.zip` from the project's GitHub release (2,784,710 bytes, SHA-256 `723131a1d0a8b7f01037b7efe3b6ac7b90f034734460885fba0edd7d8c75425f`), refuses other bytes and installs only the 13 files of `drivers/viogpu3d/` with `pnputil` (`HvfDisplayDriverInstall.swift`) | none while BridgeVM does not redistribute it |
| DXVK (BridgeVM relaxation patch) | zlib/libpng | title-local D3D11 validation DLLs only; not shipped in the product or public CI artifacts | retain the zlib notice and plainly mark the altered source; if distributed later, bundle the notice |
| Legacy TianoCore EDK2 `edk2-aarch64-code.fd` | BSD-2-Clause-Patent | development-only compatibility/regression artifact in the source tree; not installed by the macOS product packagers | exact original build revision was not recorded; retain the EDK2 licence and never promote it as a product artifact |
| PPSSPP (validation payload only) | GPL-2.0-or-later | standalone guest **application**, not linked with BridgeVM; used only in internal validation gates, **not shipped** in the product image | none if not distributed; if ever distributed, ship complete corresponding source |

## Guest operating systems

BridgeVM does not redistribute any guest operating system. Windows media is
supplied by the user and runs under the user's own Microsoft licence; BridgeVM
ships no Windows installation media, no Windows components, and no Microsoft
product keys. The repository contains no operating-system image: the `ISO/`
path is a developer convenience that is excluded by `.gitignore`.

## Explicitly excluded

- **Apple D3DMetal / Game Porting Toolkit**: license prohibits redistribution
  and non-evaluation use — NOT used, NOT shipped.
- **QEMU**: not redistributed. BridgeVM's own Windows path uses its
  Hypervisor.framework VMM and does not involve QEMU. The Compatibility Engine
  does drive QEMU, but only by planning and launching a `qemu-system-*` binary
  the user installs themselves; no QEMU code is linked, embedded, or shipped in
  any BridgeVM artifact, so no QEMU licence obligation attaches to the
  distribution.
- **DXMT (LGPL-2.1+) in release builds**: release packaging leaves
  `BRIDGEVM_BUNDLE_3D_STACK` unset, so no public artifact carries DXMT, the
  render server or MoltenVK. Shipping DXMT in a public build, with its source
  offer, is an operator licensing decision that has not been made.

No release build contains an LGPL component. A development build that carries
DXMT has it as a separate `.dylib` under `Contents/Frameworks/`, loaded by name
at runtime, so the user can replace it as LGPL requires.

## Verification

The position behind this document, and the checks that keep it true, are
explained in [`docs/licensing-and-attribution.md`](docs/licensing-and-attribution.md).

- Host linkage is audited with `scripts/verify-app-third-party-notices.sh`:
  the app may carry only the libraries listed above (a bundled DXMT must be
  named by the render server that loads it); static archives are rejected.
- The standalone wimlib helper is audited with
  `scripts/verify-bundled-wimlib-runtime.sh`: its signed binary, version,
  system-only dynamic dependencies, GPL text, exact source archive and build
  receipts must agree.
- Locked Rust package names, versions, license expressions and registry sources
  are generated into `Contents/Resources/licenses/rust-dependencies.tsv`; their
  source license/notice files are bundled in `rust-license-texts.txt`.
- Guest payload contents are pinned by `scripts/win-assets/`.
