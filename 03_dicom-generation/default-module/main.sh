#!/bin/bash

set -euo pipefail

source "$(realpath "$(dirname "$BASH_SOURCE[0]")")/paths.sh"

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
                echo "Unknown option: $1"
                PrintUsage;;
        esac
    done

    if [[ -z "${loc_processed_qsm:-}" || -z "${dir_raw_fgatir:-}" || -z "${dir_dicoms_out:-}" ]]; then
        PrintUsage
    fi
}

# STI export uses only the portable backend container.
if [[ ${QSM_BACKEND:-qsmxt} == sti || ${QSM_BACKEND:-qsmxt} == qsmxt ]]; then
    ParseArgs "$@"
    source "$(dirname -- "$(realpath -- "${BASH_SOURCE[0]}")")/../../qsm-container-config.sh"
    case "${QSM_BACKEND:-qsmxt}" in
        sti) image="${STI_CONTAINER:?STI_CONTAINER is not configured}" ;;
        qsmxt) image="${QSMXT_CONTAINER:?QSMXT_CONTAINER is not configured}" ;;
    esac
    [[ -f "$image" ]] || { echo ERROR: STI tools container missing >&2; exit 1; }
    [[ -n "${QSM_RUN_DIR:-}" && -d "${QSM_RUN_DIR:-}" ]] || { echo ERROR: QSM_RUN_DIR must identify an existing run directory >&2; exit 1; }
    qsm_file=$(realpath -e "$loc_processed_qsm")
    ref_dir=$(realpath -e "$dir_raw_fgatir")
    mkdir -p "$dir_dicoms_out"
    out_dir=$(realpath -e "$dir_dicoms_out")
    out_parent=$(dirname "$out_dir")
    out_name=$(basename "$out_dir")
    run_dir=$(realpath -e "$QSM_RUN_DIR")
    echo Running selected-backend DICOM export inside portable container
    exec apptainer exec --cleanenv --no-home          --env "QSM_BACKEND=${QSM_BACKEND:-qsmxt}" --env QSM_RUN_DIR=/run          --env GENERATE_HYBRID="${GENERATE_HYBRID:-0}"          --env HYBRID_QSM_OPACITY="${HYBRID_QSM_OPACITY:-0.30}"          --env SKIP_QSM_RESCALE="${SKIP_QSM_RESCALE:-0}"          --bind "$qsm_file:/input/$(basename -- "$qsm_file"):ro"          --bind "$ref_dir:/fgatir:ro"          --bind "$out_parent:/output:rw"          --bind "$run_dir:/run:rw"          "$image" bash /opt/dicom-tools/stage3-portable.sh          --processed-qsm "/input/$(basename -- "$qsm_file")" --fgatir-dicoms-dir /fgatir          --out-dir "/output/$out_name"
fi

SetPaths
ParseArgs "$@"

# Resolve nested DICOM inputs before reference selection and export.
if [[ -d "$dir_raw_fgatir/dicoms" ]]; then
    dir_raw_fgatir=$(realpath "$dir_raw_fgatir/dicoms")
    echo "Using nested FGATIR DICOM directory: $dir_raw_fgatir"
fi
[[ -d "$dir_raw_fgatir" ]] || { echo "ERROR: FGATIR DICOM directory does not exist: $dir_raw_fgatir" >&2; exit 1; }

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
echo "Potentially not implemented properly - this is using a vendor-aware reference DICOM selection."
echo "GE/Philips keep the existing InstanceNumber ordering; Siemens uses physical slice position."
echo "--------------------------------------------------------------------------------------------------"

if [[ ! -f "$loc_processed_qsm" ]]; then
  echo "Error: processed QSM file does not exist: $loc_processed_qsm"
  exit 1
fi

