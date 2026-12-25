#!/usr/bin/env bash
# Sourced by both native test entry points; ROOT is the repository directory.
# Selecting the three targets together avoids rebuilding their shared HVF dependencies.
helper_dir="$(
    cd "$ROOT" || exit 1
    host=$(rustc ${BRIDGEVM_CHECK_TOOLCHAIN:+"$BRIDGEVM_CHECK_TOOLCHAIN"} -vV | sed -n 's/^host: //p')
    target_dir="${CARGO_TARGET_DIR:-$ROOT/target}"
    cargo ${BRIDGEVM_CHECK_TOOLCHAIN:+"$BRIDGEVM_CHECK_TOOLCHAIN"} build \
        -p bridgevm-hvf -p hvf-runner -p bridgevm-cli --example snapshot_pair_cli --bin hvf-runner --bin bridgevm \
        --locked --target "$host" --target-dir "$target_dir" >&2 || exit 1
    printf '%s\n' "$target_dir/$host/debug"
)"
BRIDGEVM_TEST_SNAPSHOT_HELPER="$helper_dir/examples/snapshot_pair_cli"
BRIDGEVM_TEST_OWNED_RUNNER="$helper_dir/hvf-runner"
BRIDGEVM_TEST_RUST_CLI="$helper_dir/bridgevm"
unset helper_dir
# `swift test` also builds the app, so a caller can name that copy instead of building another.
if [[ -z "${BRIDGEVM_TEST_NATIVE_CLI:-}" ]]; then
    swift build --package-path "$ROOT/apps/macos" --product BridgeVMControl >&2
    BRIDGEVM_TEST_NATIVE_CLI="$(swift build --package-path "$ROOT/apps/macos" --show-bin-path)/BridgeVMControl"
fi
export BRIDGEVM_TEST_SNAPSHOT_HELPER BRIDGEVM_TEST_OWNED_RUNNER BRIDGEVM_TEST_NATIVE_CLI BRIDGEVM_TEST_RUST_CLI
