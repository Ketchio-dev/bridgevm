# BridgeVM distribution channels

Document status: **Current**

Last reviewed: 2027-01-02

BridgeVM separates the app that ordinary technical users can try from the
Windows driver work that still requires a development security posture. The two
channels do not share an artifact or an implied support promise.

## General Preview

The General Preview is the only user-facing distribution channel.

Its contract is:

- product state is **Engineering Preview**;
- the app contains no Windows driver package (`.sys`, `.cat`, `.inf`, or
  certificate/private-key payload);
- Windows-HVF ISO install and installed-disk import are 3D-off;
- the app does not enable Windows TESTSIGNING or weaken Secure Boot policy;
- users bring their own licensed Windows 11 Arm ISO;
- ISO installation also needs signed ARM64 storage, serial and network
  drivers: the app fetches the pinned, Microsoft-signed Red Hat virtio-win
  archive and refuses it unless its length and SHA-256 match, or the user
  chooses a payload folder with an external SHA-256 manifest; the drivers are
  not redistributed in the app;
- after setup, the app installs the Microsoft-signed virtio-win display
  driver, which Windows downloads itself;
- the Mac app is ad-hoc signed, not Developer ID signed or notarized;
- the release carries `BridgeVM-release.json` and `SHA256SUMS` beside the app
  archives.

The terminal installer accepts only a non-prerelease carrying a valid
`general-preview` contract. The manifest must state that no Windows kernel
driver is included, test signing is not required, product injection is
unavailable, and install mode is `3d-off`. A checksum-valid archive with the
wrong channel is still refused.

Version numbers restarted at `v0.1.0` on 2026-11-23: `v0.1.0` is built from the
source of the withdrawn `v1.1.1` tag, and the earlier preview tags `v1.0.0`,
`v1.1.0` and `v1.1.1` were withdrawn.

## Graphics Lab

Graphics Lab is for contributors investigating the experimental virtio-gpu 3D
path on isolated test VMs. It is not a second consumer edition of the app.

Its contract is:

- test-signed packages are experiment inputs, never production-signing
  evidence;
- every package is identified by an immutable source revision and file/tree
  hashes;
- TESTSIGNING and any different Secure Boot posture are explicit operator
  choices, never automatic fallback behavior;
- canonical Windows images remain immutable, and each lane uses its own cloned
  disk and UEFI vars;
- test guests should contain no personal credentials or irreplaceable data;
- results apply only to the exact sealed package, image, vars, manifest, and
  BridgeVM commit that the receipt names.

The retained B4 campaign passed its fixed 20-lane pointer gate at 20/20 with
p95 243 ms and no rendering/package regression lanes. That supports the exact
experimental package tested in the receipt. It does not establish Microsoft
kernel-policy signing provenance or change the General Preview scope. See the
[B4 receipt](windows-arm/evidence/b4-pointer-reliability-proven-20260830.md) and
[capability matrix](windows-arm/capability-matrix.md).

