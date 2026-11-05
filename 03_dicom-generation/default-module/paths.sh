#!/bin/bash

SetPaths() {
    local dir_this_module=$(realpath $(dirname "$BASH_SOURCE[0]"))/
    loc_qsm_apptainer_image="$(realpath "$dir_this_module/../../02_processing/default-module/qsm-processing-qsmxt.sif")"
    loc_create_dicom="$dir_this_module/Create-Dicom/CreateDicom.dll" # CreateDicom (not the DLL) does not work on redhat for reasons unknown
    loc_create_hybrid="$dir_this_module/create-hybrid-dicoms.py"
    dir_dotnet="$dir_this_module/dotnet-sdk"
    export DOTNET_ROOT="$dir_dotnet"
    export PATH="$dir_dotnet:$PATH"

}
