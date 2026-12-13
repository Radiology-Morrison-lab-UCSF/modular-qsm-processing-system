#!/bin/bash
set -e

# Executed when 01_input completes to run all other stages of the pipeline
# Call as:
# ./input-callback.sh /full/path/to/sorted-dicoms
# This path should have these directories:
#       fgatir/ <all fgatir dicom files>
#       qsm/ <all qsm dicom files>
#       t1/ <all t1 dicom files>

# Get the path to the sorted dicoms and data format
dir_sorted_dicoms=$(realpath "$1")
data_format="$2"
processing_mode="${3:-full}"
dir_raw_qsm="$dir_sorted_dicoms"/qsm/
dir_raw_fgatir="$dir_sorted_dicoms"/fgatir/
dir_raw_t1="$dir_sorted_dicoms"/t1/

# Start overall timing
overall_start_time=$(date +%s)
echo "=== Pipeline started at $(date) ==="
echo "Processing mode: $processing_mode"

# Create a persistent directory under sorted dicoms to store Stage 2 processed QSM
# This avoids ephemeral /tmp cleanup race conditions.
dir_processed_qsm="$dir_sorted_dicoms"/processed-qsm
case "${QSM_RESUME:-0}" in
    0) rm -rf "$dir_processed_qsm" ;;
    1) echo "Resume requested: preserving existing processed QSM outputs" ;;
    *) echo "ERROR: QSM_RESUME must be 0 or 1" >&2; exit 1 ;;
esac
mkdir -p "$dir_processed_qsm"
loc_processed_qsm="$dir_processed_qsm"/final_qsm.nii.gz
dir_processed_qsm_dicoms="$dir_processed_qsm"/dicoms
rescaled_dir="${dir_processed_qsm_dicoms}-rescaled"


# Set the data format (realimag or standard)
if [ -z "$data_format" ]; then
    echo "Warning: No data format provided, defaulting to standard processing"
    data_format="standard"
else
    echo "Real/Imaginary Data format detected: $data_format"
fi

# Clean up temp files when we exit or are interrupted
# Keep processed-qsm directory until pipeline finishes. Clean only sorted dicoms when done.
results_save_complete=false

ReportRetainedWorkingData() {
    local status=$?
    trap - EXIT
    set +e
    if [[ "$status" == 0 && "${results_save_complete:-false}" != true ]]; then
        status=1
        echo "ERROR: callback ended before verified result saving completed"
    fi
    echo "Callback exit status: $status"
    if [[ "$status" != 0 || "${results_save_complete:-false}" != true ]]; then
        echo "Working data retained at: ${QSM_RUN_DIR:-$dir_sorted_dicoms}"
        return "$status"
    fi
    # TEMPORARY: retain successful runs for registration debugging.
    echo "Debug mode: successful-run cleanup disabled"
    echo "Working data retained at: ${QSM_RUN_DIR:-$dir_sorted_dicoms}"
    if [[ -n "${QSM_PIPELINE_LOG:-}" && -f "$QSM_PIPELINE_LOG" ]]; then
        cp "$QSM_PIPELINE_LOG" "$results_dir/pipeline.log" || return 1
        cmp -s "$QSM_PIPELINE_LOG" "$results_dir/pipeline.log" || return 1
    fi
    return 0

    local root saved helper
    root=$(realpath -e "${QSM_RUN_DIR:-}" 2>/dev/null)
    saved=$(realpath -e "${results_dir:-}" 2>/dev/null)
    helper="$(dirname "${BASH_SOURCE[0]}")/01_input/default-module/helpers/validate_run_cleanup.py"
    if [[ -z "$root" || -z "$saved" || "$dir_sorted_dicoms" != "$root/organized" || "$saved" == "$root" || "$saved" == "$root/"* || ! -f "$helper" || ! -f "${QSM_PIPELINE_LOG:-}" ]]; then
        echo "ERROR: cleanup prerequisites not met; working data retained"
        return 1
    fi
    echo "Results verified; requesting guarded cleanup of: $root"
    if ! cp "$QSM_PIPELINE_LOG" "$saved/pipeline.log" || ! cmp -s "$QSM_PIPELINE_LOG" "$saved/pipeline.log"; then
        echo "ERROR: pre-cleanup log saving failed; working data retained"
        return 1
    fi
    if ! python "$helper" "$QSM_RUN_DIR" --delete; then
        echo "ERROR: cleanup failed or was refused; inspect retained working data"
        cp "$QSM_PIPELINE_LOG" "$saved/pipeline.log"
        return 1
    fi
    echo "Successful run cleanup completed"
    cp "$QSM_PIPELINE_LOG" "$saved/pipeline.log" || return 1
    cmp -s "$QSM_PIPELINE_LOG" "$saved/pipeline.log" || return 1
    return 0
}
trap 'ReportRetainedWorkingData; exit $?' EXIT
trap "exit 129" HUP
trap "exit 130" INT
trap "exit 143" TERM


# Run the 02_processing stage depending on the data format (realimag or standard)
# <directory-of-unprocessed-qsm-dicoms> <dir-t1-dicoms> <dir-fgatir-dicoms> <full-path-to-save-the-final-qsm-nifti-to> [full-path-a-working-dir (optional)] [is-realimag-format (optional)]
echo "Running Stage 2: QSM Processing"
stage2_start_time=$(date +%s)

