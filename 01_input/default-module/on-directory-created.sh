#!/bin/bash
# Executed automatically once a dicom directory is created. See main.sh
# This can be called directly, if desired, like so:
# input/on-directory-created <directory-of-unsorted-dicoms-from-one-patient-scan-session>

set -e

# Search parameters. You can change these as needed to match your sequence names
# Note that these are not case sensitive.
# There is no checking for multiple matching paths so make these specific
# and only push data you want processed. Note that if paths exactly matching
# qsm / fgatir / t1 are found, these are used preferentially
qsm_name_should_match="*QSM*"
fgatir_name_should_match="*FGATIR*"
t1_name_should_match="*T1*"
t1_fallback_name_should_match="*SPGR*"

# Set Paths
dir_of_this_script=$(realpath $(dirname "$BASH_SOURCE[0]"))
dir_created=$(realpath "$1")
loc_log="$dir_created/log.txt"

# Main per-run pipeline log
pipeline_root=$(realpath "$dir_of_this_script/../..")
command -v flock >/dev/null 2>&1 || { echo "ERROR: flock is required for single-run protection" >&2; exit 1; }
exec 9>"/var/tmp/qsm-pipeline-${USER}.lock"
flock -n 9 || { echo "ERROR: another pipeline run for this user is active on this host; log unchanged" >&2; exit 1; }
export QSM_PIPELINE_LOG="$pipeline_root/pipeline.log"
# Start each patient run with a fresh log
: > "$QSM_PIPELINE_LOG"
# Redirect all subsequent stdout and stderr to the pipeline log
exec >> "$QSM_PIPELINE_LOG" 2>&1
echo "Input data directory: $dir_created"
#dir_organised_dicoms=$(mktemp -d) # this can be changed but must NOT be inside of the folder that is monitored for new dicoms
run_storage_root="${QSM_WORK_ROOT:-${TMPDIR:-/tmp}/qsm-pipeline-work}"
mkdir -p "$run_storage_root"
export QSM_RUN_DIR
QSM_RUN_DIR=$(mktemp -d "$run_storage_root/qsm-run.XXXXXX")
QSM_RUN_DIR=$(realpath -e "$QSM_RUN_DIR")
printf "%s\n" "$QSM_RUN_DIR" > "$QSM_RUN_DIR/.qsm-pipeline-run"
printf "%s\n" "$(hostname)" > "$QSM_RUN_DIR/.qsm-pipeline-host"
printf "%s\n" "$(id -u)" > "$QSM_RUN_DIR/.qsm-pipeline-uid"
# Hold a per-run lock throughout processing, including child processes.
exec 8>"$QSM_RUN_DIR/.qsm-pipeline-active.lock"
flock -n 8 || { echo "ERROR: could not acquire run lock" >&2; exit 1; }
dir_organised_dicoms="$QSM_RUN_DIR/organized"
mkdir -p "$dir_organised_dicoms"
echo "Run host: $(hostname)"
echo "Run working root: $QSM_RUN_DIR"
echo "Organized DICOM directory: $dir_organised_dicoms"

dir_fgatir="$dir_organised_dicoms/fgatir/" # Do not change
dir_qsm="$dir_organised_dicoms/qsm/" # Do not change
dir_t1="$dir_organised_dicoms/t1/" # Do not change

scanner_vendor="unknown"
merge_qsm_dirs="false"

# Functions
CheckInputArguments() {
    if [ "$#" -ne 1 ] || [[ "$1" == "-h" || "$1" == "--help" ]]; then
        echo "Usage: $0 <directory-containing-unsorted-dicoms-from-one-scan-session>"
        echo "Organises dicoms into a temp directory and calls the input-callback script to process them."
        echo "Errors are written to a log file in the provided dicom directory"
        exit 0
    fi

    # Check input dir exists
    if [ ! -d "$dir_created" ]; then
        # Bad input dir
        # Move the log location before trying to use it
        loc_log=$(realpath $(dirname "$BASH_SOURCE[0]"))/log.txt
        LogError "Provided path $dir_created does not exist or is not a directory but was provided to on-directory-created.sh"
    fi
}

