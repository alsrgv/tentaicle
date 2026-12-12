#!/usr/bin/env bash

tentaicle=${TENTAICLE_BIN:-tentaicle}
machine=${TENTAICLE_MACHINE:-}
connect_flags=()
if [[ ${TENTAICLE_NEW_SESSION:-} == 1 ]]; then
    connect_flags+=(--new)
fi

pause_after_error() {
    if [[ -t 0 ]]; then
        read -r -p 'Press Enter to close this pane. ' _
    fi
}

if ! command -v "$tentaicle" >/dev/null; then
    printf 'Install tentaicle on PATH or set TENTAICLE_BIN to its full path.\n' >&2
    pause_after_error
    exit 127
fi

if [[ -z $machine ]]; then
    if ! inventory=$("$tentaicle" machines); then
        printf 'Run tentaicle login in a local terminal if this device needs approval.\n' >&2
        pause_after_error
        exit 1
    fi

    available=()
    # The CLI prints tab-separated machine name, status, and mode.
    while IFS=$'\t' read -r name status mode; do
        if [[ $status == online && $mode == terminal ]]; then
            available+=("$name")
        fi
    done <<< "$inventory"

    if (( ${#available[@]} == 0 )); then
        printf '%s\n\nNo idle remote terminals.\n' "$inventory"
        pause_after_error
        exit 1
    fi

    PS3='Remote number (Ctrl-D to cancel): '
    select machine in "${available[@]}"; do
        if [[ -n $machine ]]; then
            break
        fi
        printf 'Choose a number from the list.\n' >&2
    done
    [[ -n $machine ]] || exit 0
fi

if [[ -n ${HERDR_PANE_ID:-} ]]; then
    herdr=${HERDR_BIN_PATH:-herdr}
    name=${TENTAICLE_HERDR_NAME:-$machine}
    "$herdr" pane report-metadata "$HERDR_PANE_ID" \
        --source tentaicle.remote --display-agent "$name" >/dev/null 2>&1 || true
    if [[ -n ${TENTAICLE_HERDR_NAME:-} && -n ${HERDR_TAB_ID:-} ]]; then
        "$herdr" tab rename "$HERDR_TAB_ID" "$name" >/dev/null 2>&1 ||
            printf 'Could not rename the Herdr tab to %s.\n' "$name" >&2
    fi
    if [[ ${#connect_flags[@]} == 0 && -z ${HERDR_AGENT:-} ]] &&
        hint=$("$tentaicle" sessions --agent-type -- "$machine" 2>/dev/null); then
        export HERDR_AGENT="$hint"
    fi
fi

"$tentaicle" connect "${connect_flags[@]}" -- "$machine"
status=$?
if (( status != 0 )); then
    pause_after_error
fi
exit "$status"
