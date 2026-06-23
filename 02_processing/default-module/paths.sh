#!/bin/bash

SetPaths() {

###############################################################
# Backend selection
###############################################################

# main.sh should set QSM_BACKEND before calling SetPaths.
# This fallback is only for direct/manual use.
QSM_BACKEND="${QSM_BACKEND:-qsmxt}"

loc_qsm_apptainer_image_sti="$dir_this_module/qsm-processing-sti.sif"
loc_qsm_apptainer_image_qsmxt="$dir_this_module/qsm-processing-qsmxt.sif"
loc_qsm_apptainer_image_qsmxt_alt="$dir_this_module/qsm-processing.sif"
loc_dcm2niix="$dir_this_module/dcm2niix"

case "$QSM_BACKEND" in
    qsmxt)
        if [ -f "$loc_qsm_apptainer_image_qsmxt" ]; then
            loc_qsm_apptainer_image="$loc_qsm_apptainer_image_qsmxt"
        elif [ -f "$loc_qsm_apptainer_image_qsmxt_alt" ]; then
            loc_qsm_apptainer_image="$loc_qsm_apptainer_image_qsmxt_alt"
        else
            echo "ERROR: qsmxt container not found. Checked:"
            echo "  $loc_qsm_apptainer_image_qsmxt"
            echo "  $loc_qsm_apptainer_image_qsmxt_alt"
            return 1
        fi
        fn_qsmxt_qsm_processed="sub-mysubj_MEGRE_Chimap.nii"
        ;;
    sti)
        if [ -f "$loc_qsm_apptainer_image_sti" ]; then
            loc_qsm_apptainer_image="$loc_qsm_apptainer_image_sti"
        else
            echo "ERROR: sti container not found:"
            echo "  $loc_qsm_apptainer_image_sti"
            return 1
        fi
        fn_qsmxt_qsm_processed="chi_iLSQR.nii.gz"
        ;;
    *)
        echo "ERROR: QSM_BACKEND must be 'qsmxt' or 'sti' (got: $QSM_BACKEND)"
        return 1
        ;;
esac

echo "Using QSM backend: $QSM_BACKEND"
echo "Container: $loc_qsm_apptainer_image"

    ###############################################################
    # Temporary working paths
    ###############################################################

    if [ "$#" -gt 0 ]; then
        local dir_tmp="$1"

        dir_fake_home="$dir_tmp/fake-home/"

        dir_dicoms_raw="$dir_tmp/in/dicoms/"
        dir_dicoms_t1="$dir_dicoms_raw/t1/"
        dir_dicoms_qsm="$dir_dicoms_raw/qsm/"
        dir_dicoms_fgatir="$dir_dicoms_raw/fgatir/"

        dir_out="$dir_tmp/out/"
        loc_t1_qsmSpace="$dir_out/t1.nii"

        ###############################################################
        # QSM outputs
        ###############################################################

        dir_qsmxt_out="$dir_tmp/out/qsmxt/"
        loc_qsmxt_qsm_brainmask="$dir_qsmxt_out/qsm-brainmask.nii.gz"

        loc_qsmxt_t1="$dir_qsmxt_out/t1.nii"
        loc_qsmxt_t1_brainmask="$dir_qsmxt_out/t1-brainmask.nii.gz"
        loc_qsmxt_t1ToQSM="$dir_qsmxt_out/t1-to-qsm.mat"

        dir_aligned_qsm_out="$dir_tmp/out/qsm-aligned/"
    fi
}