if [[ "$processing_mode" == "qsm-only" ]]; then

    echo "Running QSM-only processing mode"

    if [[ "$data_format" == "realimag" ]]; then
        echo "Using real/imaginary QSM processing"
        bash "$(dirname "$BASH_SOURCE[0]")/02_processing/default-module/main.sh" \
            --qsm-only \
            "$dir_raw_qsm" \
            "$loc_processed_qsm" \
            "true"
    else
        echo "Using standard magnitude/phase QSM processing"
        bash "$(dirname "$BASH_SOURCE[0]")/02_processing/default-module/main.sh" \
            --qsm-only \
            "$dir_raw_qsm" \
            "$loc_processed_qsm" \
            "false"
    fi

else

    echo "Running full QSM processing mode"

    if [[ "$data_format" == "realimag" ]]; then
        echo "Using real/imaginary processing mode"
        bash "$(dirname "$BASH_SOURCE[0]")/02_processing/default-module/main.sh" \
            "$dir_raw_qsm" \
            "$dir_raw_t1" \
            "$dir_raw_fgatir" \
            "$loc_processed_qsm" \
            "" \
            "true"
    else
        echo "Using standard processing mode"
        bash "$(dirname "$BASH_SOURCE[0]")/02_processing/default-module/main.sh" \
            "$dir_raw_qsm" \
            "$dir_raw_t1" \
            "$dir_raw_fgatir" \
            "$loc_processed_qsm" \
            "" \
            "false"
    fi

fi

stage2_end_time=$(date +%s)
stage2_duration=$((stage2_end_time - stage2_start_time))
echo "Stage 2 completed in $stage2_duration seconds ($(date -d@$stage2_duration -u +%H:%M:%S))"

# Validate Stage 2 outputs
if [[ ! -f "$loc_processed_qsm" ]]; then
  echo "ERROR: Stage 2 processed QSM output not found: $loc_processed_qsm"
  echo "Stage 2 output directory contents:"
  ls -al "$(dirname "$loc_processed_qsm")" || true
  exit 1
fi

if [[ "$processing_mode" == "qsm-only" ]]; then

    echo "QSM-only mode: skipping Stage 3 DICOM generation."
    echo "Native-space QSM NIfTI will be saved as the final result."

else

    # Run the 03_dicom-generation stage
    echo "Running Stage 3: Dicom Generation"
    stage3_start_time=$(date +%s)

    bash "$(dirname "$BASH_SOURCE[0]")/03_dicom-generation/default-module/main.sh" \
        --processed-qsm "$loc_processed_qsm" \
        --fgatir-dicoms-dir "$dir_raw_fgatir" \
        --out-dir "$dir_processed_qsm_dicoms"

    stage3_end_time=$(date +%s)
    stage3_duration=$((stage3_end_time - stage3_start_time))
    echo "Stage 3 completed in $stage3_duration seconds ($(date -d@$stage3_duration -u +%H:%M:%S))"

fi

# Run the 04_output stage
echo "Running Stage 4: Sending Output to PACS"
# bash $(dirname "$BASH_SOURCE[0]")/04_output/main.sh \
#   "$rescaled_dir" \
#   "$dir_raw_qsm" \
#   "$dir_raw_fgatir"

# # Save results to permanent location before cleanup
# results_dir="/data/morrison/wip/eric/QSM-Project/ISMRM-Testing/PDa485-working/$(date +%Y%m%d_%H%M%S)"
results_root="/data/morrison/wip/ghoncheh/1-QSM-Pipeline-Project/QSM-Pipeline-Results"
mkdir -p "$results_root"
results_dir="$results_root/$(date +%Y%m%d_%H%M%S)"
mkdir "$results_dir"

# Save Stage 2/3 results to the permanent results directory.
if [ -d "$dir_processed_qsm" ]; then
    cp -r "$dir_processed_qsm" "$results_dir/"
    if ! diff -qr "$dir_processed_qsm" "$results_dir/processed-qsm"; then
        echo "ERROR: permanent result verification failed; working data retained"
        exit 1
    fi
    echo "Permanent processed-qsm results verified against working copy"

    if [[ "$processing_mode" == "qsm-only" ]]; then
        echo "Saved native-space QSM results to: $results_dir/processed-qsm"
    else
        echo "Saved processed QSM and DICOM results to: $results_dir/processed-qsm"
    fi
else
    echo "ERROR: processed QSM directory not found: $dir_processed_qsm"
    exit 1
fi

selection_manifest="$dir_sorted_dicoms/ge_selection_manifest.json"
if [[ -f "$selection_manifest" ]]; then
    cp "$selection_manifest" "$results_dir/ge_selection_manifest.json"
    cmp -s "$selection_manifest" "$results_dir/ge_selection_manifest.json" || { echo "ERROR: saved selection manifest verification failed; working data retained"; exit 1; }
    echo "Source-selection manifest saved and verified: $results_dir/ge_selection_manifest.json"
fi

echo "Results saved to: $results_dir"

echo "Done"

# Save the complete per-run pipeline log with the permanent results
if [ -n "${QSM_PIPELINE_LOG:-}" ] && [ -f "$QSM_PIPELINE_LOG" ]; then
    echo "Saving pipeline log to: $results_dir/pipeline.log"
    cp "$QSM_PIPELINE_LOG" "$results_dir/pipeline.log"
    cmp -s "$QSM_PIPELINE_LOG" "$results_dir/pipeline.log" || { echo "ERROR: saved pipeline log verification failed; working data retained"; exit 1; }
fi

# Reached only after result saving and verification finish successfully.
results_save_complete=true
