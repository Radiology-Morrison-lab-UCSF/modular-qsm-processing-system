#!/bin/bash

set -u
set -o pipefail


# =====================================================================
# QSM RESEARCH DICOM LISTENER
#
# Expected research DICOM structure:
#
#   scanner/
#       patient-or-subject/
#           study/
#               series/
#                   DICOM files
#
#
# INITIAL SCAN:
#
#   1. Examine studies modified within LOOKBACK_DAYS.
#   2. Read ONE DICOM from each series.
#   3. Determine whether the study is DBS/Parkinson related.
#   4. Only if relevant, search the study for QSM.
#   5. Record the results.
#
#
# CONTINUOUS MONITORING:
#
#   1. Continue polling scanner directories.
#   2. Detect previously unseen recent studies.
#   3. Wait until newly arriving studies are stable.
#   4. Apply the same target-protocol -> QSM screening.
#   5. Optionally launch the existing QSM pipeline.
#
#
# TARGET PROTOCOL DETECTION:
#
#   (0008,1030) Study Description:
#       contains "DBS"
#
#   (0018,1030) Protocol Name:
#       contains "DBS"
#       OR
#       contains "Parkinson"
#
#   (2001,10C8) Philips private tag:
#       contains "DBS"
#
#
# QSM DETECTION:
#
#   (0008,103E) Series Description:
#       contains "QSM"
#
#
# IMPORTANT:
#
#   Keep RUN_PIPELINE=false until automatic processing is validated.
#
# =====================================================================



# =====================================================================
# 1. CONFIGURATION
# =====================================================================

SCANNER_DIRS=(

    "/mnt/nfs/rad/data/dicom/OIMR1"
    "/mnt/nfs/rad/data/dicom/UCSFPOPCMR2"
    "/mnt/nfs/rad/data/dicom/UCSFMRN1"
    "/mnt/nfs/rad/data/dicom/WNSIMR1"
    "/mnt/nfs/rad/data/dicom/OWMR2"
    "/mnt/nfs/rad/data/dicom/UCSFMBMR3"
    "/mnt/nfs/rad/data/dicom/UCSFPRMR1"
    "/mnt/nfs/rad/data/dicom/UCSFPRMR2"
    "/mnt/nfs/rad/data/dicom/PCMR1"
    "/mnt/nfs/rad/data/dicom/UCSFMLMRC2"
    "/mnt/nfs/rad/data/dicom/PCMR2"
    "/mnt/nfs/rad/data/dicom/UCSFWIMR1"
    "/mnt/nfs/rad/data/dicom/UCSFMBNUMR2"
    "/mnt/nfs/rad/data/dicom/UCSFMBNUMR1"
    "/mnt/nfs/rad/data/dicom/UCSFMB3TMR"

)


# Only inspect studies whose study directory was modified
# within this many days.

LOOKBACK_DAYS=10


# How often to check for new studies after the initial scan.

POLL_SECONDS=60


# Newly arriving studies must stop changing before processing.

STABILITY_SECONDS=120

STABILITY_CHECKS=2


# Existing pipeline connection.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

ON_DIRECTORY_CREATED="$SCRIPT_DIR/on-directory-created.sh"


# ---------------------------------------------------------------------
# PIPELINE SWITCH
#
# false = detection/logging only
# true  = launch on-directory-created.sh automatically
#
# Keep FALSE during validation.
# ---------------------------------------------------------------------

RUN_PIPELINE=false



# =====================================================================
# 2. STATE DIRECTORY
# =====================================================================

STATE_DIR="$SCRIPT_DIR/listener-state"



# =====================================================================
# 3. OPTIONAL RESET
#
# Use:
#
#   bash research-dicom-listener.sh --reset
#
# This removes ONLY listener-state/.
# It does NOT touch the research DICOM directories.
# =====================================================================

if [ "${1:-}" = "--reset" ]; then

    echo "Reset requested."

    if [ -d "$STATE_DIR" ]; then

        echo "Removing previous listener state:"
        echo "$STATE_DIR"

        rm -rf "$STATE_DIR"

    fi

fi


mkdir -p "$STATE_DIR"



# =====================================================================
# 4. STATE / RESULT FILES
# =====================================================================

