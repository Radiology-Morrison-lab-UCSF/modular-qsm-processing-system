# Modular QSM Processing System

This Linux pipeline organizes DICOM input, reconstructs quantitative susceptibility maps (QSM), aligns results to an anatomical reference, and exports derived DICOM series. Processing can use either QSMxT or STI Suite.

This is research software, not a medical device. Validate image orientation, registration, and output values for each acquisition and viewing system before research use. Do not use it to make clinical decisions.

## Requirements

- Linux x86-64; Ubuntu is the primary tested environment.
- Apptainer with ORAS registry support, network access to Docker Hub, and `sha256sum`.
- Bash and common GNU/Linux utilities, including `flock`, `realpath`, `find`, `cp`, and `diff`.
- For optional directory monitoring: network access, Git, `curl`, and `unzip` for the monitor and pinned `dcm2niix` installation.
- For the STI backend: host MATLAB available as `matlab` (or configure `MATLAB_CMD`) and an installed STI Suite (configure `DIR_STISUITE`). QSMxT does not require host MATLAB.
- Scratch and results storage with enough capacity for the input DICOMs, converted images, intermediate processing data, and retained outputs. Use storage appropriate for protected imaging data.

The installers use the selected Apptainer image for QSM/DICOM tooling. They do not install a host Python environment or a host .NET SDK for DICOM export.

## Install

Run from the repository root. The installer downloads the selected versioned image and verifies its SHA-256 digest before placing it in `02_processing/default-module/`.

```bash
bash install.sh --backend qsmxt --with-monitoring
```

Choose one backend or install both:

```bash
bash install.sh --backend qsmxt
bash install.sh --backend sti
bash install.sh --backend both --with-monitoring
```

`--with-monitoring` installs the optional directory watcher. Without it, you can invoke the input handler manually for one scan-session directory. The STI backend also needs host MATLAB and STI Suite configured as described below.

## Input And Selection

For monitoring, place one scan-session directory at a time under the watched input directory. The session directory should contain the DICOM series for that exam; do not copy loose DICOM files directly into the watched root. The default watcher delay is one minute. Increase it in `01_input/default-module/main.sh` if data transfer may take longer.

The input handler looks for series names matching `*QSM*`, `*FGATIR*`, and `*T1*`; `*SPGR*` is the fallback anatomical series name. GE inputs use the GE series-selection helper. Siemens QSM series with matching names are merged. Inspect the selected series and `ge_selection_manifest.json` for each acquisition.

Processing mode is selected from the available anatomy:

- With T1 and/or FGATIR, the full workflow runs. If only one anatomical series is present, it is used for both anatomical roles.
- If neither is present, the handler selects QSM-only mode. QSM-only reconstruction is currently supported only by the QSMxT backend; it does not create aligned DICOMs or a hybrid.

To process one input directory without monitoring, configure the environment as below, then run:

```bash
bash 01_input/default-module/on-directory-created.sh /path/to/one-scan-session
```

Do not run a manual job at the same time as a monitored job for the same user.
The manual handler stops the directory watcher before processing; run `bash main.sh` again afterward to resume monitoring.

## Configure And Run

The pipeline reads these environment variables:

| Variable | Purpose | Default |
| --- | --- | --- |
| `QSM_BACKEND` | `qsmxt` or `sti` | `qsmxt` |
| `QSM_WORK_ROOT` | Root for per-run scratch data | `${TMPDIR:-/tmp}/qsm-pipeline-work` |
| `QSM_RESULTS_ROOT` | Permanent timestamped result directories | `$HOME/QSM-Pipeline-Results` |
| `QSM_INPUT_WATCH_DIR` | Directory watched by `bash main.sh` | `$HOME/QSM-Pipeline-Input` |
| `DIR_STISUITE` | Host STI Suite installation; required for `sti` | unset |
| `MATLAB_CMD` | MATLAB executable or site wrapper | `matlab` |
| `GENERATE_HYBRID` | Set to `1` to create the optional hybrid DICOM series | `0` |
| `HYBRID_QSM_OPACITY` | QSM contribution to the display blend, from `0` to `1` | `0.30` |

Use separate writable locations for scratch and permanent results. The input watch directory should not be inside either directory.

### QSMxT With Bash

```bash
export QSM_BACKEND=qsmxt
export QSM_WORK_ROOT=/path/to/local-scratch/qsm-work
export QSM_RESULTS_ROOT=/path/to/permanent-results
export QSM_INPUT_WATCH_DIR=/path/to/incoming-sessions
export GENERATE_HYBRID=1
export HYBRID_QSM_OPACITY=0.50
bash main.sh
```

### QSMxT With tcsh

```tcsh
setenv QSM_BACKEND qsmxt
setenv QSM_WORK_ROOT /path/to/local-scratch/qsm-work
setenv QSM_RESULTS_ROOT /path/to/permanent-results
setenv QSM_INPUT_WATCH_DIR /path/to/incoming-sessions
setenv GENERATE_HYBRID 1
setenv HYBRID_QSM_OPACITY 0.50
bash main.sh
```