Microsoft documents test-signing as a development/test mode and requires
Hardware Dev Center signing for public-release kernel drivers on current
Windows. See Microsoft's
[kernel-mode signing requirements](https://learn.microsoft.com/en-us/windows-hardware/drivers/install/kernel-mode-code-signing-requirements--windows-vista-and-later-)
and [test-signing documentation](https://learn.microsoft.com/en-us/windows-hardware/drivers/install/the-testsigning-boot-configuration-option).

## Future-path promotion rule

On 2026-09-16 the product owner removed 3D acceleration from the General
Preview and v1 launch scope. A2 and A3 remain proven historical research but
are non-blocking. Both ISO installation and installed-disk import remain 3D-off.

Graphics Lab does not become a product feature merely because a workload
passes. Any future scope change requires all of the following:

1. a Microsoft kernel-policy-signed ARM64 package with retained provenance;
2. the same verified package identity consumed by both ISO install and disk
   import before either VM is mutated;
3. a retained clean-machine product-flow receipt;
4. a new product criterion and explicit capability-registry scope change;
5. exact-head hosted CI, Security and quality, packaging, attribution, and final
   project checks.

Until then, the general artifact stays 3D-off and graphics evidence remains a
future-path record rather than release evidence.

## Preparing a Developer ID build

The current GitHub release job builds an ad-hoc preview. Enrolling in the
Apple Developer Program does not change that job. For an operator-signed
build, use a **Developer ID Application** identity, not Apple Development.
Keep the certificate, private key and notary credentials outside the repo.

1. Follow the [source build instructions](install.md#build-the-current-source),
   including `scripts/prepare-preview-runtime.sh`. Keep `BRIDGEVM_PREVIEW_DEPS`
   set for both the renderer and the app build. Set `BRIDGEVM_BUNDLE_SHORT_VERSION`
   and `BRIDGEVM_CODESIGN_IDENTITY` for `apps/macos/scripts/package-hvf-control-app.sh`.
   Confirm the actual binaries run on macOS 15, not just the deployment target.
2. With a configured Keychain profile, submit a ZIP made with
   `ditto -c -k --keepParent BridgeVM.app BridgeVM.zip` using
   `xcrun notarytool submit BridgeVM.zip --keychain-profile PROFILE --wait`.
   After **Accepted**, run `xcrun stapler staple BridgeVM.app` and
   `xcrun stapler validate BridgeVM.app`. Check Gatekeeper with
   `spctl --assess --type execute --verbose=4 BridgeVM.app`.
3. Build both archives from that stapled app. Sign the DMG with the same
   identity and a secure timestamp, submit the DMG, then staple and validate
   it too. Compute checksums **after** stapling. Generate the manifest with
   `scripts/generate-general-preview-manifest.py --app BridgeVM.app` alongside
   the version, commit and output arguments. Do not reuse the ad-hoc job's
   archives, checksums or release notes for a signed release.

## Release operator checklist

Before publishing a General Preview draft:

1. confirm the release commit is the intended clean tree;
2. run `scripts/check-project.sh`;
3. require exact-head hosted CI and Security and quality to pass;
4. run the release workflow in dry-run mode and inspect
   `BridgeVM-release.json`, `SHA256SUMS`, the DMG, and the tarball;
5. confirm the app bundle contains no `.sys`, `.cat`, `.inf`, `.cer`, `.pfx`,
   or `.p12` files;
6. [test the installer against the dry-run artifacts](#test-a-dry-run-download);
   the installer skips draft releases, so run the real `install.sh` right after
   publishing and return the release to draft if it fails;
7. exercise Windows install from a user-supplied ISO and sealed signed ARM64
   storage/serial/network payload with 3D injection absent;
8. review release notes against `capabilities/windows-hvf.json` and publish only
   the generated capability wording;
9. preserve the artifact hashes and workflow run URL with the release record.

Building a draft is not permission to publish it. Any failed step leaves the
draft unpublished.

### Test a dry-run download

A manual Release run builds artifacts without creating a tag or publishing a
release. Download its **BridgeVM-release-dry-run** artifact, extract it to a
new directory, and compare its SHA-256 values with the run log. The installer
also expects GitHub release and commit metadata, which don’t exist for a dry
run. Generate those two fixture files only in the local test directory.
From the repository root, set `assets` to that directory, `tag` to the version
including the leading `v` and `commit` to the run’s full source SHA:

```sh
(cd "$assets" && shasum -a 256 -c SHA256SUMS) &&
python3 tests/integration/make-install-release-metadata.py "$assets" "$tag" \
  "BridgeVM-$tag.tar.gz" BridgeVM-release.json "$commit" &&
BRIDGEVM_INSTALL_ASSET_DIR="$assets" bash scripts/install-bridgevm.sh \
  --version "$tag" --dry-run
```

This checks the downloaded app against the specified commit. It does not
verify a real tag, install the app, or prove that Gatekeeper accepts it.
Never include the generated `github-*.json` files in release assets.