Log(){
    local msg="on-directory-created.sh: $1"
    echo "$msg" # in case this script is called manually and wanting a printout in the console
    echo "$msg" >> "$loc_log"
}

LogError(){
    Log "$1"
    exit 1
}

CheckDirFound() {
    # Check if the parameter is blank or not a directory
    if [ -z "${1:-}" ] || [ ! -d "$1" ]; then

        if [[ "$2" == "QSM" ]]; then
            LogError "Error: No QSM scans found. Processing cannot continue."
        else
            LogError "Error: directory for $2 could not be found. Provided: $1"
        fi

        exit 1
    fi
}

DeleteFilesOnly() {
    local dir_remove_from="$1"
    if [ -z "${dir_remove_from:-}" ]; then
        # oops. Avoid a terrible rm call
        echo "Error: directory provided is empty or not set. Check code."
        exit 1
    fi
    rm -f "$dir_remove_from"/*

}

# Portable STI input tools; QSMxT retains its existing route.
SelectSTIInputImage() {
    source "$pipeline_root/qsm-container-config.sh"
    case "${QSM_BACKEND:-qsmxt}" in
        sti) sti_input_image="${STI_CONTAINER:?STI_CONTAINER is not configured}" ;;
        qsmxt) sti_input_image="${QSMXT_CONTAINER:?QSMXT_CONTAINER is not configured}" ;;
        *) LogError "QSM_BACKEND must be qsmxt or sti" ;;
    esac
    [[ -f "$sti_input_image" ]] || LogError "STI container missing: $sti_input_image"
}

GetScannerVendor() {
    if [[ "${QSM_BACKEND:-qsmxt}" == sti || "${QSM_BACKEND:-qsmxt}" == qsmxt ]]; then
        SelectSTIInputImage
        local vendor_code vendor_value
        vendor_code='import pathlib,sys,pydicom
for p in sorted(pathlib.Path("/source").rglob("*")):
    if not p.is_file(): continue
    try:
        ds=pydicom.dcmread(str(p),stop_before_pixels=True)
        value=str(getattr(ds,"Manufacturer", "")).strip().lower()
    except Exception:
        continue
    if value:
        print(value)
        sys.exit(0)
raise SystemExit("No readable DICOM Manufacturer found")'
        vendor_value=$(apptainer exec --cleanenv --no-home --bind "$1:/source:ro" "$sti_input_image" /opt/env/bin/python -c "$vendor_code") || LogError "STI vendor detection failed"
        scanner_vendor="$vendor_value"
        merge_qsm_dirs=false
        if [[ "$scanner_vendor" == *siemens* ]]; then merge_qsm_dirs=true; fi
        Log "Scanner vendor detected inside STI container: $scanner_vendor"
        return 0
    fi
    local search_dir="$1"
    local first_dicom
    local vendor_value

    Log "Detecting scanner vendor from DICOM header..."

    first_dicom=$(find "$search_dir" -type f 2>/dev/null | head -n 1)
    if [ -z "${first_dicom:-}" ]; then
        Log "Warning: could not find any DICOM file to inspect for vendor"
        scanner_vendor="unknown"
        return
    fi

    if command -v dcmdump >/dev/null 2>&1; then
        vendor_value=$(dcmdump +P 0008,0070 "$first_dicom" 2>/dev/null | head -n 1 | sed -E 's/.*\[(.*)\].*/\1/' || true)
    else
        Log "Warning: dcmdump not available; cannot read manufacturer tag"
        scanner_vendor="unknown"
        return
    fi

    vendor_value=$(echo "$vendor_value" | tr '[:upper:]' '[:lower:]' | xargs)
    if [ -z "${vendor_value:-}" ]; then
        vendor_value="unknown"
    fi

    scanner_vendor="$vendor_value"
    Log "Scanner vendor detected from 0008,0070: $scanner_vendor"

    if [[ "$scanner_vendor" == *siemens* ]]; then
        merge_qsm_dirs="true"
    else
        merge_qsm_dirs="false"
    fi
}