choose_reference_dicom() {
  local dicom_dir="$1"
  local fallback_dicom=""
  local manufacturer=""
  local first_dicom=""

  if command -v dcmdump >/dev/null 2>&1; then
    fallback_dicom=$(apptainer exec --cleanenv --bind "$dicom_dir:/reference:ro" "$loc_qsm_apptainer_image" python3 - "$dicom_dir" <<'INNERPY'
import sys
from pathlib import Path
import pydicom
records = []
for path in sorted(Path("/reference").iterdir()):
    if not path.is_file():
        continue
    try:
        ds = pydicom.dcmread(str(path), stop_before_pixels=True)
        if all(k in ds for k in ("SOPClassUID", "Rows", "Columns", "InstanceNumber")):
            records.append((int(ds.InstanceNumber), path.name))
    except Exception:
        continue
if not records:
    raise SystemExit("ERROR: no readable DICOM images with top-level InstanceNumber found")
print(Path(sys.argv[1]) / min(records)[1])
INNERPY
)
  fi

  if [[ -z "$fallback_dicom" ]]; then
    fallback_dicom=$(find "$dicom_dir" -maxdepth 1 -type f | LC_ALL=C sort | head -n 1)
  fi

  if [[ -z "$fallback_dicom" || ! -f "$fallback_dicom" ]]; then
    echo "Error: could not determine FGATIR DICOM file from $dicom_dir" >&2
    find "$dicom_dir" -maxdepth 1 -type f | sed -n '1,20p'
    exit 1
  fi

  if command -v dcmdump >/dev/null 2>&1; then
    manufacturer=$(dcmdump +P 0008,0070 "$fallback_dicom" 2>/dev/null | sed -n 's/.*\[\(.*\)\].*/\1/p' | head -n1 | tr -d '\r' || true)
  fi

  if [[ "${manufacturer,,}" == *siemens* ]]; then
    echo "Siemens manufacturer detected; selecting reference DICOM by physical slice position." >&2
    first_dicom=$(python3 - "$dicom_dir" <<'INNERPY'
import math
import os
import re
import subprocess
import sys

dicom_dir = sys.argv[1]
paths = [os.path.join(dicom_dir, f) for f in sorted(os.listdir(dicom_dir)) if os.path.isfile(os.path.join(dicom_dir, f))]
if not paths:
    sys.exit(1)

def tag_value(path, tag):
    try:
        out = subprocess.check_output(["dcmdump", "+P", tag, path], stderr=subprocess.DEVNULL, text=True)
    except Exception:
        return None
    m = re.search(r'\[(.*?)\]', out, re.S)
    return m.group(1).strip() if m else None

def nums(text):
    if not text:
        return []
    return [float(x) for x in re.findall(r'[-+]?\d*\.?\d+(?:[eE][-+]?\d+)?', text)]

records = []
for path in paths:
    iop = nums(tag_value(path, "0020,0037"))
    ipp = nums(tag_value(path, "0020,0032"))
    inst = tag_value(path, "0020,0013")
    inst_num = int(inst) if inst and inst.strip().isdigit() else 10**9
    score = None
    if len(iop) >= 6 and len(ipp) >= 3:
        row = iop[:3]
        col = iop[3:6]
        normal = [
            row[1]*col[2] - row[2]*col[1],
            row[2]*col[0] - row[0]*col[2],
            row[0]*col[1] - row[1]*col[0],
        ]
        score = ipp[0]*normal[0] + ipp[1]*normal[1] + ipp[2]*normal[2]
    records.append((score, inst_num, path))

finite = [r for r in records if r[0] is not None and math.isfinite(r[0])]
if finite:
    chosen = min(finite, key=lambda r: (r[0], r[1], r[2]))
else:
    chosen = min(records, key=lambda r: (r[1], r[2]))
print(chosen[2])
INNERPY
)
  else
    first_dicom="$fallback_dicom"
  fi

  printf '%s\n' "$first_dicom"
}

first_dicom="$(choose_reference_dicom "$dir_raw_fgatir")"

if [[ -z "${QSM_RUN_DIR:-}" || ! -d "$QSM_RUN_DIR" ]]; then
    echo "ERROR: Stage 3 requires an existing QSM_RUN_DIR supplied by the pipeline." >&2
    exit 1
fi
stage3_tmp_root="$QSM_RUN_DIR/stage3/tmp"
mkdir -p "$stage3_tmp_root"
reference_dicom="$(mktemp "$stage3_tmp_root/reference.XXXXXX.dcm")"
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

if command -v dcmdump >/dev/null 2>&1 && command -v dcmodify >/dev/null 2>&1; then
  pipeline_run_time="$(date +%H%M%S)"
  for time_tag in 0008,0013 0008,0030 0008,0031 0008,0032 0008,0033; do
    original_time="$(dcmdump +P "$time_tag" "$reference_dicom" 2>/dev/null | grep -oP '\[\K[^]]+(?=\])|\bTM\s+\K[-+0-9.]+' | head -n1 || true)"
    clean_time="${original_time%%.*}"
    if [[ ! "$clean_time" =~ ^[0-9]{6}$ ]]; then
      clean_time="$pipeline_run_time"
    fi
    dcmodify -nb -i "($time_tag)=$clean_time" "$reference_dicom"
  done

  spacing_between_slices="$(dcmdump +P 0018,0088 "$reference_dicom" 2>/dev/null | grep -oP '\[\K[^]]+(?=\])|\bDS\s+\K[-+0-9.eE]+' | head -n1 || true)"
  if [[ -z "$spacing_between_slices" ]]; then
    slice_thickness="$(dcmdump +P 0018,0050 "$reference_dicom" 2>/dev/null | grep -oP '\[\K[^]]+(?=\])|\bDS\s+\K[-+0-9.eE]+' | head -n1 || true)"
    if [[ -n "$slice_thickness" ]]; then
      echo "SpacingBetweenSlices (0018,0088) missing in reference DICOM; using SliceThickness: $slice_thickness"
      dcmodify -nb -i "(0018,0088)=$slice_thickness" "$reference_dicom"
    fi
  fi
