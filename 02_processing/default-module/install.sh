#!/bin/bash
set -e

dir_this_module=$(realpath $(dirname "$BASH_SOURCE[0]"))/
loc_dcm2niix="$dir_this_module"/dcm2niix
version_dcm2niix="${DCM2NIIX_VERSION:-v1.0.20250505}"

source "$dir_this_module/paths.sh"

BuildApptainerContainer() {
    local dir_src=$(mktemp -d)
    trap 'echo cleaning up... && [[ -d "$dir_src" ]] && rm -rf "$dir_src"' EXIT INT TERM

    git clone --depth 1 https://github.com/Radiology-Morrison-lab-UCSF/qsm-processing.git "$dir_src"

    cd "$dir_src"

    ./build-as-apptainer.sh

    cp *.sif "$loc_qsm_apptainer_image"
    cd "$dir_this_module"
}

GetDcm2niixVersion() {
    if [ ! -x "$loc_dcm2niix" ]; then
        return 1
    fi

    "$loc_dcm2niix" --version 2>&1 | grep -m 1 -o 'v[0-9]\+\.[0-9]\+\.[0-9]\+' || true
}

InstallDcm2niix() {
    local installed_version
    installed_version=$(GetDcm2niixVersion)

    if [ "$installed_version" = "$version_dcm2niix" ]; then
        echo "$loc_dcm2niix found at pinned version $version_dcm2niix"
        return
    fi

    if [ -e "$loc_dcm2niix" ]; then
        echo "Replacing dcm2niix $installed_version with pinned version $version_dcm2niix"
    fi

    local url_dcm2niix="https://github.com/rordenlab/dcm2niix/releases/download/$version_dcm2niix/dcm2niix_lnx.zip"
    
    # Download and extract
    echo "Downloading dcm2niix $version_dcm2niix"
    cd "$dir_this_module"
    curl -fL "$url_dcm2niix" -o dcm2niix.zip
    unzip -o dcm2niix.zip
    chmod +x dcm2niix
    rm dcm2niix.zip
}

BuildPostProcessing() {
    cd "$dir_this_module"

    if [ ! -e env ]; then
        python -m venv env
        source ./env/bin/activate
        pip3 install -r ./requirements.txt
    fi

    InstallDcm2niix

}

cd "$dir_this_module"

SetPaths

if [ -f "$loc_qsm_apptainer_image" ]; then
    echo "Install skipped as found $loc_qsm_apptainer_image"
else
    BuildApptainerContainer
fi

BuildPostProcessing

echo "Processing Stage Install Completed"
