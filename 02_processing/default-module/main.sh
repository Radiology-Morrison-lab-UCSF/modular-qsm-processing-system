#!/bin/bash
set -e

# This file processess QSM images
# It must run in bash and take in the following positional arguments:
# <directory-of-unprocessed-qsm-dicoms> <dir-t1-dicoms> <dir-fgatir-dicoms> <full-path-to-save-the-final-qsm-nifti-to> [full-path-a-working-dir (optional)] [is-realimag-format (optional)]
# e.g. used like
# bash ./main.sh /path/to/qsm-dicoms/ /path/to/t1-dicoms/ /path/to/fgatir-dicoms/ /path/to/save/final/qsm/to/final_qsm.nii.gz [full-path-a-working-dir (optional)] [is-realimag-format (optional)]

###############################################################
# HPC safety settings
###############################################################

# Limit CPU usage for ANTs / HD-BET
export ITK_GLOBAL_DEFAULT_NUMBER_OF_THREADS=4
export OMP_NUM_THREADS=4
export OPENBLAS_NUM_THREADS=4
export MKL_NUM_THREADS=4

ParseInputs() {
  qsm_only=false

  # QSM-only usage:
  # main.sh --qsm-only <dir-qsm-dicoms> <loc-output-qsm> [is-realimag-format]
  if [[ "${1:-}" == "--qsm-only" ]]; then
    qsm_only=true
    shift

    if [[ $# -lt 2 || $# -gt 3 ]]; then
      echo "Usage: $0 --qsm-only <dir-qsm-dicoms> <loc-output-qsm> [is-realimag-format]"
      exit 1
    fi

    dir_input_unprocessed_qsm_dicoms="$1"
    loc_final_qsm="$2"
    is_realimag_format="${3:-true}"

    dir_input_t1_dicoms=""
    dir_input_fgatir_dicoms=""
    dir_working=""

    if [[ ! -d "$dir_input_unprocessed_qsm_dicoms" ]]; then
      echo "Error: '$dir_input_unprocessed_qsm_dicoms' does not exist or is not a directory."
      exit 1
    fi

  else
    # Existing full pipeline interface
    if [[ $# -lt 4 || $# -gt 6 ]]; then
      echo "Usage: $0 <dir-unprocessed-qsm-dicoms> <dir-t1-dicoms> <dir-fgatir-dicoms> <loc-final-result> [dir-working] [is-realimag-format]"
      echo "   or: $0 --qsm-only <dir-qsm-dicoms> <loc-output-qsm> [is-realimag-format]"
      exit 1
    fi

    dir_input_unprocessed_qsm_dicoms="$1"
    dir_input_t1_dicoms="$2"
    dir_input_fgatir_dicoms="$3"
    loc_final_qsm="$4"
    dir_working="$5"
    is_realimag_format="$6"

    for dir in "$dir_input_unprocessed_qsm_dicoms" "$dir_input_t1_dicoms" "$dir_input_fgatir_dicoms"; do
      echo "Checking directory: $dir"
      if [[ ! -d "$dir" ]]; then
        echo "Error: '$dir' does not exist or is not a directory."
        exit 1
      fi
    done
  fi

  dir_this_module=$(realpath "$(dirname "$BASH_SOURCE[0]")")/
}

CreateWorkingDir() {
  # Use the consolidated run directory when no explicit working path was supplied.
  if [[ -z "${dir_working:-}" && -n "${QSM_RUN_DIR:-}" ]]; then
    dir_working="$QSM_RUN_DIR/stage2"
    echo "Using consolidated Stage 2 working directory: $dir_working"
  fi
  # Set up paths
  if [[ -z "$dir_working" ]]; then
    local scratch_root="${QSM_WORK_ROOT:-/scratch}"
    mkdir -p "$scratch_root"
    dir_working=$(mktemp -d "$scratch_root/qsmxt.XXXXXX")
    dir_working_auto_created=true
    echo "No working directory provided. Created temporary directory: $dir_working"
  else
    mkdir -p "$dir_working"
    dir_working_auto_created=false
    echo "Working directory provided. This will not automatically be cleaned up"
  fi

  dir_runtime_tmp="$dir_working/tmp"
  mkdir -p "$dir_runtime_tmp"
  export TMPDIR="$dir_runtime_tmp"
  export TEMP="$dir_runtime_tmp"
  export TMP="$dir_runtime_tmp"
}

CleanupWorkingDir() {
  if [[ "${dir_working_auto_created:-false}" == "true" && -n "${dir_working:-}" && -d "$dir_working" ]]; then
    rm -rf "$dir_working"
  fi
}

ClearStage2WorkingState() {
  echo "Clearing Stage 2 working inputs/outputs from previous runs..."

  for dir_to_clear in "$dir_dicoms_raw" "$dir_out" "$dir_fake_home"; do
    if [[ -z "${dir_to_clear:-}" ]]; then
      echo "Error: refusing to clear an empty working path."
      exit 1
    fi

    case "$dir_to_clear" in
      "$dir_working"/*)
        rm -rf "$dir_to_clear"
        ;;
      *)
        echo "Error: refusing to clear path outside working directory: $dir_to_clear"
        exit 1
        ;;
    esac
  done
}

RunQSMXTPipeline() {
  echo "Running QSMxT pipeline (backend: ${QSM_BACKEND:-qsmxt})"

  mkdir -p "$dir_dicoms_raw"
  mkdir -p "$dir_dicoms_qsm"
  mkdir -p "$dir_dicoms_t1"
  mkdir -p "$dir_dicoms_fgatir"

  echo "Copying input data into working directory structure..."
  cp -rn "$dir_input_t1_dicoms" "${dir_dicoms_t1%/}"
  cp -rn "$dir_input_fgatir_dicoms" "${dir_dicoms_fgatir%/}"
  cp -rn "$dir_input_unprocessed_qsm_dicoms" "${dir_dicoms_qsm%/}"

  # Skip only if QSMxT outputs already exist
  if [[ -f "$loc_qsmxt_qsm_brainmask" && \
        -f "$dir_qsmxt_out/$fn_qsmxt_qsm_processed" && \
        -f "$loc_qsmxt_t1" && \
        -f "$loc_qsmxt_t1_brainmask" && \
        -f "$loc_qsmxt_t1ToQSM" ]]; then
    echo "QSMxT outputs found. Processing skipped."
    return 0
  fi

  dir_dicoms_raw_relative="${dir_dicoms_raw#$dir_working/}"
  dir_qsmxt_out_relative="${dir_qsmxt_out#$dir_working/}"

  rm -rf "$dir_fake_home"
  mkdir -p "$dir_fake_home/$USER"

  if [[ "$is_realimag_format" == "true" || "$is_realimag_format" == "1" || "$is_realimag_format" == "yes" ]]; then
    echo "Running QSMxT pipeline for real/imaginary format"
    [ -f "$loc_qsm_apptainer_image" ] || { echo "ERROR: container not found"; exit 1; }

	    apptainer run \
    --bind "$dir_this_module/process-qsm-resumable.sh:/opt/process-qsm.sh:ro" \
	      "${apptainer_cleanenv_args[@]}" \
	      --no-home \
	      --nv \
	      --env ITK_GLOBAL_DEFAULT_NUMBER_OF_THREADS=4 \
	      --env OMP_NUM_THREADS=4 \
        --env TMPDIR=/working/tmp \
        --env TEMP=/working/tmp \
        --env TMP=/working/tmp \
	      --bind "$dir_fake_home":/home/ \
	      --cwd /opt/ \
	      --bind "$dir_working":/working/ \
      "$loc_qsm_apptainer_image" \
      --dicoms "/working/$dir_dicoms_raw_relative" \
      --out "/working/$dir_qsmxt_out_relative" \
      --tmp "/working/tmp" \
    "${qsm_resume_args[@]}" \
      --realimag_ge
  else
    echo "Running QSMxT pipeline for standard format"
    [ -f "$loc_qsm_apptainer_image" ] || { echo "ERROR: container not found"; exit 1; }

	    apptainer run \
    --bind "$dir_this_module/process-qsm-resumable.sh:/opt/process-qsm.sh:ro" \
	      "${apptainer_cleanenv_args[@]}" \
	      --no-home \
	      --nv \
	      --env ITK_GLOBAL_DEFAULT_NUMBER_OF_THREADS=4 \
	      --env OMP_NUM_THREADS=4 \
        --env TMPDIR=/working/tmp \
        --env TEMP=/working/tmp \
        --env TMP=/working/tmp \
	      --bind "$dir_fake_home":/home/ \
	      --cwd /opt/ \
	      --bind "$dir_working":/working/ \
      "$loc_qsm_apptainer_image" \
      --dicoms "/working/$dir_dicoms_raw_relative" \
      --out "/working/$dir_qsmxt_out_relative" \
      --tmp "/working/tmp" \
    "${qsm_resume_args[@]}"
  fi
}

RunQSMOnlyPipeline() {
  echo "Running QSMxT QSM-only reconstruction"

  mkdir -p "$dir_dicoms_raw"
  mkdir -p "$dir_dicoms_qsm"
  mkdir -p "$dir_qsmxt_out"

  echo "Copying QSM DICOMs into working directory..."
  cp -rn "$dir_input_unprocessed_qsm_dicoms" "${dir_dicoms_qsm%/}"

  dir_dicoms_raw_relative="${dir_dicoms_raw#$dir_working/}"
  dir_qsmxt_out_relative="${dir_qsmxt_out#$dir_working/}"

  rm -rf "$dir_fake_home"
  mkdir -p "$dir_fake_home/$USER"

  [ -f "$loc_qsm_apptainer_image" ] || {
    echo "ERROR: QSMxT container not found: $loc_qsm_apptainer_image"
    exit 1
  }

  qsm_only_args=(--qsm_only)

  if [[ "$is_realimag_format" == "true" || \
        "$is_realimag_format" == "1" || \
        "$is_realimag_format" == "yes" ]]; then
    echo "QSM-only input format: GE real/imaginary"
    qsm_only_args+=(--realimag_ge)
  fi

  apptainer run \
    --bind "$dir_this_module/process-qsm-resumable.sh:/opt/process-qsm.sh:ro" \
    "${apptainer_cleanenv_args[@]}" \
    --no-home \
    --nv \
    --env ITK_GLOBAL_DEFAULT_NUMBER_OF_THREADS=4 \
    --env OMP_NUM_THREADS=4 \
    --env TMPDIR=/working/tmp \
    --env TEMP=/working/tmp \
    --env TMP=/working/tmp \
    --bind "$dir_fake_home":/home/ \
    --cwd /opt/ \
    --bind "$dir_working":/working/ \
    "$loc_qsm_apptainer_image" \
    --dicoms "/working/$dir_dicoms_raw_relative" \
    --out "/working/$dir_qsmxt_out_relative" \
    --tmp "/working/tmp" \
    "${qsm_resume_args[@]}" \
    "${qsm_only_args[@]}"

  echo "QSM-only reconstruction completed."
}
RunSTIContainerPreprocessing() {
  echo "Running STI preprocessing (backend: sti)"

  mkdir -p "$dir_dicoms_raw"
  mkdir -p "$dir_dicoms_qsm"
  mkdir -p "$dir_dicoms_t1"
  mkdir -p "$dir_dicoms_fgatir"

  echo "Copying input data into working directory structure..."
  cp -rn "$dir_input_t1_dicoms" "${dir_dicoms_t1%/}"
  cp -rn "$dir_input_fgatir_dicoms" "${dir_dicoms_fgatir%/}"
  cp -rn "$dir_input_unprocessed_qsm_dicoms" "${dir_dicoms_qsm%/}"

  dir_dicoms_raw_relative="${dir_dicoms_raw#$dir_working/}"
  dir_qsmxt_out_relative="${dir_qsmxt_out#$dir_working/}"

  rm -rf "$dir_fake_home"
  mkdir -p "$dir_fake_home/$USER"

  echo "Running STI container preprocessing"
  [ -f "$loc_qsm_apptainer_image" ] || { echo "ERROR: STI container not found"; exit 1; }

  if [[ "$is_realimag_format" == "true" || "$is_realimag_format" == "1" || "$is_realimag_format" == "yes" ]]; then
	    apptainer run \
	      "${apptainer_cleanenv_args[@]}" \
	      --no-home \
	      --nv \
	      --env ITK_GLOBAL_DEFAULT_NUMBER_OF_THREADS=4 \
	      --env OMP_NUM_THREADS=4 \
        --env TMPDIR=/working/tmp \
        --env TEMP=/working/tmp \
        --env TMP=/working/tmp \
	      --bind "$dir_fake_home":/home/ \
	      --cwd /opt/ \
	      --bind "$dir_working":/working/ \
      "$loc_qsm_apptainer_image" \
      --dicoms "/working/$dir_dicoms_raw_relative" \
      --out "/working/$dir_qsmxt_out_relative" \
      --realimag_ge \
      --preproc_only
  else
	    apptainer run \
	      "${apptainer_cleanenv_args[@]}" \
	      --no-home \
	      --nv \
	      --env ITK_GLOBAL_DEFAULT_NUMBER_OF_THREADS=4 \
	      --env OMP_NUM_THREADS=4 \
        --env TMPDIR=/working/tmp \
        --env TEMP=/working/tmp \
        --env TMP=/working/tmp \
	      --bind "$dir_fake_home":/home/ \
	      --cwd /opt/ \
	      --bind "$dir_working":/working/ \
      "$loc_qsm_apptainer_image" \
      --dicoms "/working/$dir_dicoms_raw_relative" \
      --out "/working/$dir_qsmxt_out_relative" \
      --preproc_only
  fi
}

RunSTIReconstructionOnHost() {
  # A1: host MATLAB after container preprocessing
  if [[ "${QSM_BACKEND:-qsmxt}" != "sti" ]]; then
    return 0
  fi

  local loc_chi="$dir_qsmxt_out/$fn_qsmxt_qsm_processed"
  if [[ -f "$loc_chi" ]]; then
    echo "found: $loc_chi - STI inversion skipped"
    return 0
  fi

  # Inputs produced by the STI-preproc container
  local dir_pre_anat="$dir_qsmxt_out/pre_qsm_inputs/anat"
  local loc_pre_mask="$dir_qsmxt_out/pre_qsm_inputs/qsm-brainmask.nii.gz"

  # Host-side STI wrapper (copy into this FGATIR workflow folder)
  local loc_wrapper="$dir_this_module/run_stisuite_qsm.m"

  # Host-side STI Suite install (set this in your job script)
  local dir_stisuite="${DIR_STISUITE:-}"

  # Host-side MATLAB command (usually comes from `module load ...`)
  local matlab_cmd="${MATLAB_CMD:-matlab}"

  [[ -d "$dir_pre_anat" ]] || { echo "Error: missing $dir_pre_anat (STI preproc didn't run)"; exit 1; }
  [[ -f "$loc_pre_mask" ]] || { echo "Error: missing $loc_pre_mask (STI preproc didn't run)"; exit 1; }
  [[ -f "$loc_wrapper" ]] || { echo "Error: missing $loc_wrapper (copy from STI pipeline repo)"; exit 1; }
  [[ -n "$dir_stisuite" ]] || { echo "Error: set DIR_STISUITE=/path/to/STISuite_V3.0"; exit 1; }

  echo "Running STI Suite on host MATLAB to produce: $loc_chi"
 "$matlab_cmd" -nodisplay -nosplash -nodesktop \
  -logfile "$dir_qsmxt_out/sti_matlab.log" \
  -r "addpath('${dir_this_module}'); run_stisuite_qsm('${dir_pre_anat}','${loc_pre_mask}','${dir_qsmxt_out}', getenv('DIR_STISUITE')); exit"
}


AlignWithFGATIRAndClampValues() {
  echo "Align with FGATIR"
  cd "$dir_this_module"
  echo "$dir_this_module"
  source ./env/bin/activate
  mkdir -p "$dir_aligned_qsm_out"
  which python
  loc_dcm2niix="${loc_dcm2niix:-$(command -v dcm2niix || true)}"
  if [[ -z "$loc_dcm2niix" ]]; then
      echo "Error: dcm2niix path not set or found. Please install dcm2niix and ensure it is in PATH."
      exit 1
  fi
  python -m main --dir_input_dicoms "$dir_dicoms_raw" --dir_input_qsmxt "$dir_qsmxt_out" --qsm_filename "$fn_qsmxt_qsm_processed" --output_dir "$dir_aligned_qsm_out" --dcm2niix "$loc_dcm2niix"
  echo "Alignment complete"
}


# Parse inputs and create working directory
ParseInputs "$@"

# Processing runs locally; input paths need not be shared with compute nodes.

###############################################################
# SLURM wrapper disabled
#
# Processing currently runs directly on the host because
# SLURM increased processing time during pipeline testing.
###############################################################

echo "Running directly on host: $(hostname)"

CreateWorkingDir
trap CleanupWorkingDir EXIT INT TERM

# GA Backend selection.
# - qsmxt: full QSMxT route
# - sti:    STI route (container preprocessing + host MATLAB inversion)
QSM_BACKEND="${QSM_BACKEND:-qsmxt}"
case "$QSM_BACKEND" in
  qsmxt|sti)
    ;;
  *)
    echo "Error: QSM_BACKEND must be 'qsmxt' or 'sti' (got: $QSM_BACKEND)"
    exit 1
    ;;
esac
export QSM_BACKEND
echo "QSM_BACKEND=$QSM_BACKEND"

# Set paths
source "$dir_this_module/paths.sh"
SetPaths "$dir_working"
case "${QSM_RESUME:-0}" in
  0) ClearStage2WorkingState ;;
  1)
    [[ "$QSM_BACKEND" == qsmxt && -n "${QSM_RUN_DIR:-}" && "$dir_working" == "$QSM_RUN_DIR/stage2" && -f "$dir_runtime_tmp/.qsm-workflow-path" ]] || { echo "ERROR: resume requires a retained QSMxT run and workflow pointer" >&2; exit 1; }
    echo "Resume: preserving Stage 2 inputs, outputs, and workflow cache"
    ;;
  *) echo "ERROR: invalid internal resume setting" >&2; exit 1 ;;
esac

qsm_resume_args=()
if [[ "${QSM_RESUME:-0}" == 1 ]]; then
  pointer="$dir_runtime_tmp/.qsm-workflow-path"
  [[ ! -L "$pointer" ]] || { echo "ERROR: workflow pointer is a symbolic link" >&2; exit 1; }
  workflow_path=$(cat "$pointer")
  [[ "$workflow_path" =~ ^/working/tmp/tmpdir-[A-Za-z0-9]+$ ]] || { echo "ERROR: invalid saved workflow path" >&2; exit 1; }
  workflow_host="$dir_runtime_tmp/${workflow_path##*/}"
  [[ ! -L "$workflow_host" && -d "$workflow_host/bids" && -f "$workflow_host/.qsm-preparation-complete" ]] || { echo "ERROR: prepared workflow missing; automatic resume refused" >&2; exit 1; }
  [[ "$(realpath -e "$workflow_host")" == "$(realpath -e "$dir_runtime_tmp")/${workflow_path##*/}" ]] || { echo "ERROR: workflow resolves outside the expected location" >&2; exit 1; }
  qsm_resume_args=(--resume-workflow "$workflow_path")
  echo "Validated retained workflow: $workflow_path"
fi

# Disable --cleanenv only for STI (needed if you ever run MATLAB inside the container).
if [[ "$qsm_only" == "true" ]]; then

  if [[ "$QSM_BACKEND" != "qsmxt" ]]; then
    echo "Error: --qsm-only currently supports only the QSMxT backend."
    exit 1
  fi

  RunQSMOnlyPipeline

  # QSM-only mode stops after native-space QSM reconstruction.
  # No T1 processing or FGATIR registration.
  loc_native_qsm="$dir_qsmxt_out/$fn_qsmxt_qsm_processed"

  if [[ ! -f "$loc_native_qsm" ]]; then
    echo "Error: expected native QSM output not found:"
    echo "  $loc_native_qsm"
    echo "Contents of QSMxT output:"
    ls -la "$dir_qsmxt_out" || true
    exit 1
  fi

  mkdir -p "$(dirname "$loc_final_qsm")"

  if [[ "$loc_native_qsm" == *.nii.gz && "$loc_final_qsm" == *.nii ]]; then
    gunzip -c "$loc_native_qsm" > "$loc_final_qsm"
  elif [[ "$loc_native_qsm" == *.nii && "$loc_final_qsm" == *.nii.gz ]]; then
    gzip -c "$loc_native_qsm" > "$loc_final_qsm"
  else
    cp "$loc_native_qsm" "$loc_final_qsm"
  fi

  echo "QSM-only reconstruction complete."
  echo "Native-space QSM saved to: $loc_final_qsm"
  exit 0
fi

# Existing full pipeline
if [[ "$QSM_BACKEND" == "qsmxt" ]]; then
  RunQSMXTPipeline
elif [[ "$QSM_BACKEND" == "sti" ]]; then
  RunSTIContainerPreprocessing
  RunSTIReconstructionOnHost
fi

# CRITICAL STEP
AlignWithFGATIRAndClampValues

# Save unwrapped phase output from STI stage (entire folder with all echoes) to final output directory for inspection
dir_unwrap_src="$dir_qsmxt_out/unwrapped_phase"
dir_unwrap_dst="$(dirname "$loc_final_qsm")/unwrapped_phase"
if [[ -d "$dir_unwrap_src" ]]; then
  mkdir -p "$(dirname "$dir_unwrap_dst")"
  cp -rf "$dir_unwrap_src" "$dir_unwrap_dst"
  echo "Copied unwrapped phase directory to: $dir_unwrap_dst"
else
  echo "Warning: unwrapped phase directory not found at $dir_unwrap_src"
fi
# Save wrapped phase, mag, mask input 
dir_wrap_src="$dir_qsmxt_out/raw_phase"
dir_wrap_dst="$(dirname "$loc_final_qsm")/raw_phase"
if [[ -d "$dir_wrap_src" ]]; then
  mkdir -p "$(dirname "$dir_wrap_dst")"
  cp -rf "$dir_wrap_src" "$dir_wrap_dst"
  echo "Copied raw phase directory to: $dir_wrap_dst"
else
  echo "Warning: raw phase directory not found at $dir_wrap_src"
fi

# Save the final result
loc_source_qsm="$dir_aligned_qsm_out/qsm-post-processed.nii"
loc_source_qsm_gz="$dir_aligned_qsm_out/qsm-post-processed.nii.gz"
echo "Normalizing QSM for DICOM export..."

#GA debug
# loc_norm_qsm="$dir_aligned_qsm_out/qsm-normalized.nii"
#GA debug

if [[ -f "$loc_source_qsm" ]]; then
  :
elif [[ -f "$loc_source_qsm_gz" ]]; then
  echo "Found gzipped output ($loc_source_qsm_gz), decompressing."
  gunzip -c "$loc_source_qsm_gz" > "$loc_source_qsm"
else
  echo "Error: Expected output file not found in $dir_aligned_qsm_out."
  echo "Contents:"; ls -la "$dir_aligned_qsm_out" || true
  exit 1
fi

: '
GA debug
echo "Normalizing QSM for DICOM export..."
python <<EOF
import SimpleITK as sitk
import numpy as np

in_path = "$loc_source_qsm"
out_path = "$loc_norm_qsm"

im = sitk.ReadImage(in_path)
arr = sitk.GetArrayFromImage(im).astype(np.float32)

# Keep the full image size; only rescale nonzero voxels
mask = arr != 0
vals = arr[mask]

if vals.size == 0:
    raise RuntimeError("No nonzero voxels found in QSM image.")

low, high = np.percentile(vals, [2, 98])
if not np.isfinite(low) or not np.isfinite(high) or high <= low:
    raise RuntimeError(f"Bad window: low={low}, high={high}")

u = (arr - low) / (high - low)
u = np.clip(u, 0.0, 1.0)

# Smoothstep gives a softer grayscale than hard linear scaling.
u = u * u * (3.0 - 2.0 * u)

out_arr = np.zeros_like(arr, dtype=np.float32)
out_arr[mask] = 500.0 + u[mask] * 3000.0

out = sitk.GetImageFromArray(np.round(out_arr).astype(np.uint16))
out.CopyInformation(im)
sitk.WriteImage(out, "$loc_norm_qsm")
EOF

# Use the normalized file for downstream DICOM generation
loc_source_qsm="$loc_norm_qsm"
#GA debug
'

mkdir -p "$(dirname "$loc_final_qsm")"
if [[ "$loc_final_qsm" == *.nii.gz ]]; then
  gzip -c "$loc_source_qsm" > "$loc_final_qsm"
else
  cp "$loc_source_qsm" "$loc_final_qsm"
fi

if [[ ! -f "$loc_final_qsm" ]]; then
  echo "Error: QSM final file write failed: $loc_final_qsm"
  ls -la "$(dirname "$loc_final_qsm")"
  exit 1
fi

echo "Final QSM saved to: $loc_final_qsm"
cp -f "$dir_aligned_qsm_out/debug_qsm_read.nii.gz" "$(dirname "$loc_final_qsm")/" 2>/dev/null || true
ls -la "$(dirname "$loc_final_qsm")"

# Save intermediate QSM files for debugging 
#dir_debug="$(dirname "$loc_final_qsm")/intermediate"
#mkdir -p "$dir_debug"
#
#cp -f "$dir_qsmxt_out/chi_iLSQR.nii.gz" "$dir_debug/" 2>/dev/null || true
#cp -f "$dir_aligned_qsm_out/qsm-post-processed.nii" "$dir_debug/" 2>/dev/null || true
#cp -f "$dir_aligned_qsm_out/debug_qsm_read.nii.gz" "$dir_debug/" 2>/dev/null || true
#cp -f "$dir_aligned_qsm_out/debug_qsm_clamped.nii.gz" "$dir_debug/" 2>/dev/null || true
#
#echo "Saved intermediate files to: $dir_debug"
