#!/bin/bash

SetPaths() {
    local dir_this_module=$(realpath $(dirname "$BASH_SOURCE[0]"))/
    source "$dir_this_module/../../qsm-container-config.sh"
    case "${QSM_BACKEND:-qsmxt}" in
        qsmxt) loc_qsm_apptainer_image="$QSMXT_CONTAINER" ;;
        sti) loc_qsm_apptainer_image="$STI_CONTAINER" ;;
        *) echo "ERROR: QSM_BACKEND must be qsmxt or sti" >&2; return 1 ;;
    esac
    loc_create_dicom="$dir_this_module/Create-Dicom/CreateDicom.dll" # CreateDicom (not the DLL) does not work on redhat for reasons unknown
    loc_create_hybrid="$dir_this_module/create-hybrid-dicoms.py"
    dir_dotnet="$dir_this_module/dotnet-sdk"
    export DOTNET_ROOT="$dir_dotnet"
    export PATH="$dir_dotnet:$PATH"

}
