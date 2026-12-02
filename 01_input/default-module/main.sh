#!/bin/bash
set -e

# This is an asyncronous script
# This file starts the input monitoring system that watches for new directories containing DICOM files.
# When a new directory is detected, it organizes the DICOMs by type (QSM, FGATIR, T1) and detects
# whether they are in real/imaginary format, then triggers the processing pipeline via ../input-callback.sh.
# It must run in bash and takes no arguments
# e.g. bash ./input/main.sh

# -------------------------------------------------------------------------
# Default implementation that simply watches for new directories to be 
# created is below. If you want to use this implementation, you need to 
# replace the dir_to_watch value with a path on your system where you will
# copy folders of dicoms to. Do not copy dicoms straight into this folder
# but instead copy a _folder_ of dicoms in or it will not pick up the change
# ----------------------------------------------------------------------------

dir_of_this_script=$(realpath $(dirname "$BASH_SOURCE[0]"))/

pkill -f DirectoryCreatedWatcher 2>/dev/null || true
# Clean up monitoring processes when script exits
trap "bash \"$dir_of_this_script/kill-directory-monitoring.sh\"" EXIT INT TERM


# Change this to fit your system
#dir_to_watch=$(realpath /data/morrison/wip/eric/QSM-Project/ISMRM-Testing/Listen-To-Directory)
dir_to_watch=$(realpath /data/morrison/wip/ghoncheh/1-QSM-Pipeline-Project/QSM-Pipeline-Results/Listen-To-Directory)

# This will call on-directory-created.sh one minute after a new directory is made
# If you are pushing from a scanner, change that 1 minute to a much longer period
# that is much longer than it takes to push your images, or this will be triggered
# before your images have completed pushing. 
# For example, you could set it to 30 minutes by changing it to 0:30:00
nohup "$dir_of_this_script"/DirectoryCreatedWatcher "$dir_to_watch" 0:01:00 bash "$dir_of_this_script/on-directory-created.sh" [path] &
printf "\n"
printf "\n"
echo "          888     888   .d8888b.    .d8888b.   8888888888"
echo "          888     888  d88P  Y88b  d88P  Y88b  888"
echo "          888     888  888    888  Y88b.       888"
echo "          888     888  888          \"Y888b.    8888888"
echo "          888     888  888             \"Y88b.  888"
echo "          888     888  888    888        \"888  888"
echo "          Y88b. .d88P  Y88b  d88P  Y88b  d88P  888"
echo "           \"Y88888P\"    \"Y8888P\"    \"Y8888P\"   888"
echo ""
echo "Morrison Lab 2025"

echo "Listening for new directories to be added to $dir_to_watch"
bash "$dir_of_this_script/is-directory-monitoring-running.sh"