LOG_FILE="$STATE_DIR/listener.log"

KNOWN_FILE="$STATE_DIR/known-studies.txt"

TARGET_FILE="$STATE_DIR/target-protocol-studies.txt"

QSM_ELIGIBLE_FILE="$STATE_DIR/qsm-eligible-studies.txt"

NO_QSM_FILE="$STATE_DIR/target-protocol-no-qsm-studies.txt"

IGNORED_FILE="$STATE_DIR/ignored-studies.txt"

EMPTY_FILE="$STATE_DIR/empty-studies.txt"

PENDING_FILE="$STATE_DIR/pending-studies.txt"

PROCESSED_FILE="$STATE_DIR/processed-studies.txt"

INITIAL_SCAN_FILE="$STATE_DIR/initial-scan-complete"


touch "$LOG_FILE"
touch "$KNOWN_FILE"
touch "$TARGET_FILE"
touch "$QSM_ELIGIBLE_FILE"
touch "$NO_QSM_FILE"
touch "$IGNORED_FILE"
touch "$EMPTY_FILE"
touch "$PENDING_FILE"
touch "$PROCESSED_FILE"



# =====================================================================
# 5. LOGGING
# =====================================================================

log() {

    local message

    message="$(date '+%Y-%m-%d %H:%M:%S') | $*"

    echo "$message"

    echo "$message" >> "$LOG_FILE"

}



# =====================================================================
# 6. DEPENDENCY CHECK
# =====================================================================

if ! command -v dcmdump >/dev/null 2>&1; then

    log "ERROR: dcmdump was not found in PATH."

    exit 1

fi


if [ ! -f "$ON_DIRECTORY_CREATED" ]; then

    log "ERROR: Cannot find existing pipeline input script:"
    log "$ON_DIRECTORY_CREATED"

    exit 1

fi



# =====================================================================
# 7. STATE HELPERS
# =====================================================================

is_known_study() {

    local study="$1"

    grep -Fqx -- "$study" "$KNOWN_FILE"

}


mark_known() {

    local study="$1"

    if ! is_known_study "$study"; then

        printf '%s\n' "$study" >> "$KNOWN_FILE"

    fi

}


append_unique() {

    local file="$1"
    local value="$2"

    if ! grep -Fqx -- "$value" "$file"; then

        printf '%s\n' "$value" >> "$file"

    fi

}



# =====================================================================
# 8. RECENT STUDY FILTER
#
# Uses modification time of the STUDY DIRECTORY.
# =====================================================================

study_is_recent() {

    local study="$1"

    find "$study" \
        -maxdepth 0 \
        -type d \
        -mtime "-$LOOKBACK_DAYS" \
        -print \
        -quit |
        grep -q .

}



# =====================================================================
# 9. FIND FIRST DICOM IN A SERIES
#
# Series directory names do not matter.
#
# Examples supported:
#
#   313e3cca_S2/
#   17/
#   86/
#
# =====================================================================

first_dicom_in_series() {

    local series_dir="$1"

    find "$series_dir" \
        -maxdepth 1 \
        -type f \
        \( -iname '*.dcm' -o -iname '*.DCM' \) \
        -print \
        -quit

}



# =====================================================================
# 10. COUNT DICOMS IN STUDY
# =====================================================================

study_dicom_count() {

    local study="$1"

    find "$study" \
        -type f \
        \( -iname '*.dcm' -o -iname '*.DCM' \) \
        2>/dev/null |
        wc -l

}



# =====================================================================
# 11. TARGET PROTOCOL DETECTION IN ONE DICOM
#
# Relevant if:
#
#   Study Description contains DBS
#
# OR
#
#   Protocol Name contains DBS
#
# OR
#
#   Protocol Name contains Parkinson
#
# OR
#
#   Philips private tag (2001,10C8) contains DBS
#
# =====================================================================

dicom_matches_target_protocol() {

    local dicom="$1"

    dcmdump -q \
        +P 0008,1030 \
        +P 0018,1030 \
        +P 2001,10C8 \
        "$dicom" 2>/dev/null |
        grep -Eqi \
        '^\(0008,1030\).*DBS|^\(0018,1030\).*(DBS|Parkinson)|^\(2001,10[Cc]8\).*DBS'

}



