#!/usr/bin/env bash
# Keep HiveOS GPU consumers out of the bootstrap window, free the nvidia module
# chain for the V67 bootstrap, and always restore anything stopped here.
set -u -o pipefail

readonly work="${CMP90_WORK_DIR:-/usr/local/lib/cmp90hx-persistent}"
readonly batch="${CMP90_BATCH_SCRIPT:-${work}/cmp90hx-batch.sh}"
readonly status="${CMP90_DEFER_STATUS_FILE:-/run/cmp90hx-persistent.status}"
readonly min_boot_seconds="${CMP90_MIN_BOOT_SECONDS:-0}"
readonly dm_wait_seconds="${CMP90_DM_WAIT_SECONDS:-30}"
readonly -a deferred_units=(hive.service os-core.service)
# Units that may hold an nvidia_drm fd under nvidia_drm.modeset=1 and must be
# stopped before the nvidia module chain can be unloaded. display-manager.service
# is the standard alias on most distributions; the concrete names cover distros
# without the alias. Anything stopped this way is restarted by restore_services
# once the batch finishes.
readonly -a drm_holder_units=(
    display-manager.service
    sddm.service gdm.service gdm3.service
    lightdm.service lxdm.service xdm.service
    plymouth-quit.service
)
declare -a restore_units=()

log() {
    printf '%s cmp90hx-persistent: %s\n' "$(date -Is)" "$*" | tee -a "${status}"
}

unit_exists() {
    [[ "$(systemctl show --property=LoadState --value "$1" 2>/dev/null || true)" != not-found ]]
}

wait_for_boot_age() {
    local uptime_seconds wait_seconds
    [[ "${min_boot_seconds}" =~ ^[0-9]+$ ]] || {
        log 'FAIL invalid minimum boot age'
        exit 2
    }
    uptime_seconds="$(awk '{print int($1)}' /proc/uptime)"
    if (( uptime_seconds < min_boot_seconds )); then
        wait_seconds=$((min_boot_seconds - uptime_seconds))
        log "waiting ${wait_seconds}s for candidate-load boot timing"
        sleep "${wait_seconds}"
    fi
}