CheckDataFormat() {
    if [[ "${QSM_BACKEND:-qsmxt}" == sti || "${QSM_BACKEND:-qsmxt}" == qsmxt ]]; then
        SelectSTIInputImage
        [[ -n "${QSM_RUN_DIR:-}" && -d "$QSM_RUN_DIR" ]] || LogError "Format check requires an existing QSM_RUN_DIR"
        local format_dir has_real_imag
        mkdir -p "$QSM_RUN_DIR/format-check"
        format_dir=$(mktemp -d "$QSM_RUN_DIR/format-check/check.XXXXXX") || return 1
        Log "Checking format inside STI container; conversion log: $format_dir/dcm2niix.log"
        apptainer exec --cleanenv --no-home --bind "$1:/source:ro" --bind "$format_dir:/converted:rw" "$sti_input_image" /opt/env/bin/dcm2niix -b n -z n -f "%s" -o /converted /source > "$format_dir/dcm2niix.log" 2>&1 || LogError "STI format conversion failed; inspect $format_dir/dcm2niix.log"
        find "$format_dir" -maxdepth 1 -type f -name "*.nii" -print -quit | grep -q . || LogError "STI format check produced no NIfTI files"
        has_real_imag=$(find "$format_dir" -maxdepth 1 -type f -name "*.nii" \( -iname "*real*" -o -iname "*imaginary*" \) | wc -l)
        data_format=standard
        if [[ "$has_real_imag" -gt 0 ]]; then data_format=realimag; fi
        Log "STI data format: $data_format; temporary conversion retained: $format_dir"
        return 0
    fi
    # Check if dcm2niix produces real/imaginary files to determine data format
    local dir_to_check="$1"
    if [[ -z "${QSM_RUN_DIR:-}" || ! -d "$QSM_RUN_DIR" ]]; then
        LogError "Format check requires an existing QSM_RUN_DIR"
    fi
    local format_tmp_root="$QSM_RUN_DIR/format-check"
    mkdir -p "$format_tmp_root"
    local temp_dir
    temp_dir=$(mktemp -d "$format_tmp_root/check.XXXXXX")

    Log "Checking for real/imaginary format using dcm2niix on: $dir_to_check"

    # Check if dcm2niix is available
    if ! command -v "$dir_of_this_script/dcm2niix" >/dev/null 2>&1; then
        Log "Warning: dcm2niix not available to check for real/imaginary format"
        rm -rf "$temp_dir"
        data_format="unknown"
        return
    fi

    # Run dcm2niix on the directory to see what it produces
    cd "$temp_dir"
    "$dir_of_this_script/dcm2niix" -f "%s" "$dir_to_check" >/dev/null 2>&1

    # Check if any files with "real" or "imaginary" in the name were created
    # dcm2niix creates files in the source directory, not the current directory
    local has_real_imag=$(find "$dir_to_check" -name "*real*" -o -name "*imaginary*" 2>/dev/null | wc -l)
    Log "Found $has_real_imag real/imaginary files"

    # Clean up temp directory
    rm -rf "$temp_dir"

    if [ "$has_real_imag" -gt 0 ]; then
        Log "Detected real/imaginary format - using real/imag processing"
        data_format="realimag"
    else
        Log "Using standard processing format"
        data_format="standard"
    fi
}