# =====================================================================
# 12. PRINT TARGET-PROTOCOL METADATA
# =====================================================================

print_target_metadata() {

    local dicom="$1"

    dcmdump -q \
        +P 0008,1030 \
        +P 0018,1030 \
        +P 2001,10C8 \
        "$dicom" 2>/dev/null |
        sed 's/^/    /'

}



# =====================================================================
# 13. FIND TARGET PROTOCOL IN STUDY
#
# Inspect ONE DICOM from EACH series.
#
# Stop as soon as DBS/Parkinson is found.
#
# Prints the path to the matching DICOM.
# =====================================================================

find_target_protocol_dicom() {

    local study="$1"

    local series
    local dicom


    for series in "$study"/*/; do

        [ -d "$series" ] || continue


        # Ignore hidden directories.

        if [[ "$(basename "${series%/}")" == .* ]]; then

            continue

        fi


        dicom="$(first_dicom_in_series "$series")"


        [ -n "$dicom" ] || continue


        if dicom_matches_target_protocol "$dicom"; then

            printf '%s\n' "$dicom"

            return 0

        fi

    done


    return 1

}



# =====================================================================
# 14. QSM DETECTION
#
# Series Description:
#
#   (0008,103E)
#
# =====================================================================

dicom_is_qsm() {

    local dicom="$1"

    dcmdump -q \
        +P 0008,103E \
        "$dicom" 2>/dev/null |
        grep -Eqi \
        '^\(0008,103[Ee]\).*QSM'

}



# =====================================================================
# 15. FIND QSM SERIES
#
# Called only AFTER target protocol has been confirmed.
#
# Prints QSM series directory.
# =====================================================================

find_qsm_series() {

    local study="$1"

    local series
    local dicom


    for series in "$study"/*/; do

        [ -d "$series" ] || continue


        if [[ "$(basename "${series%/}")" == .* ]]; then

            continue

        fi


        dicom="$(first_dicom_in_series "$series")"


        [ -n "$dicom" ] || continue


        if dicom_is_qsm "$dicom"; then

            printf '%s\n' "${series%/}"

            return 0

        fi

    done


    return 1

}



# =====================================================================
# 16. PRINT QSM METADATA
# =====================================================================

print_qsm_metadata() {

    local dicom="$1"

    dcmdump -q \
        +P 0008,103E \
        "$dicom" 2>/dev/null |
        sed 's/^/    /'

}



# =====================================================================
# 17. STUDY FINGERPRINT
#
# Used for newly arriving studies.
#
# Format:
#
#   number-of-dicoms|newest-dicom-modification-time
#
# =====================================================================

study_fingerprint() {

    local study="$1"

    local count
    local newest


    count="$(
        find "$study" \
            -type f \
            \( -iname '*.dcm' -o -iname '*.DCM' \) \
            2>/dev/null |
        wc -l
    )"


    newest="$(
        find "$study" \
            -type f \
            \( -iname '*.dcm' -o -iname '*.DCM' \) \
            -printf '%T@\n' \
            2>/dev/null |
        sort -n |
        tail -n 1
    )"


    printf '%s|%s' "$count" "$newest"

}



# =====================================================================
# 18. STUDY STABILITY CHECK
#
# Return:
#
#   0 = stable
#   1 = still changing
#   2 = no DICOMs
#
# =====================================================================

study_is_stable() {

    local study="$1"

    local previous
    local current
    local i


    previous="$(study_fingerprint "$study")"


    if [[ "$previous" == "0|" || -z "$previous" ]]; then

        return 2

    fi


    for ((i=1; i<=STABILITY_CHECKS; i++)); do


        sleep "$STABILITY_SECONDS"


        current="$(study_fingerprint "$study")"


        if [ "$current" != "$previous" ]; then

            log "Study changed during stability check:"
            log "$study"

            previous="$current"

        else

            log "No change during stability interval:"
            log "$study"

        fi

    done


    current="$(study_fingerprint "$study")"


    if [ "$current" = "$previous" ]; then

        return 0

    fi


    return 1

}



# =====================================================================
# 19. INSPECT ONE STUDY
#
# mode:
#
#   initial = historical study from initial 10-day scan
#
#   new = newly detected study during continuous monitoring
#
# =====================================================================

