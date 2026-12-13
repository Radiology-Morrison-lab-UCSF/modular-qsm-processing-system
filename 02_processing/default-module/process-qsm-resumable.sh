#!/bin/bash

set -e


print_help() {
    cat << EOF
Usage: $0 [OPTIONS]

Options:
    --dicoms DIR        Directory containing DICOM files
    --out DIR           Directory for output files
    --tmp DIR           Temporary directory (default: /tmp/)
    --realimag_ge       Expect real / imaginary dicom pairs from a GE scanner
    --help              Show this help message

Directory Requirements:
    The --dicoms directory must contain two folders:
      - t1
      - qsm
    The qsm directory can contain sub-directories if desired, but this is not necessary.
EOF
}

ParseArgs() {
    realimag_ge=0
    qsm_only=0
    resume_workflow=""
    tmp=/tmp/

    while [[ "$#" -gt 0 ]]; do
        case $1 in
            --dicoms) dir_dicoms="$2"; shift ;;
            --out) dir_out="$2"; shift ;;
            --tmp) tmp="$2"; shift ;;
            --resume-workflow) resume_workflow="$2"; shift ;;
            --realimag_ge) realimag_ge=1 ;;
            --qsm_only) qsm_only=1 ;;
            --help) print_help; exit 0 ;;
            *) echo "Unknown parameter passed: $1"; print_help; exit 1 ;;
        esac
        shift
    done

    # Validate directories
    [ -d "$dir_dicoms" ] || { echo "Error: --dicoms must be a directory"; print_help; exit 1; }
    [ -e "$dir_out" ] && [ ! -d "$dir_out" ] && { echo "Error: $dir_out exists and is not a directory"; print_help; exit 1; }
    [ -d "$tmp" ] || { echo "Error: --tmp must be a directory. ${tmp} is not a directory"; print_help; exit 1; }

    # Check for required subdirectories in dicoms

    [ -d "$dir_dicoms/qsm" ] || { echo "Error: --dicoms must contain a qsm directory"; print_help; exit 1; }
}

ConvertT1Dicoms(){
    if [ -e "$loc_t1" ]; then
        echo "Found $loc_t1 - skipping dicom conversion"
    elif [ -f "$dir_dicoms/t1/t1.nii" ]; then
        echo "Found preconverted T1 at $dir_dicoms/t1/t1.nii — copying"
        cp "$dir_dicoms/t1/t1.nii" "$loc_t1"
    else
        [ -d "$dir_dicoms/t1" ] || { echo "Error: --dicoms must contain a t1 directory"; print_help; exit 1; }
        dcm2niix -o "$dir_anat" -f t1 "$dir_dicoms/t1"
    fi
}

ConvertQSMDicoms(){
    dcm2niix -o "$dir_anat" -f "qsm_%f_%p_%t_%s_e%e" "$dir_dicoms/qsm"

    if [[ "$realimag_ge" -eq 1 ]]; then
        echo "Running ConvertRealAndImaginaryToPhaseAndMag"
        ConvertRealAndImaginaryToPhaseAndMag
    fi
    echo "Running RenamePhaseMagNiftis"
    RenamePhaseMagNiftis
}

RenamePhaseMagNiftis(){
    local echoCount=$(find "$dir_anat" -maxdepth 1 -type f -name '*_e[0-9].nii' | wc -l)
    for i in $(seq 1 "$echoCount"); do
        mv $dir_anat/qsm_*_e${i}.nii $dir_anat/sub-${subj}_echo-${i}_part-mag_MEGRE.nii
        mv $dir_anat/qsm_*_e${i}.json $dir_anat/sub-${subj}_echo-${i}_part-mag_MEGRE.json

        mv $dir_anat/qsm_*_e${i}_ph.nii $dir_anat/sub-${subj}_echo-${i}_part-phase_MEGRE.nii
        mv $dir_anat/qsm_*_e${i}_ph.json $dir_anat/sub-${subj}_echo-${i}_part-phase_MEGRE.json
    done
}

