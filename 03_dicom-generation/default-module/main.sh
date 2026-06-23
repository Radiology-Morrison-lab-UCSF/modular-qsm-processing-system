#!/bin/bash

set -e

source "$(realpath $(dirname "$BASH_SOURCE[0]"))/paths.sh"

loc_processed_qsm="$1"
dir_raw_fgatir="$2"
dir_dicoms_out="$2"

PrintUsage() {
    echo "Usage: $0 --processed-qsm FILE --fgatir-dicoms-dir DIR --out-dir DIR"
    exit 1    
}

ParseArgs() {
    
    loc_processed_qsm=""
    dir_raw_fgatir=""
    dir_dicoms_out=""

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --processed-qsm)
                loc_processed_qsm="$2"; shift 2;;
            --fgatir-dicoms-dir)
                dir_raw_fgatir="$2"; shift 2;;
            --out-dir)
                dir_dicoms_out="$2"; shift 2;;
            *)
                echo "Unknown option: $1"; PrintUsage;;
        esac
    done

    if [[ -z "$loc_processed_qsm" || -z "$dir_raw_fgatir" || -z "$dir_dicoms_out" ]]; then
        PrintUsage
    fi
}


SetPaths

ParseArgs "$@"

mkdir -p "$dir_dicoms_out"

if [[ -z "${DCMDICTPATH:-}" ]]; then
  for candidate_dic in \
    "/mnt/nfs/rad/apps/netopt/versions/dcmtk/dcmtk-3.6.9-linux-x86_64-static/share/dcmtk-3.6.9/dicom.dic" \
    "/mnt/nfs/rad/apps/netopt/versions/dcmtk/dcmtk-3.6.7-linux-x86_64-static/share/dcmtk/dicom.dic" \
    "/usr/local/share/dcmtk-3.6.9/dicom.dic" \
    "/usr/share/dcmtk/dicom.dic"; do
    if [[ -f "$candidate_dic" ]]; then
      export DCMDICTPATH="$candidate_dic"
      break
    fi
  done
fi

echo "--------------------------------------------------------------------------------------------------"
echo "Potentially not implemented properly - this is using the first dicom found. It might need the most"
echo "superior or inferior slice. Experiment to see if this is smart enough to get it right no matter"
echo "what you give it. If your results differ, then you need to be cleverer about which file first_dicom is"
echo "--------------------------------------------------------------------------------------------------"

# Validate inputs
if [[ ! -f "$loc_processed_qsm" ]]; then
  echo "Error: processed QSM file does not exist: $loc_processed_qsm"
  exit 1
fi

# Choose representative FGATIR dicom by InstanceNumber if available, else fallback to first by name.
first_dicom=""
if command -v gdcmdump >/dev/null 2>&1; then
  first_dicom=$(find "$dir_raw_fgatir" -maxdepth 1 -type f -iname '*.dcm' -print0 | xargs -0 -I {} sh -c 'inst=$(gdcmdump +P "(0020,0013)" "{}" 2>/dev/null | grep -oP "\[\K[0-9]+(?=\])" | head -n1; echo -e "${inst:-999999}\t{}" )' | sort -n | head -n1 | cut -f2-)
fi
if [[ -z "$first_dicom" ]]; then
  first_dicom=$(find "$dir_raw_fgatir" -maxdepth 1 -type f | sort | head -n 1)
fi

if [[ -z "$first_dicom" || ! -f "$first_dicom" ]]; then
  echo "Error: could not determine FGATIR DICOM file from $dir_raw_fgatir"
  find "$dir_raw_fgatir" -maxdepth 1 -type f | sed -n '1,20p'
  exit 1
fi

reference_dicom="$(mktemp --suffix=.dcm)"
trap 'rm -f "$reference_dicom"' EXIT
cp "$first_dicom" "$reference_dicom"

if command -v gdcmdump >/dev/null 2>&1 && gdcmdump "$reference_dicom" | grep -q "(0010,0030) DA (no value)"; then
  if ! command -v dcmodify >/dev/null 2>&1; then
    echo "Error: Patient Birth Date (0010,0030) is empty, but dcmodify is not available to patch the reference DICOM."
    exit 1
  fi
  if [[ -z "${DCMDICTPATH:-}" ]]; then
    echo "Error: Patient Birth Date (0010,0030) is empty, but DCMDICTPATH is not set and dicom.dic could not be found."
    exit 1
  fi

  pipeline_run_date="$(date +%Y%m%d)"
  echo "Patient Birth Date (0010,0030) is empty in reference DICOM; using pipeline run date: $pipeline_run_date"
  dcmodify -nb -i "(0010,0030)=$pipeline_run_date" "$reference_dicom"
fi

echo "loc_create_dicom: $loc_create_dicom"
echo "first_dicom: $first_dicom"
echo "reference_dicom: $reference_dicom"
echo "loc_processed_qsm: $loc_processed_qsm"
echo "dir_dicoms_out: $dir_dicoms_out"

dotnet "$loc_create_dicom" "$reference_dicom" "$loc_processed_qsm" "$dir_dicoms_out" "QSM-Aligned-To-FGATIR" --normalise

# Adding QSM Tags for PACS Viewing
echo "Running post-processing to add QSM tags"

in_abs="$(realpath "$dir_dicoms_out")"        # absolute input
rescaled_dir="${in_abs%/}-rescaled"           # /path/.../dicoms-rescaled
mkdir -p "$rescaled_dir"                      # MUST exist before bind

apptainer exec --cleanenv \
  --bind "$in_abs":/in \
  --bind "$rescaled_dir":/out \
  "$loc_qsm_apptainer_image" \
  python3 /opt/rescale-qsm-dicoms.py /in /out
