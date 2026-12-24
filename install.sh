#!/usr/bin/env bash
set -euo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
backend=${QSM_BACKEND:-qsmxt}
monitoring=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --backend) [[ $# -ge 2 ]] || { echo "Missing backend" >&2; exit 2; }; backend=$2; shift 2 ;;
        --with-monitoring) monitoring=1; shift ;;
        -h|--help) echo "Usage: bash install.sh [--backend qsmxt|sti|both] [--with-monitoring]"; exit 0 ;;
        *) echo "Unknown argument: $1" >&2; exit 2 ;;
    esac
done
case "$backend" in qsmxt|sti|both) ;; *) echo "Invalid backend: $backend" >&2; exit 2 ;; esac
bash "$root/02_processing/default-module/install.sh" "$backend"
bash "$root/03_dicom-generation/default-module/install.sh"
if [[ "$monitoring" == 1 ]]; then
    bash "$root/01_input/install.sh"
fi
bash "$root/04_output/install.sh"
if [[ "$backend" == sti || "$backend" == both ]]; then
    echo "STI reconstruction additionally requires host MATLAB and STI Suite; configure these separately."
fi
echo "Installation complete. No host Python environment or .NET SDK installed."
echo "Container selection for processing remains controlled by QSM_BACKEND."