### STI With Bash

```bash
export QSM_BACKEND=sti
export DIR_STISUITE=/path/to/STISuite_V3.0
export MATLAB_CMD=matlab
export QSM_WORK_ROOT=/path/to/local-scratch/qsm-work
export QSM_RESULTS_ROOT=/path/to/permanent-results
export QSM_INPUT_WATCH_DIR=/path/to/incoming-sessions
export GENERATE_HYBRID=1
export HYBRID_QSM_OPACITY=0.50
bash main.sh
```

### STI With tcsh

```tcsh
setenv QSM_BACKEND sti
setenv DIR_STISUITE /path/to/STISuite_V3.0
setenv MATLAB_CMD matlab
setenv QSM_WORK_ROOT /path/to/local-scratch/qsm-work
setenv QSM_RESULTS_ROOT /path/to/permanent-results
setenv QSM_INPUT_WATCH_DIR /path/to/incoming-sessions
setenv GENERATE_HYBRID 1
setenv HYBRID_QSM_OPACITY 0.50
bash main.sh
```

If your site provides MATLAB through environment modules, load its module in the same shell before starting the pipeline. For example, `module load SCS/matlab/R2022b` is specific to UCSF and is not a universal command.

Hybrid generation is disabled by default; set `GENERATE_HYBRID=0` to disable it explicitly. At opacity `0.50`, the display blend uses equal contributions from FGATIR and QSM. The hybrid is for visualization only; use the QSM NIfTI or QSM DICOM series for quantitative analysis.

## Results And Retention

Each completed run creates a timestamped directory under `QSM_RESULTS_ROOT` (default `$HOME/QSM-Pipeline-Results`). It contains `processed-qsm/`, the saved pipeline log, and, for GE selection, a selection manifest. Common outputs include:

- `processed-qsm/final_qsm.nii.gz`: final QSM NIfTI.
- `processed-qsm/dicoms/`: generated QSM DICOM series.
- `processed-qsm/dicoms-rescaled/`: DICOMs with QSM display rescale tags.
- `processed-qsm/dicoms-hybrid/`: optional FGATIR/QSM display blend, created only when hybrid generation is enabled.
- `processed-qsm/raw_phase/` and `processed-qsm/unwrapped_phase/`: STI diagnostic phase images when produced by that workflow.
- `pipeline.log` and, for GE selection, `ge_selection_manifest.json`.

Intermediate work is created under `$QSM_WORK_ROOT/qsm-run.*` (or the default scratch root) and is currently retained after both successful and failed runs for debugging. The log prints the exact run directory. Review storage use and remove retained data according to local policy; the pipeline does not currently implement resume support. Leave `QSM_RESUME` unset or `0`.

The final PACS-send stage is not currently invoked by `input-callback.sh`. Generated DICOMs remain in the result directory; configure and validate a site-specific output/PACS integration separately.

## Release Images And Citations

The installer pulls versioned Apptainer images from Docker Hub using ORAS:

| Backend | Image reference | SHA-256 |
| --- | --- | --- |
| QSMxT | `oras://docker.io/gamouzandeh/qsm-processing-qsmxt:4.0.0` | `3a6cb10f0bc7c89ffaf51943d47a7be808c7b423f464c27225ebeec3b8dac9fe` |
| STI | `oras://docker.io/gamouzandeh/qsm-processing-sti:2.0.0` | `10beb602b94bd8973d6e3c41aec54ec653f591b06d10478985c67b4b6d3619e4` |

The corresponding local SIF files are named `qsm-processing-qsmxt-4.0.0.sif` and `qsm-processing-sti-2.0.0.sif`. They are downloaded by `install.sh` and are not source files to commit to Git. Cite the exact image versions and the upstream software used in the selected workflow, including QSMxT, HD-BET, dcm2niix, Apptainer, and STI Suite when applicable. Use the citation details supplied by each upstream project.

## Validation And Limitations

- The repository has been exercised with GE and Siemens CPU workflows. GPU inference has not been validated; do not assume GPU results are equivalent.
- QSMxT resume is not supported by the current wrapper. Start a fresh run rather than setting `QSM_RESUME=1`.
- DICOM slice selection, orientation, registration, and viewer display can vary by scanner and PACS. Inspect the generated series visually and confirm alignment before research use.
- The default `04_output` module is site-specific and is not connected to the active callback flow.
- This repository and its outputs have not undergone clinical validation and are not a registered medical device.

## License

Copyright 2025 Lee Reid and UCSF. See [LICENSE](LICENSE) and [NOTICE](NOTICE). Unless required by applicable law or agreed to in writing, this software is provided on an "AS IS" basis, without warranties or conditions of any kind.