fi

echo "loc_create_dicom: $loc_create_dicom"
echo "first_dicom: $first_dicom"
echo "reference_dicom: $reference_dicom"
echo "loc_processed_qsm: $loc_processed_qsm"
echo "dir_dicoms_out: $dir_dicoms_out"

manufacturer="$(dcmdump +P 0008,0070 "$reference_dicom" 2>/dev/null | sed -n 's/.*\[\(.*\)\].*/\1/p' | head -n1 | tr -d '\r' || true)"

if [[ "${manufacturer,,}" == *siemens* ]]; then
  echo "Siemens detected; exporting DICOMs by cloning FGATIR slice headers and extracting sagittal x-slices."
  abs_qsm_dir="$(realpath "$(dirname "$loc_processed_qsm")")"
  qsm_name="$(basename "$loc_processed_qsm")"
  abs_ref_dir="$(realpath "$dir_raw_fgatir")"
  abs_out_dir="$(realpath "$dir_dicoms_out")"

  apptainer exec --cleanenv \
    --bind "$abs_qsm_dir":/qsm \
    --bind "$abs_ref_dir":/ref \
    --bind "$abs_out_dir":/out \
    "$loc_qsm_apptainer_image" \
    python3 - /ref "/qsm/$qsm_name" /out <<'PY'
import copy
import glob
import math
import os
import re
import sys

import numpy as np
import pydicom
import SimpleITK as sitk
from pydicom.dataset import FileMetaDataset
from pydicom.uid import ExplicitVRLittleEndian, generate_uid

ref_dir, qsm_path, out_dir = sys.argv[1:4]


def parse_numbers(text):
    if not text:
        return []
    return [float(x) for x in re.findall(r'[-+]?\d*\.?\d+(?:[eE][-+]?\d+)?', str(text))]


def sort_key(ds):
    iop = parse_numbers(getattr(ds, "ImageOrientationPatient", None))
    ipp = parse_numbers(getattr(ds, "ImagePositionPatient", None))
    inst = getattr(ds, "InstanceNumber", None)
    try:
        inst_num = int(inst)
    except Exception:
        inst_num = 10**9
    if len(iop) >= 6 and len(ipp) >= 3:
        row = np.array(iop[:3], dtype=float)
        col = np.array(iop[3:6], dtype=float)
        normal = np.cross(row, col)
        score = float(np.dot(np.array(ipp[:3], dtype=float), normal))
        return (score, inst_num)
    return (float("inf"), inst_num)

ref_paths = []
for pat in ("*.IMA", "*.ima", "*.dcm", "*.DCM"):
    ref_paths.extend(glob.glob(os.path.join(ref_dir, pat)))
ref_paths = [p for p in sorted(ref_paths) if os.path.isfile(p)]
if not ref_paths:
    raise RuntimeError(f"No reference DICOMs found in {ref_dir}")

ref_datasets = []
for path in ref_paths:
    ds = pydicom.dcmread(path, force=True, stop_before_pixels=True)
    ref_datasets.append((sort_key(ds), path, ds))
ref_datasets.sort(key=lambda t: (t[0][0], t[0][1], t[1]))
ref_paths = [t[1] for t in ref_datasets]
first_ref = ref_datasets[0][2]
rows = int(first_ref.Rows)
cols = int(first_ref.Columns)
n_slices = len(ref_paths)

qsm_img = sitk.ReadImage(qsm_path)
size = qsm_img.GetSize()  # (x, y, z)
if int(size[0]) != n_slices:
    raise RuntimeError(
        f"QSM x-size {size[0]} does not match reference slice count {n_slices}."
    )

# Build a display-only 16-bit QSM image using a robust percentile window.
# This keeps the export self-contained without matching the FGATIR histogram.
qsm_vol = sitk.GetArrayViewFromImage(qsm_img).astype(np.float32)
finite = qsm_vol[np.isfinite(qsm_vol)]
if finite.size == 0:
    raise RuntimeError("QSM volume contains no finite voxels for Siemens export.")

