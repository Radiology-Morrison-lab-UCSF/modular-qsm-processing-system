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
rm -rf "$dir_processed_qsm"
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
trap 'echo "Cleaning up organized dicoms directory: $dir_sorted_dicoms" && [[ -d "$dir_sorted_dicoms" ]] && rm -rf "$dir_sorted_dicoms"' EXIT INT TERM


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
results_dir="/data/morrison/wip/ghoncheh/1-QSM-Pipeline-Project/Test_QSM_2/$(date +%Y%m%d_%H%M%S)"
mkdir -p "$results_dir"

# Save Stage 2/3 results to the permanent results directory.
if [ -d "$dir_processed_qsm" ]; then
    cp -r "$dir_processed_qsm" "$results_dir/"

    if [[ "$processing_mode" == "qsm-only" ]]; then
        echo "Saved native-space QSM results to: $results_dir/processed-qsm"
    else
        echo "Saved processed QSM and DICOM results to: $results_dir/processed-qsm"
    fi
else
    echo "ERROR: processed QSM directory not found: $dir_processed_qsm"
    exit 1
fi

echo "Results saved to: $results_dir"

echo "Done"

# Save the complete per-run pipeline log with the permanent results
if [ -n "${QSM_PIPELINE_LOG:-}" ] && [ -f "$QSM_PIPELINE_LOG" ]; then
    cp "$QSM_PIPELINE_LOG" "$results_dir/pipeline.log"
    echo "Saved pipeline log to: $results_dir/pipeline.log"
fi