inspect_study() {

    local study="$1"
    local mode="$2"

    local dicom_count
    local target_dicom
    local qsm_series
    local qsm_dicom
    local stability_result


    if is_known_study "$study"; then

        return 0

    fi


    log "------------------------------------------------------------"

    log "STUDY DETECTED"

    log "Mode: $mode"

    log "Study: $study"



    # -----------------------------------------------------------------
    # Does the study contain DICOMs?
    # -----------------------------------------------------------------

    dicom_count="$(study_dicom_count "$study")"


    if [ "$dicom_count" -eq 0 ]; then

        log "RESULT: EMPTY STUDY"

        append_unique "$EMPTY_FILE" "$study"

        mark_known "$study"

        return 0

    fi


    log "DICOM count: $dicom_count"



    # -----------------------------------------------------------------
    # Newly detected studies must become stable first.
    #
    # Historical studies during initial scan are assumed complete.
    # -----------------------------------------------------------------

    if [ "$mode" = "new" ]; then


        log "Checking whether DICOM transfer is complete..."


        study_is_stable "$study"

        stability_result=$?


        if [ "$stability_result" -eq 2 ]; then

            log "RESULT: EMPTY STUDY"

            append_unique "$EMPTY_FILE" "$study"

            mark_known "$study"

            return 0

        fi


        if [ "$stability_result" -ne 0 ]; then

            log "Study still appears to be changing."

            log "Will check again later."

            append_unique "$PENDING_FILE" "$study"

            return 0

        fi


        log "Study appears stable."

    fi



    # =================================================================
    # FIRST FILTER:
    #
    # DBS / PARKINSON
    # =================================================================

    log "Searching series for DBS/Parkinson metadata..."


    target_dicom="$(find_target_protocol_dicom "$study" || true)"


    if [ -z "$target_dicom" ]; then

        log "RESULT: NOT DBS/PARKINSON"

        append_unique "$IGNORED_FILE" "$study"

        mark_known "$study"

        return 0

    fi


    log "RESULT: TARGET PROTOCOL FOUND"

    log "DBS/Parkinson detected in:"

    log "$target_dicom"

    log "Relevant metadata:"


    print_target_metadata "$target_dicom"


    append_unique "$TARGET_FILE" "$study"



    # =================================================================
    # SECOND FILTER:
    #
    # QSM
    # =================================================================

    log "Target protocol confirmed."

    log "Searching series for QSM..."


    qsm_series="$(find_qsm_series "$study" || true)"


    if [ -z "$qsm_series" ]; then

        log "RESULT: TARGET PROTOCOL BUT NO QSM FOUND"

        append_unique "$NO_QSM_FILE" "$study"

        mark_known "$study"

        return 0

    fi



    # -----------------------------------------------------------------
    # QSM found.
    # -----------------------------------------------------------------

    qsm_dicom="$(first_dicom_in_series "$qsm_series")"


    log "QSM series found:"

    log "$qsm_series"


    if [ -n "$qsm_dicom" ]; then

        log "QSM metadata:"

        print_qsm_metadata "$qsm_dicom"

    fi



    # =================================================================
    # ELIGIBLE
    # =================================================================

    log "============================================================"

    log "RESULT: TARGET PROTOCOL + QSM ELIGIBLE"

    log "Study: $study"

    log "QSM series: $qsm_series"

    log "============================================================"


    append_unique "$QSM_ELIGIBLE_FILE" "$study"



    # =================================================================
    # OPTIONAL PIPELINE TRIGGER
    # =================================================================

    if [ "$RUN_PIPELINE" = true ]; then


        log "RUN_PIPELINE=true"

        log "Launching existing QSM input pipeline..."


        if bash "$ON_DIRECTORY_CREATED" "$study" >> "$LOG_FILE" 2>&1; then


            log "Pipeline completed successfully."


            append_unique "$PROCESSED_FILE" "$study"

            mark_known "$study"


        else


            log "ERROR: QSM pipeline failed."

            append_unique "$PENDING_FILE" "$study"

            return 1

        fi


    else


        log "DRY RUN: QSM pipeline NOT started."

        mark_known "$study"

    fi

}



