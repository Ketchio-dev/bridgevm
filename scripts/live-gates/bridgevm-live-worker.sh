#!/usr/bin/env bash
# Run queued live jobs one at a time, each from a worktree at its exact commit.
# Started every minute by the com.ketchio.bridgevm-live user LaunchAgent.
set -euo pipefail
# Put each tier in its own process group so cancellation stops its whole tree.
set -m
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Library/Developer/CommandLineTools}"
REPO="${BRIDGEVM_REPO:-$(cd "$(dirname "$0")/../.." && pwd)}"
QUEUE_ROOT="${BRIDGEVM_LIVE_ROOT:-$HOME/BridgeVM/live-queue}"
WORK_ROOT="${BRIDGEVM_LIVE_WORK:-$HOME/BridgeVM/live-work}"
MIN_FREE_GIB="${BRIDGEVM_LIVE_MIN_FREE_GIB:-100}"
CLI="$REPO/scripts/live-gates/bridgevm-live"
FENCE="$QUEUE_ROOT/worker-cleanup-required"
source "$REPO/scripts/live-gates/live-process-cleanup.sh"

log() { printf '%s %s\n' "$(date -u +%H:%M:%SZ)" "$*"; }
field() { awk -F= -v key="$2" '$1==key{print $2}' "$1/job.env"; }

acquire_lock() {
    local lock="$QUEUE_ROOT/worker.lock"
    if ! mkdir "$lock" 2>/dev/null; then
        local owner; owner="$(cat "$lock/pid" 2>/dev/null || true)"
        [[ -n "$owner" ]] && ! kill -0 "$owner" 2>/dev/null || return 1
        log "removing lock from dead worker $owner"
        rm -rf "$lock"
        mkdir "$lock" 2>/dev/null || return 1
    fi
    printf '%s\n' "$$" > "$lock/pid"
    trap 'rm -rf -- "$QUEUE_ROOT/worker.lock"' EXIT
}

# T17/T19 delete their work tree only after forgetting its vTPM keys. A tree that is
# still there may have a key, a VM or a mount behind it, so an operator looks first.
fence() {
    log "$1; the queue stops until $FENCE is removed"
    printf '%s\n' "$1" > "$FENCE"
    exit 126
}
fence_if_tree_left() {
    if compgen -G "$1/private/bridgevm-*e2e-*" >/dev/null; then fence "job $(basename "$1") left its private work tree"; fi
}

finish() { # job dir, result lines
    printf '%s\n' "${@:2}" > "$1/result.env"
    printf 'finished_at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "$1/job.env"
    git -C "$REPO" worktree remove --force "$WORK_ROOT/$(basename "$1")" 2>/dev/null || true
    rm -rf "${WORK_ROOT:?}/$(basename "$1")"
    mv "$1" "$QUEUE_ROOT/done/"
    log "job $(basename "$1"): $2"
}

run_job() {
    local dir="$1" job_id tier commit worktree free grace=50
    job_id="$(basename "$dir")"; tier="$(field "$dir" tier)"; commit="$(field "$dir" commit)"
    worktree="$WORK_ROOT/$job_id"
    log "job $job_id tier=$tier commit=$commit"
    printf 'started_at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "$dir/job.env"

    # Refuse low space rather than delete Windows media.
    free="$(df -g "$QUEUE_ROOT" "$WORK_ROOT" | awk 'NR>1 && (min=="" || $4<min){min=$4} END{print min}')"
    if (( free < MIN_FREE_GIB )); then
        finish "$dir" result=refused-free-space "available_gib=$free"; return
    fi
    git -C "$REPO" cat-file -e "$commit^{commit}" 2>/dev/null \
        || git -C "$REPO" fetch --no-tags origin "$commit" >>"$dir/run.log" 2>&1 || true
    if ! git -C "$REPO" worktree add --detach "$worktree" "$commit" >>"$dir/run.log" 2>&1; then
        finish "$dir" result=refused-worktree; return
    fi
    local args=("$tier" --out "$dir" --job-id "$job_id")
    [[ ! -f "$dir/input-manifest.tsv" ]] || args+=(--input-manifest "$dir/input-manifest.tsv")
    (
        cd "$worktree"
        # A clean environment: no inherited credential reaches a tier.
        exec /usr/bin/env -i HOME="$HOME" USER="$(id -un)" LOGNAME="$(id -un)" SHELL=/bin/bash \
            PATH="$HOME/.cargo/bin:/opt/homebrew/opt/rustup/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
            DEVELOPER_DIR="$DEVELOPER_DIR" CARGO_TARGET_DIR="$worktree/target" \
            /usr/sbin/taskpolicy -a /usr/bin/caffeinate -dimsu scripts/live-gates/run-tier.sh "${args[@]}"
    ) >>"$dir/run.log" 2>&1 &
    # A canceled T17/T19 tier needs up to two minutes to end the app, forget keys and delete its tree.
    [[ "$tier" != t17-* && "$tier" != t19-* ]] || grace=1200
    bridgevm_wait_for_tier_group "$!" "$dir/cancel.requested" "$job_id" "$grace" \
        || fence "job $job_id still has running processes"
    fence_if_tree_left "$dir"
    if [[ -f "$dir/cancel.requested" ]]; then
        finish "$dir" result=canceled
    elif (( BRIDGEVM_TIER_STATUS == 0 )); then
        finish "$dir" result=pass exit_code=0
    else
        finish "$dir" result=fail "exit_code=$BRIDGEVM_TIER_STATUS"
    fi
}

(umask 077; mkdir -p "$QUEUE_ROOT"/{queued,running,done} "$WORK_ROOT")
acquire_lock || { log "another worker holds the lock; exiting"; exit 0; }
[[ ! -f "$FENCE" ]] || { log "worker is fenced: $(cat "$FENCE")"; exit 126; }

# This worker holds the only lock, so a job still in running/ lost its worker.
for dir in "$QUEUE_ROOT"/running/*/; do
    [[ -d "$dir" ]] || continue
    fence_if_tree_left "${dir%/}"
    finish "${dir%/}" result=interrupted-worker-exit
done
while claimed="$("$CLI" next)"; do
    run_job "$claimed"
done
log "queue drained"
