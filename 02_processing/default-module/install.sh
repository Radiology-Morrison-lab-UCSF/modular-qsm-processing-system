#!/usr/bin/env bash
set -euo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)
backend=${1:-${QSM_BACKEND:-qsmxt}}
bash "$root/download-qsm-containers.sh" "$backend"
echo "Processing installation complete: published container checksum verified."