ConvertRealAndImaginaryToPhaseAndMag(){
    wd=$(pwd)
    cd "$dir_anat"
    local echoCount=$(find "$dir_anat" -maxdepth 1 -type f -name '*_e[0-9].nii' | wc -l)
    for i in $(seq 1 "$echoCount"); do
        # Just point the phase json side car to the mag json sidecar
        ln qsm_*_e${i}.json qsm_*_e${i}_ph.json

        # Convert image/real to phase
        # NB mag will have been created already assuming we are using GE/dcm2niix
        python "$dir_sourceTop"/imaginary-real-to-phase-mag.py qsm_*_e${i}_real.nii \
                                                            qsm_*_e${i}_imaginary.nii \
                                                            qsm_${subj}_e${i}_ph.nii
    done
    cd "$wd"
}


GenerateQSMBrainmask(){

    if [ -e "$loc_qsm_brainmask" ]; then
        if [[ ! -s "$dir_out/t1-derived-qsm-mask.nii.gz" ]]; then
            echo "ERROR: cropping mask exists but separate registration mask is missing." >&2
            echo "Use a fresh run; do not reuse already-masked preparation inputs." >&2
            return 1
        fi
        echo "Cropping and registration masks found. Not regenerated"
        return 0
    fi

    Skullstrip_HDBET_Quick $loc_t1 $loc_t1_brainmask


    if [ -e $loc_t1ToQsmMat ]; then
        echo "Found T1 to QSM transform. Registration skipped"
    else
        cd $tmp
        antsRegistration -d 3 \
            -m MI[ "$loc_qsm_mag_echo1",$loc_t1,1,32,Regular,0.25 ] \
            -c [ 1000x500x250x0,1e-7,5 ] \
            -t Rigid[ 0.1 ] -f 8x4x2x1 -s 4x2x1x0 \
            --use-histogram-matching 1 \
            -z 1 \
            --winsorize-image-intensities [ 0.005, 0.995 ] \
            -x [ , $loc_t1_brainmask ] \
            -o output

        mv output0GenericAffine.mat $loc_t1ToQsmMat
    fi

    # Separate T1-derived registration mask from the BET cropping mask.
    antsApplyTransforms --transform "$loc_t1ToQsmMat"         -i "$loc_t1_brainmask"         -o "$dir_out/t1-derived-qsm-mask.nii.gz"         -r "$loc_qsm_mag_echo1"         -u char -n NearestNeighbor

    echo "Generating QSM cropping mask directly from first-echo magnitude using BET"
    local bet_brain="$tmp/qsm-magnitude-bet.nii.gz"
    FSLOUTPUTTYPE=NIFTI_GZ /opt/bet2/bin/bet2 "$loc_qsm_mag_echo1" "$bet_brain" -f 0.25 -m 1
    python -c "import sys, nibabel as nib, numpy as np; brain=nib.load(sys.argv[1]); ref=nib.load(sys.argv[2]); assert brain.shape == ref.shape, str(brain.shape); assert np.allclose(brain.affine, ref.affine, atol=1e-4), str(brain.affine); data=brain.get_fdata(); mask=(np.isfinite(data) & (data != 0)).astype(np.uint8); assert mask.any(), str(mask.sum()); header=ref.header.copy(); header.set_data_dtype(np.uint8); nib.save(nib.Nifti1Image(mask, ref.affine, header), sys.argv[3]); print(\"BET mask saved; voxels:\", int(mask.sum()))" "$bet_brain" "$loc_qsm_mag_echo1" "$loc_qsm_brainmask"

}

CropQSMToBrainmask(){
    echo "Generating QSM brainmask"
    GenerateQSMBrainmask
    echo "Finished generating QSM brainmask"
    # Crop skulls from QSM
    local echoCount=$(find "$dir_anat" -maxdepth 1 -type f -name '*echo-[0-9]_part-mag_MEGRE.nii' | wc -l)
    for i in $(seq 1 "$echoCount"); do
        python "$dir_sourceTop"/apply-mask.py "$dir_anat/sub-${subj}_echo-${i}_part-mag_MEGRE.nii" $loc_qsm_brainmask "$dir_anat/sub-${subj}_echo-${i}_part-mag_MEGRE.nii"
        python "$dir_sourceTop"/apply-mask.py "$dir_anat/sub-${subj}_echo-${i}_part-phase_MEGRE.nii" $loc_qsm_brainmask "$dir_anat/sub-${subj}_echo-${i}_part-phase_MEGRE.nii"
    done
}

