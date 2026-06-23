#!/bin/bash
set -e

# This file starts the input monitoring system that watches for new directories containing DICOM files.
# When a new directory is detected, it organizes the DICOMs by type (QSM, FGATIR, T1) and detects
# whether they are in real/imaginary format, then triggers the processing pipeline via ../input-callback.sh.

# You can replace the internal code with anything you like
# It must run in bash and takes no arguments
# e.g. bash ./input/main.sh

# call the default module's main method
dir_of_this_script=$(realpath $(dirname "$BASH_SOURCE[0]"))/
bash "$dir_of_this_script/default-module/main.sh"