qsm_lo, qsm_hi = np.percentile(finite, [0.5, 99.5])
qsm_lo = float(qsm_lo)
qsm_hi = float(qsm_hi)
if not np.isfinite(qsm_lo) or not np.isfinite(qsm_hi) or qsm_hi <= qsm_lo:
    qsm_lo = float(np.min(finite))
    qsm_hi = float(np.max(finite))
    if qsm_hi <= qsm_lo:
        qsm_hi = qsm_lo + 1.0
display_range = qsm_hi - qsm_lo
print(f"Siemens QSM display range: lo={qsm_lo:.6f}, hi={qsm_hi:.6f}")

series_uid = generate_uid()
series_desc = "QSM-Aligned-To-FGATIR"

spacing_between_slices = getattr(first_ref, "SpacingBetweenSlices", None)
slice_thickness = getattr(first_ref, "SliceThickness", None)
pixel_spacing = getattr(first_ref, "PixelSpacing", None)
orientation = getattr(first_ref, "ImageOrientationPatient", None)

for i, ref_path in enumerate(ref_paths):
    slice_img = sitk.Extract(qsm_img, [1, int(size[1]), int(size[2])], [i, 0, 0])
    slice_arr = sitk.GetArrayFromImage(slice_img)
    slice_arr = np.squeeze(slice_arr)
    if slice_arr.ndim != 2:
        raise RuntimeError(f"Expected 2D slice, got shape {slice_arr.shape} at slice {i}")
    if slice_arr.shape == (cols, rows):
        slice_arr = slice_arr.T
    elif slice_arr.shape != (rows, cols):
        raise RuntimeError(f"Slice shape {slice_arr.shape} does not match reference {rows}x{cols}")

    ds = pydicom.dcmread(ref_path, force=True)
    ds = copy.deepcopy(ds)
    if getattr(ds, "file_meta", None) is None:
        ds.file_meta = FileMetaDataset()
    ds.file_meta.TransferSyntaxUID = ExplicitVRLittleEndian

    ds.SeriesInstanceUID = series_uid
    ds.SOPInstanceUID = generate_uid()
    ds.InstanceNumber = i + 1
    ds.SeriesDescription = series_desc
    ds.SequenceName = series_desc
    ds.ProtocolName = series_desc
    ds.ImageType = ["DERIVED", "SECONDARY", "OTHER"]
    ds.Rows = rows
    ds.Columns = cols
    ds.SamplesPerPixel = 1
    ds.PhotometricInterpretation = "MONOCHROME2"
    ds.BitsAllocated = 16
    ds.BitsStored = 16
    ds.HighBit = 15
    ds.PixelRepresentation = 0
    if pixel_spacing is not None:
        ds.PixelSpacing = [str(float(pixel_spacing[0])), str(float(pixel_spacing[1]))]
    if slice_thickness is not None:
        ds.SliceThickness = str(float(slice_thickness))
    if spacing_between_slices is not None:
        ds.SpacingBetweenSlices = str(float(spacing_between_slices))
    elif slice_thickness is not None:
        ds.SpacingBetweenSlices = str(float(slice_thickness))
    if orientation is not None:
        ds.ImageOrientationPatient = [str(v) for v in orientation]
    if hasattr(ds, "ImagePositionPatient"):
        ds.ImagePositionPatient = [str(v) for v in ds.ImagePositionPatient]
    
    slice_arr = slice_arr.T
    slice_arr = np.flipud(slice_arr)
    slice_arr = np.fliplr(slice_arr)
    q = np.asarray(slice_arr, dtype=np.float32)
    q = np.clip(q, qsm_lo, qsm_hi)
    q = np.round((q - qsm_lo) * (65535.0 / display_range)).astype(np.uint16)

    # Make the export self-contained for viewers that ignore or poorly handle rescale tags.
    ds.RescaleIntercept = "0"
    ds.RescaleSlope = "1"
    ds.WindowCenter = "32768"
    ds.WindowWidth = "65535"
    ds.SmallestImagePixelValue = int(q.min())
    ds.LargestImagePixelValue = int(q.max())
  
    ds.PixelData = np.ascontiguousarray(q).tobytes()

    ds.save_as(os.path.join(out_dir, f"{i}.dcm"), write_like_original=False)

print(f"Wrote Siemens DICOM series to {out_dir}")
PY
else
  echo "Non-Siemens detected; using CreateDicom.dll export path."
  dotnet "$loc_create_dicom" "$reference_dicom" "$loc_processed_qsm" "$dir_dicoms_out" "QSM-Aligned-To-FGATIR" --normalise