preflight_stock_driver() {
    local deadline=$((SECONDS + 180)) expected_count output bdf all_online
    local -a cmp90_bdfs=()
    mapfile -t cmp90_bdfs < <(for path in /sys/bus/pci/devices/*; do
        [[ -r "${path}/vendor" && -r "${path}/device" ]] || continue
        [[ "$(<"${path}/vendor")" == 0x10de &&
           "$(<"${path}/device")" == 0x220d &&
           "$(<"${path}/subsystem_vendor")" == 0x10de &&
           "$(<"${path}/subsystem_device")" == 0x1555 ]] || continue
        basename "${path}"
    done | sort -V)
    expected_count="${#cmp90_bdfs[@]}"
    (( expected_count > 0 )) || {
        log 'FAIL no supported CMP90HX GPUs discovered during stock preflight'
        return 1
    }

    # This happens only while the unmodified, on-disk vendor driver is active.
    # It establishes the observed GSP timing prerequisite before any candidate
    # module is inserted; no candidate-stage RM query is performed.
    modprobe nvidia 2>/dev/null || true
    log "stock-driver preflight waiting for ${expected_count} CMP90HX GPU(s)"
    while (( SECONDS < deadline )); do
        if output="$(timeout 15 nvidia-smi --query-gpu=pci.bus_id --format=csv,noheader 2>/dev/null)"; then
            all_online=1
            for bdf in "${cmp90_bdfs[@]}"; do
                if ! grep -Fqx "00000000:${bdf#0000:}" <<<"${output}" &&
                   ! grep -Fqx "${bdf}" <<<"${output}"; then
                    all_online=0
                    break
                fi
            done
            if (( all_online == 1 )); then
                log "stock-driver preflight complete (${expected_count} CMP90HX GPU(s))"
                return 0
            fi
        fi
        sleep 2
    done
    log 'FAIL stock-driver preflight did not enumerate every CMP90HX GPU'
    return 1
}

restore_services() {
    local code="$?" index unit
    trap - EXIT HUP INT TERM
    for (( index=${#restore_units[@]} - 1; index >= 0; index-- )); do
        unit="${restore_units[index]}"
        if systemctl start --no-block "${unit}"; then
            log "restored ${unit}"
        else
            log "WARN could not restore ${unit}"
        fi
    done
    exit "${code}"
}

nvidia_modules_loaded() {
    local module
    for module in nvidia nvidia_modeset nvidia_drm nvidia_uvm; do
        [[ -d "/sys/module/${module}" ]] && return 0
    done
    return 1
}

stop_running_drm_holders() {
    local unit
    for unit in "${drm_holder_units[@]}"; do
        unit_exists "${unit}" || continue
        systemctl is-active --quiet "${unit}" || continue
        log "stopping DRM holder ${unit} for nvidia module unload"
        if systemctl stop "${unit}"; then
            restore_units+=("${unit}")
        else
            log "WARN could not stop ${unit}"
        fi
    done
}

# The display manager is deliberately NOT ordered behind this service; it
# starts on its normal schedule and the bootstrap runs in parallel. To close
# the race against a display manager that is still starting, wait here until
# every enabled display manager has settled (bounded, so headless and slow
# boots are not blocked either).
wait_display_manager_settle() {
    local -a wanted=()
    local unit deadline settled
    [[ "${dm_wait_seconds}" =~ ^[0-9]+$ ]] || {
        log 'FAIL invalid display-manager settle seconds'
        exit 2
    }
    for unit in "${drm_holder_units[@]}"; do
        [[ "${unit}" == plymouth-quit.service ]] && continue
        unit_exists "${unit}" || continue
        if systemctl is-enabled --quiet "${unit}" 2>/dev/null ||
           systemctl is-active --quiet "${unit}"; then
            wanted+=("${unit}")
        fi
    done
    (( ${#wanted[@]} > 0 )) || return 0
    deadline=$((SECONDS + dm_wait_seconds))
    while (( SECONDS < deadline )); do
        settled=1
        for unit in "${wanted[@]}"; do
            systemctl is-active --quiet "${unit}" || settled=0
        done
        (( settled == 1 )) && return 0
        sleep 1
    done
    log "WARN display manager did not settle within ${dm_wait_seconds}s; continuing"
}

try_unload_nvidia() {
    local module
    pkill -x nvidia-smi 2>/dev/null || true
    systemctl stop nvidia-persistenced.service nvidia-powerd.service 2>/dev/null || true
    for module in nvidia_uvm nvidia_drm nvidia_modeset nvidia; do
        modprobe -r "${module}" 2>/dev/null || true
    done
    ! nvidia_modules_loaded
}

# Free the nvidia module chain right before the batch. The unload attempt
# itself is the judge: when the display runs on another GPU (CMP90HX rigs are
# displayless, so this is the common desktop case) the chain releases with the
# desktop untouched and no display manager is ever stopped. Only a chain that
# stays pinned -- display driven by an NVIDIA card, or stray holders such as
# plymouthd -- stops the DRM holder units, which restore_services brings back.
release_nvidia_chain() {
    local attempt
    for attempt in $(seq 1 10); do
        if try_unload_nvidia; then
            log "nvidia module chain released"
            return 0
        fi
        log "nvidia module chain still pinned (attempt ${attempt}); stopping DRM holders and stray plymouthd"
        stop_running_drm_holders
        pkill -x plymouthd 2>/dev/null || true
        sleep 2
    done
    log 'WARN could not release the nvidia module chain; continuing'
    return 0
}

: >"${status}"
[[ -x "${batch}" ]] || { log "FAIL missing batch script ${batch}"; exit 1; }

wait_for_boot_age

for unit in "${deferred_units[@]}"; do
    unit_exists "${unit}" || continue
    if systemctl is-enabled --quiet "${unit}" 2>/dev/null ||
       systemctl is-active --quiet "${unit}"; then
        restore_units+=("${unit}")
    fi
    if systemctl is-active --quiet "${unit}"; then
        log "stopping active GPU consumer ${unit}"
        if systemctl stop "${unit}"; then
            :
        else
            log "WARN could not stop ${unit}; continuing because service ordering still applies"
        fi
    fi
done

trap restore_services EXIT HUP INT TERM

wait_display_manager_settle
preflight_stock_driver || exit 1
release_nvidia_chain
"${batch}"