OrganiseDicoms() {
    if [[ "$scanner_vendor" == "ge medical systems" || "$scanner_vendor" == "ge healthcare" ]]; then
        Log "GE scanner: selecting latest matching series and copying only selected folders"
        source "$pipeline_root/qsm-container-config.sh"
        local ge_image
        case "${QSM_BACKEND:-qsmxt}" in
            qsmxt) ge_image="$QSMXT_CONTAINER" ;;
            sti) ge_image="$STI_CONTAINER" ;;
            *) LogError "QSM_BACKEND must be qsmxt or sti" ;;
        esac
        local ge_helper="$dir_of_this_script/helpers/ge_select_and_copy.py"
        [ -f "$ge_image" ] || LogError "GE container missing: $ge_image"
        [ -f "$ge_helper" ] || LogError "GE helper missing: $ge_helper"
        apptainer exec --cleanenv --bind "$dir_created:$dir_created:ro" --bind "$dir_of_this_script/helpers:/helpers:ro" --bind "$dir_organised_dicoms:$dir_organised_dicoms:rw" "$ge_image" /opt/env/bin/python /helpers/ge_select_and_copy.py "$dir_created" --copy "$dir_organised_dicoms" || LogError "GE selection/copy failed; stopping processing"
        Log "GE selection manifest: $dir_organised_dicoms/ge_selection_manifest.json"
        return 0
    fi
    cp -r "$dir_created" "$dir_organised_dicoms"
    ls "$dir_organised_dicoms"
    if [[ "${QSM_BACKEND:-qsmxt}" == sti || "${QSM_BACKEND:-qsmxt}" == qsmxt ]]; then
        SelectSTIInputImage
        apptainer exec --cleanenv --no-home --bind "$dir_organised_dicoms:/organized:rw" "$sti_input_image" /opt/env/bin/dcm2niix -r y -f "renamed/%s_%d/%4r_%o.dcm" /organized || LogError "STI DICOM organization failed"
    else
    "$dir_of_this_script/dcm2niix" -r y -f "renamed/%s_%d/%4r_%o.dcm" "$dir_organised_dicoms"
    fi
    # remove non-renamed files
    # move what's in renamed up one dir
    mv "$dir_organised_dicoms/renamed/"* $dir_organised_dicoms/
    rmdir "$dir_organised_dicoms/renamed/"
}


FindAndRenameSequenceDir() {
    # Searches for the dicoms with the exact name we want, or uses the search path for a best guess
    local dir_destination="$1"
    local description="$2"
    local search_pattern="$3"

    if [ -d "$dir_destination" ]; then
        # Found an exact match. Use preferentially
        Log "Found $description directory with exact match: $dir_destination"
    else
        local dir_best_guess=$(find "$dir_organised_dicoms" -type d -iname "$search_pattern" 2>/dev/null | sort | tail -n 1)
        CheckDirFound "$dir_best_guess" "$description"
        Log "Best Guess at $description directory: $dir_best_guess"
        mv "$dir_best_guess" "$dir_destination"
    fi
}
FindAndRenameOptionalSequenceDir() {
    # Searches for an optional sequence.
    # Returns 0 if found and 1 if not found, without stopping the pipeline.
    local dir_destination="$1"
    local description="$2"
    local search_pattern="$3"

    if [ -d "$dir_destination" ]; then
        Log "Found $description directory with exact match: $dir_destination"
        return 0
    fi

    local dir_best_guess
    dir_best_guess=$(find "$dir_organised_dicoms" -type d -iname "$search_pattern" 2>/dev/null | sort | tail -n 1)

    if [ -n "$dir_best_guess" ] && [ -d "$dir_best_guess" ]; then
        Log "Best Guess at $description directory: $dir_best_guess"
        mv "$dir_best_guess" "$dir_destination"
        return 0
    fi

    Log "$description scan not found."
    return 1
}
FindAndRenameT1Dir() {
    # Prefer an exact t1/ directory if one already exists.
    if [ -d "$dir_t1" ]; then
        Log "Found T1-MPRAGE directory with exact match: $dir_t1"
        return
    fi

    # First preference: normal T1 naming.
    local dir_best_guess
    dir_best_guess=$(find "$dir_organised_dicoms" -type d -iname "$t1_name_should_match" 2>/dev/null | tail -n 1)

    if [ -n "$dir_best_guess" ] && [ -d "$dir_best_guess" ]; then
        Log "Best Guess at T1-MPRAGE directory: $dir_best_guess"
        mv "$dir_best_guess" "$dir_t1"
        return
    fi

    # Fallback: ADNI anatomical scan.
    dir_best_guess=$(find "$dir_organised_dicoms" -type d -iname "$t1_fallback_name_should_match" 2>/dev/null | tail -n 1)

    if [ -n "$dir_best_guess" ] && [ -d "$dir_best_guess" ]; then
        Log "No T1-named series found. Using ADNI scan as T1: $dir_best_guess"
        mv "$dir_best_guess" "$dir_t1"
        return
    fi

    Log "Neither a T1 nor ADNI anatomical directory could be found."
    return 1
}

