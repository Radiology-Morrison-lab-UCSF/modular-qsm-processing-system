# Shared QSMxT container setting for input selection and processing stages.
qsm_container_project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
QSMXT_CONTAINER="$qsm_container_project_root/02_processing/default-module/qsm-processing-qsmxt-4.0.0.sif"

# STI container image.
STI_CONTAINER="$qsm_container_project_root/02_processing/default-module/qsm-processing-sti-2.0.0.sif"
