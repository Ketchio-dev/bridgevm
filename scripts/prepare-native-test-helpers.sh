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
if [[ -z "${BRIDGEVM_TEST_NATIVE_CLI:-}" || ! -f "$BRIDGEVM_TEST_NATIVE_CLI" || ! -x "$BRIDGEVM_TEST_NATIVE_CLI" ]]; then
    _prepare_swift_build_args() {
        swift_build_args=()
        while [[ $# -gt 0 ]]; do
            case "$1" in
                -c|--configuration|--scratch-path|-Xswiftc|--sanitize)
                    if [[ $# -ge 2 ]]; then
                        swift_build_args+=("$1" "$2")
                        shift 2
                    else
                        shift
                    fi
                    ;;
                --configuration=*|--scratch-path=*|-Xswiftc=*|--sanitize=*)
                    swift_build_args+=("$1")
                    shift
                    ;;
                --filter|--skip)
                    if [[ $# -ge 2 ]]; then
                        shift 2
                    else
                        shift
                    fi
                    ;;
                --)
                    break
                    ;;
                *)
                    shift
                    ;;
            esac
        done
    }
    _prepare_swift_build_args "$@"
    unset -f _prepare_swift_build_args
    swift build --package-path "$ROOT/apps/macos" ${swift_build_args[@]+"${swift_build_args[@]}"} --product BridgeVMControl >&2
    BRIDGEVM_TEST_NATIVE_CLI="$(swift build --package-path "$ROOT/apps/macos" ${swift_build_args[@]+"${swift_build_args[@]}"} --show-bin-path)/BridgeVMControl"
    unset swift_build_args
fi
export BRIDGEVM_TEST_SNAPSHOT_HELPER BRIDGEVM_TEST_OWNED_RUNNER BRIDGEVM_TEST_NATIVE_CLI BRIDGEVM_TEST_RUST_CLI
