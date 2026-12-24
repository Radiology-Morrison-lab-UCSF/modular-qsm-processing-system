#!/usr/bin/env bash
set -euo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
backend=${1:-qsmxt}
case "$backend" in qsmxt|sti|both) ;; *) echo 'Usage: bash download-qsm-containers.sh [qsmxt|sti|both]' >&2; exit 2;; esac
command -v apptainer >/dev/null || { echo 'ERROR: install Apptainer first.' >&2; exit 1; }
command -v sha256sum >/dev/null || exit 1
source "$root/qsm-container-config.sh"
fetch() (
    set -euo pipefail
    local_target=$1
    uri=$2
    expected=$3
    if [ -e "$local_target" ]; then
        [ -f "$local_target" ] && [ ! -L "$local_target" ] || { echo "ERROR: refusing nonregular target: $local_target" >&2; exit 1; }
        printf '%s  %s\n' "$expected" "$local_target" | sha256sum -c -
        echo "Verified existing image: $local_target"
        exit 0
    fi
    mkdir -p -- "$(dirname -- "$local_target")"
    staging=$(mktemp -d "$(dirname -- "$local_target")/.container-download.XXXXXX")
    trap 'rm -rf -- "$staging"' EXIT
    echo "Downloading $uri"
    apptainer pull "$staging/image.sif" "$uri"
    printf '%s  %s\n' "$expected" "$staging/image.sif" | sha256sum -c -
    chmod a+r "$staging/image.sif"
    # Hard-link publication is atomic and refuses to overwrite an existing target.
    ln -- "$staging/image.sif" "$local_target"
    echo "Installed verified image: $local_target"
)
if [ "$backend" = qsmxt ] || [ "$backend" = both ]; then
    fetch "$QSMXT_CONTAINER" oras://docker.io/gamouzandeh/qsm-processing-qsmxt:4.0.0 3a6cb10f0bc7c89ffaf51943d47a7be808c7b423f464c27225ebeec3b8dac9fe
fi
if [ "$backend" = sti ] || [ "$backend" = both ]; then
    fetch "$STI_CONTAINER" oras://docker.io/gamouzandeh/qsm-processing-sti:2.0.0 10beb602b94bd8973d6e3c41aec54ec653f591b06d10478985c67b4b6d3619e4
fi
