#!/usr/bin/env bash
# install.sh pins the full installer by SHA-256 and refuses to run on a stale pin.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
actual=$(shasum -a 256 scripts/install-bridgevm.sh | cut -d' ' -f1)
grep -qx "INSTALLER_SHA256=\"$actual\"" install.sh || {
  echo "install bootstrap: FAIL (install.sh must pin $actual)" >&2
  exit 1
}
echo "install bootstrap: PASS"