# =====================================================================
# 20. INITIAL HISTORICAL SCAN
#
# Examine only studies modified within LOOKBACK_DAYS.
# =====================================================================

initial_scan() {

    local scanner_root
    local patient_dir
    local study_dir
    local study

    local recent_count=0
    local old_count=0


    log "============================================================"

    log "INITIAL HISTORICAL SCAN STARTING"

    log "Lookback: ${LOOKBACK_DAYS} days"

    log "RUN_PIPELINE=${RUN_PIPELINE}"

    log "============================================================"



    for scanner_root in "${SCANNER_DIRS[@]}"; do


        if [ ! -d "$scanner_root" ]; then


            log "WARNING: Scanner directory does not exist:"

            log "$scanner_root"

            continue

        fi


        log "Scanning scanner:"

        log "$scanner_root"



        # -------------------------------------------------------------
        # Patient / subject level
        # -------------------------------------------------------------

        for patient_dir in "$scanner_root"/*/; do


            [ -d "$patient_dir" ] || continue


            # Ignore hidden directories such as .env.

            if [[ "$(basename "${patient_dir%/}")" == .* ]]; then

                continue

            fi



            # ---------------------------------------------------------
            # Study level
            # ---------------------------------------------------------

            for study_dir in "$patient_dir"/*/; do


                [ -d "$study_dir" ] || continue


                if [[ "$(basename "${study_dir%/}")" == .* ]]; then

                    continue

                fi


                study="${study_dir%/}"



                # -----------------------------------------------------
                # Only studies from the configured lookback period.
                # -----------------------------------------------------

                if ! study_is_recent "$study"; then


                    old_count=$((old_count + 1))

                    continue

                fi



                if ! is_known_study "$study"; then


                    recent_count=$((recent_count + 1))


                    inspect_study "$study" "initial"

                fi


            done

        done

    done



    touch "$INITIAL_SCAN_FILE"



    log "============================================================"

    log "INITIAL SCAN COMPLETE"

    log "Recent studies evaluated: $recent_count"

    log "Older studies skipped: $old_count"

    log "============================================================"

}



# =====================================================================
# 21. RUN INITIAL SCAN IF REQUIRED
# =====================================================================

if [ ! -f "$INITIAL_SCAN_FILE" ]; then


    initial_scan


else


    log "Initial scan already completed."

    log "Using existing listener state."

fi



# =====================================================================
# 22. CONTINUOUS MONITORING
# =====================================================================

log "============================================================"

log "CONTINUOUS MONITORING STARTED"

log "============================================================"


log "Lookback window: ${LOOKBACK_DAYS} days"

log "Polling interval: ${POLL_SECONDS} seconds"

log "Stability interval: ${STABILITY_SECONDS} seconds"

log "Stability checks: ${STABILITY_CHECKS}"

log "RUN_PIPELINE=${RUN_PIPELINE}"


log "Monitoring scanner directories:"


for scanner_root in "${SCANNER_DIRS[@]}"; do

    log "  $scanner_root"

done


log "============================================================"



# =====================================================================
# 23. CONTINUOUS LOOP
# =====================================================================

while true; do


    for scanner_root in "${SCANNER_DIRS[@]}"; do


        if [ ! -d "$scanner_root" ]; then


            log "WARNING: Scanner directory does not exist:"

            log "$scanner_root"

            continue

        fi



        for patient_dir in "$scanner_root"/*/; do


            [ -d "$patient_dir" ] || continue


            # Ignore hidden directories such as .env.

            if [[ "$(basename "${patient_dir%/}")" == .* ]]; then

                continue

            fi



            for study_dir in "$patient_dir"/*/; do


                [ -d "$study_dir" ] || continue


                if [[ "$(basename "${study_dir%/}")" == .* ]]; then

                    continue

                fi


                study="${study_dir%/}"



                # -----------------------------------------------------
                # Ignore studies outside the lookback window.
                # -----------------------------------------------------

                if ! study_is_recent "$study"; then

                    continue

                fi



                # -----------------------------------------------------
                # Only inspect previously unseen studies.
                # -----------------------------------------------------

                if ! is_known_study "$study"; then


                    inspect_study "$study" "new"

                fi


            done

        done

    done


    sleep "$POLL_SECONDS"

done