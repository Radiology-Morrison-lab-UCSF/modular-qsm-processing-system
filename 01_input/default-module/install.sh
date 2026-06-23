#!/bin/bash
set -e

dir_this_dir=$(realpath $(dirname "$BASH_SOURCE[0]"))/
loc_watcher="$dir_this_dir"/DirectoryCreatedWatcher
loc_dcm2niix="$dir_this_dir"/dcm2niix
version_dcm2niix="${DCM2NIIX_VERSION:-v1.0.20250505}"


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
    cd "$dir_this_dir"
    curl -fL "$url_dcm2niix" -o dcm2niix.zip
    unzip -o dcm2niix.zip
    chmod +x dcm2niix
    rm dcm2niix.zip
}


InstallDirectoryWatcher() {
    if [ -f "$loc_watcher" ]; then
        echo "Directory watcher already found at $loc_watcher"
    else
        # Get and build the code from GitHub

        # -- Make a temp dir to download to, which will be automatically deleted when we exit
        dir_src=$(mktemp -d )
        trap 'echo cleaning up... && [[ -d "$dir_src" ]] && rm -rf "$dir_src"' EXIT INT TERM

        # -- Download
        git clone --depth 1 https://github.com/Radiology-Morrison-lab-UCSF/DirectoryCreatedWatcher.git "$dir_src"

        # -- Build
        cd "$dir_src"
        bash ./unix-build.sh

        # Copy the built executable to this folder
        cp DirectoryCreatedWatcher/bin/Release/net8.0/linux-x64/native/DirectoryCreatedWatcher "$loc_watcher"

        chmod 700 "$loc_watcher"

        cd "$dir_this_dir"
    fi
}

InstallDcm2niix
InstallDirectoryWatcher
