#!/usr/bin/env bash
# Run one live tier and leave its receipt.json in --out.
#   run-tier.sh TIER --out DIR --job-id ID [--input-manifest TSV]
set -euo pipefail
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
TIER="${1:?run-tier.sh needs a tier}"; shift
OUT=""; JOB_ID=""; MANIFEST=""
while [[ $# -ge 2 ]]; do
    case "$1" in
        --out) OUT="$2" ;;
        --job-id) JOB_ID="$2" ;;
        --input-manifest) MANIFEST="$2" ;;
        *) echo "unknown run-tier option $1" >&2; exit 2 ;;
    esac
    shift 2
done
[[ -n "$OUT" && -n "$JOB_ID" ]] || { echo "run-tier.sh needs --out and --job-id" >&2; exit 2; }
mkdir -p "$OUT"

receipt() { # pass, extra fields
    cat > "$OUT/receipt.json" <<EOF
{
  "tier": "$TIER",
  "job_id": "$JOB_ID",
  "commit": "$(git -C "$REPO" rev-parse HEAD)",
  "host_model": "$(sysctl -n hw.model)",
  "macos_version": "$(sw_vers -productVersion)",
  "finished_at": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",$2
  "pass": $1
}
EOF
}
run_gate() { # extra receipt fields, command...
    local fields="$1"; shift
    if "$@"; then receipt true "$fields"; else receipt false "$fields"; return 1; fi
}

case "$TIER" in
    t1-snapshot)
        OUT="$OUT" run_gate "" "$REPO/scripts/verify-powered-off-snapshot.sh" ;;
    t1-restore-boot)
        # Rows are key, path, SHA-256; the script boots clones, never these files.
        fields="" image="" vars="" binary=""
        for key in image vars binary; do
            path="$(awk -F '\t' -v key="$key" '$1==key{print $2}' "$MANIFEST")"
            want="$(awk -F '\t' -v key="$key" '$1==key{print $3}' "$MANIFEST")"
            [[ -f "$path" && "$(openssl dgst -sha256 -r "$path" | cut -d' ' -f1)" == "$want" ]] \
                || { echo "input is missing or does not match its hash: $key" >&2; exit 1; }
            printf -v "$key" '%s' "$path"
            fields+=$'\n'"  \"${key}_sha256\": \"$want\","
        done
        export OUT DISK="$image" VARS="$vars" BRIDGEVM_PREBUILT_PROBE="$binary"
        run_gate "$fields" "$REPO/scripts/verify-snapshot-restore-boots.sh" ;;
    t17-windows-hvf-product-e2e)
        # A passing run keeps its installed VM as the inputs of a T19 job.
        exec "$REPO/scripts/live-gates/run-windows-product-e2e-tier.sh" --out "$OUT" --job-id "$JOB_ID" \
            --input-manifest "$MANIFEST" --retain-import-source \
            "$(python3 "$REPO/scripts/live-gates/product_e2e_retained_destination.py" "$OUT" "$JOB_ID")" ;;
    t19-windows-hvf-import-product-e2e)
        exec "$REPO/scripts/live-gates/run-windows-import-product-e2e-tier.sh" --out "$OUT" --job-id "$JOB_ID" \
            --input-manifest "$MANIFEST" ;;
    *) echo "unknown tier $TIER" >&2; exit 2 ;;
esac
