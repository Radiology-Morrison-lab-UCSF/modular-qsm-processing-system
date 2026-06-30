#!/bin/bash
set -e

# USAGE:
# bash ./main.sh /path/to/processed-qsm-dicoms /path/to/raw-qsm-dicoms /path/to/raw-fgatir-dicoms

dir_processed_dicoms="$1"
dir_raw_qsm="$2"
dir_raw_fgatir="$3"

# --- Safety checks ---
if [[ ! -d "$dir_processed_dicoms" || ! -d "$dir_raw_qsm" || ! -d "$dir_raw_fgatir" ]]; then
  echo "Error: One or more input directories do not exist." >&2
  exit 1
fi

# --- Load required modules ---
if ! command -v module >/dev/null 2>&1; then
  source /etc/profile.d/modules.sh 2>/dev/null || \
  source /usr/share/Modules/init/bash 2>/dev/null
fi
module load brain brain-base

# --- Extract SeriesInstanceUIDs ---
get_uid() {
  local dir="$1"
  local first_dcm
  first_dcm=$(find "$dir" -type f -iname "*.dcm" | head -n 1)
  if [[ -z "$first_dcm" ]]; then
    echo "No DICOM files found in $dir" >&2
    exit 1
  fi
  dcmdump "$first_dcm" | grep "(0020,000e)" | awk -F'[' '{print $2}' | awk -F']' '{print $1}'
}

uid_raw_qsm=$(get_uid "$dir_raw_qsm")
uid_fgatir=$(get_uid "$dir_raw_fgatir")
uid_processed=$(get_uid "$dir_processed_dicoms")

echo "Raw QSM UID:        $uid_raw_qsm"
echo "FGATIR UID:         $uid_fgatir"
echo "Processed QSM UID:  $uid_processed"

# --- Compare UIDs ---
if [[ "$uid_processed" == "$uid_raw_qsm" || "$uid_processed" == "$uid_fgatir" ]]; then
  echo "ERROR: Processed QSM DICOMs share SeriesInstanceUID with raw QSM or FGATIR. Aborting to avoid overwriting." >&2
  exit 1
fi

# --- Safe to send ---
send_to_pacs --in_dir "$dir_processed_dicoms" --no_reid

echo "Processed QSM DICOMs successfully sent to PACS."