fi

in_abs="$(realpath "$dir_dicoms_out")"
rescaled_dir="${in_abs%/}-rescaled"
mkdir -p "$rescaled_dir"

if [[ "${SKIP_QSM_RESCALE:-0}" == "1" ]]; then
  echo "Skipping final QSM rescale/tagging step for this run."
  echo "Copying CreateDicom output into: $rescaled_dir"
  find "$in_abs" -maxdepth 1 -type f \( -iname '*.dcm' -o -iname '*.IMA' -o -iname '*.ima' \) -exec cp -n {} "$rescaled_dir"/ \;
else
  echo "Running post-processing to add QSM tags"
  apptainer exec --cleanenv     --bind "$in_abs":/in     --bind "$rescaled_dir":/out     "$loc_qsm_apptainer_image"     python3 /opt/rescale-qsm-dicoms.py /in /out
fi

# =========================================================================
# Optional FGATIR + QSM hybrid DICOM generation
# =========================================================================

if [[ "${GENERATE_HYBRID:-0}" == "1" ]]; then

    HYBRID_QSM_OPACITY="${HYBRID_QSM_OPACITY:-0.30}"
    hybrid_dir="${in_abs%/}-hybrid"

    echo "------------------------------------------------------------"
    echo "Generating FGATIR-QSM hybrid DICOM series"
    echo "FGATIR:      $dir_raw_fgatir"
    echo "QSM:         $rescaled_dir"
    echo "Output:      $hybrid_dir"
    echo "QSM opacity: $HYBRID_QSM_OPACITY"
    echo "------------------------------------------------------------"

    # ---------------------------------------------------------------------
    # The original scanner FGATIR DICOMs may use JPEG-Lossless compression.
    # pydicom inside the QSMxT container cannot decode that compression.
    #
    # Create a temporary uncompressed copy of the FGATIR series using
    # gdcmconv on the host. The original FGATIR DICOMs are not modified.
    # ---------------------------------------------------------------------

    if ! command -v gdcmconv >/dev/null 2>&1; then
        echo "Error: gdcmconv is required for hybrid generation but was not found."
        exit 1
    fi

    hybrid_fgatir_tmp="$(mktemp -d "$stage3_tmp_root/qsm-hybrid-fgatir.XXXXXX")"

    echo "Temporarily decompressing FGATIR DICOMs into:"
    echo "$hybrid_fgatir_tmp"

    hybrid_slice_count=0

    while IFS= read -r -d '' src_dicom; do

        output_dicom="$hybrid_fgatir_tmp/$(basename "$src_dicom")"

        gdcmconv --raw "$src_dicom" "$output_dicom"

        hybrid_slice_count=$((hybrid_slice_count + 1))

    done < <(
        find "$dir_raw_fgatir" -maxdepth 1 -type f \
            \( -iname '*.dcm' -o -iname '*.IMA' -o -iname '*.ima' \) \
            -print0
    )

    if [[ "$hybrid_slice_count" -eq 0 ]]; then
        echo "Error: no FGATIR DICOMs were found for hybrid generation."
        rm -rf "$hybrid_fgatir_tmp"
        exit 1
    fi

    echo "Decompressed $hybrid_slice_count FGATIR DICOM slices."

    # ---------------------------------------------------------------------
    # Run hybrid creation inside the existing QSMxT container.
    # ---------------------------------------------------------------------

    mkdir -p "$hybrid_dir"

    abs_qsm_rescaled="$(realpath "$rescaled_dir")"
    abs_hybrid_dir="$(realpath "$hybrid_dir")"
    abs_create_hybrid="$(realpath "$loc_create_hybrid")"

    apptainer exec --cleanenv \
        --bind "$hybrid_fgatir_tmp":/fgatir \
        --bind "$abs_qsm_rescaled":/qsm \
        --bind "$abs_hybrid_dir":/out \
        --bind "$abs_create_hybrid":/opt/create-hybrid-dicoms.py \
        "$loc_qsm_apptainer_image" \
        python3 /opt/create-hybrid-dicoms.py \
            /fgatir \
            /qsm \
            /out \
            --qsm-opacity "$HYBRID_QSM_OPACITY"

    echo "Hybrid DICOM generation complete:"
    echo "$hybrid_dir"

    # Remove only the temporary uncompressed FGATIR copies.
    echo "Removing temporary uncompressed FGATIR DICOMs."
    rm -rf "$hybrid_fgatir_tmp"

else

    echo "Hybrid DICOM generation disabled (GENERATE_HYBRID != 1)."

fi