FindAndMergeSequenceDirs() {
    # QSM Siemens exports often split one acquisition into magnitude and phase
    # series. Keep all matching converted series together for QSMxT.
    local dir_destination="$1"
    local description="$2"
    local search_pattern="$3"
    local source_basename
    source_basename=$(basename "$dir_created")

    if [ -d "$dir_destination" ]; then
        Log "Found $description directory with exact match: $dir_destination"
        return
    fi

    mapfile -t dirs_best_guess < <(find "$dir_organised_dicoms" -type d -iname "$search_pattern" ! -path "$dir_organised_dicoms/$source_basename/*" 2>/dev/null | sort)

    if [ "${#dirs_best_guess[@]}" -eq 0 ]; then
        CheckDirFound "" "$description"
    fi

    Log "Best Guess at $description directories: ${dirs_best_guess[*]}"
    mkdir -p "$dir_destination"

    local dir_best_guess
    for dir_best_guess in "${dirs_best_guess[@]}"; do
        find "$dir_best_guess" -mindepth 1 -maxdepth 1 -exec mv -t "$dir_destination" {} +
        rmdir "$dir_best_guess" 2>/dev/null || true
    done
}


# Check the input arguments
CheckInputArguments "$@"

# Detect manufacturer before choosing the organization path
GetScannerVendor "$dir_created"

# Organise the dicoms
OrganiseDicoms

# Find and rename the sequence directories
if [ "$merge_qsm_dirs" = "true" ]; then
    Log "Siemens vendor detected; merging QSM series directories"
    FindAndMergeSequenceDirs "$dir_qsm" "QSM" "$qsm_name_should_match"
else
    Log "Non-Siemens vendor detected; using single QSM directory rename path"
    FindAndRenameSequenceDir "$dir_qsm" "QSM" "$qsm_name_should_match"
fi

if FindAndRenameOptionalSequenceDir "$dir_fgatir" "FGATIR" "$fgatir_name_should_match"; then
    fgatir_found=true
else
    fgatir_found=false
fi

if FindAndRenameT1Dir; then
    t1_found=true
else
    t1_found=false
fi

if [[ "$t1_found" == "true" && "$fgatir_found" == "true" ]]; then
    # Normal full pipeline
    processing_mode="full"
    Log "T1 and FGATIR scans found. Continuing with full QSM processing."

elif [[ "$t1_found" == "true" && "$fgatir_found" == "false" ]]; then
    # No FGATIR: use T1 for both anatomical roles.
    processing_mode="full"
    Log "FGATIR scan not found."
    Log "Using T1 as the anatomical reference in place of FGATIR."

    cp -a "$dir_t1" "$dir_fgatir"

elif [[ "$t1_found" == "false" && "$fgatir_found" == "true" ]]; then
    # No T1: use FGATIR for both anatomical roles.
    processing_mode="full"
    Log "T1 scan not found."
    Log "Using FGATIR as the anatomical image in place of T1."

    cp -a "$dir_fgatir" "$dir_t1"

else
    # QSM exists, but neither anatomical scan exists.
    processing_mode="qsm-only"
    Log "T1 scan not found."
    Log "FGATIR scan not found."
    Log "No anatomical scan is available. Continuing with QSM-only processing."
fi

# Check if real/imaginary data format
Log "Detecting data format..."
CheckDataFormat "$dir_qsm"
Log "Data format detected: $data_format"

# # kill the directory monitoring process
Log "Killing directory monitoring process..."
cd /tmp
bash "$dir_of_this_script/../../01_input/default-module/kill-directory-monitoring.sh"

# Run the input-callback script with the data format
Log "Calling input-callback..."
cd /tmp
bash "$dir_of_this_script/../../input-callback.sh" \
    "$dir_organised_dicoms" \
    "$data_format" \
    "$processing_mode"