current_script="$(realpath "${BASH_SOURCE[0]}")"
dir_sourceTop=$(dirname "$current_script")/
source "$dir_sourceTop"/exe-paths.sh
source "$dir_sourceTop"/hd-bet.sh


ParseArgs "$@"

# Create a temporary directory and add a trap to clean up
workflow_parent=$(realpath -e "$tmp")
if [[ -n "$resume_workflow" ]]; then
    [[ ! -L "$resume_workflow" ]] || { echo "ERROR: workflow path is a symbolic link" >&2; exit 1; }
    tmp=$(realpath -e "$resume_workflow")
    [[ "$(dirname "$tmp")" == "$workflow_parent" && "$(basename "$tmp")" == tmpdir-* ]] || { echo "ERROR: workflow must be directly under the supplied temporary root" >&2; exit 1; }
    [[ -d "$tmp/bids" && -f "$tmp/.qsm-preparation-complete" && ! -L "$tmp/.qsm-preparation-complete" ]] || { echo "ERROR: prepared workflow marker or BIDS directory missing" >&2; exit 1; }
    cmp -s <(printf "qsm_only=%s\nrealimag_ge=%s\n" "$qsm_only" "$realimag_ge") "$tmp/.qsm-preparation-complete" || { echo "ERROR: saved processing flags do not match" >&2; exit 1; }
    echo "Resuming prepared workflow: $tmp"
else
    tmp=$(mktemp -d "$workflow_parent/tmpdir-XXXXXX")
fi
# Record the container-visible workflow path for later recovery.
printf "%s\n" "$tmp" > "$workflow_parent/.qsm-workflow-path.pending"
mv "$workflow_parent/.qsm-workflow-path.pending" "$workflow_parent/.qsm-workflow-path"
# Working data cleanup is owned by the outer pipeline after verified saving.
# Retain this directory on failure or interruption for workflow recovery.
echo "Container workflow directory retained for pipeline-managed cleanup: $tmp"

dir_bids="${tmp}"/bids
subj=mysubj
dir_anat=$dir_bids/sub-$subj/anat
loc_t1=$dir_anat/t1.nii
loc_qsm_mag_echo1=$dir_anat/sub-${subj}_echo-1_part-mag_MEGRE.nii
loc_t1_brainmask=$dir_out/t1-brainmask.nii.gz
loc_t1ToQsmMat=$dir_out/t1-to-qsm.mat
loc_qsm_brainmask=$dir_out/qsm-brainmask.nii.gz

mkdir -p $dir_anat
mkdir -p $dir_out

if [[ -z "$resume_workflow" ]]; then
if [[ "$qsm_only" -eq 0 ]]; then
    echo "Converting T1 dicoms"
    ConvertT1Dicoms
else
    echo "QSM-only mode: skipping T1 conversion"
fi

echo "Converting QSM dicoms"
ConvertQSMDicoms

if [[ "$qsm_only" -eq 0 ]]; then
    echo "Cropping QSM to brainmask"
    CropQSMToBrainmask
else
    echo "QSM-only mode: skipping T1-derived brain masking"
fi

# Note that this will calculate its own mask. This is important for acquisitions with
# dark slices at the boundaries, like on siemens
# QSMxT calculates its own mask when using the GRE preset.
# Mark preparation complete only after conversion and masking succeed.
printf "qsm_only=%s\nrealimag_ge=%s\n" "$qsm_only" "$realimag_ge" > "$tmp/.qsm-preparation-complete.pending"
mv "$tmp/.qsm-preparation-complete.pending" "$tmp/.qsm-preparation-complete"
else
    echo "Resume: skipping completed conversion and masking"
fi
qsmxt "$dir_bids" "$dir_bids/derivatives/qsmxt-pipeline" --workflow-dir "$dir_bids/derivatives/workflow" --premade gre --auto_yes

# Copy out results
echo "Copying results to $dir_out"
cp "$dir_bids"/derivatives/qsmxt-pipeline/sub-*/anat/* "$dir_out"
if [[ "$qsm_only" -eq 0 ]]; then
    cp "$dir_bids"/*/anat/t1.nii "$dir_out"
fi