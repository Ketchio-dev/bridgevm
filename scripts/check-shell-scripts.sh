#!/usr/bin/env bash
# shellcheck, limited to the classes that are real defects: unchecked cd,
# rm -rf on an empty variable, unquoted expansion, unset variables.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
if ! command -v shellcheck >/dev/null && [[ -z "${CI:-}" ]]; then
  echo 'shell scripts: SKIP (shellcheck not installed)'
  exit 0
fi
git ls-files -z '*.sh' | xargs -0 -P 8 -n 30 shellcheck --shell=bash --external-sources \
  --include=SC2164,SC2115,SC2068,SC2086,SC2181,SC2154 --format=gcc
echo 'shell scripts: PASS'
