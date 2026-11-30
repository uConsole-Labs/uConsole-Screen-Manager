#!/bin/bash
# Manual Test 13: Test DRM sysfs status=off -> wait 25s -> status=detect
# while HDMI-A-1 CRTC vblank is still alive, to verify whether forcing
# connector disconnect avoids libliftoff0 0x333c EINVAL->EPERM deadlock.
#
# Usage:
#   bash tests/manual/13_hdmi_sysfs_off_detect_sleep.sh

set -euo pipefail

readonly WAIT_HPD_SEC="${WAIT_HPD_SEC:-25}"
readonly XERR="$HOME/.xsession-errors"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/manual/lib_watchdog.sh
source "$SCRIPT_DIR/lib_watchdog.sh"

manual_init_log "13_hdmi_sysfs_off_detect_sleep"
manual_require_sudo

USM_WAS_ACTIVE=false
HDMI_FORCED_OFF=false
HDMI_SYSFS=""
XERR_CHECKED=false
XERR_START=0
if [[ -f "$XERR" ]]; then
  XERR_START=$(wc -l < "$XERR")
fi

log_ts() {
  printf "[%s] %s\n" "$(date '+%Y-%m-%d %H:%M:%S')" "$1"
}

get_out_enabled() {
  local target="$1"
  wlr-randr 2>/dev/null | awk -v sc="$target" '
    $1 == sc { found = 1; next }
    found && $1 == "Enabled:" { print $2; exit }
  ' || true
}

wait_out_state() {
  local target="$1"
  local expected="$2"
  local max_polls="${3:-10}"
  local i=0
  local cur=""
  while (( i < max_polls )); do
    cur=$(get_out_enabled "$target")
    if [[ "$cur" == "$expected" ]]; then
      log_ts "  [VERIFY OK] $target Enabled=$cur"
      return 0
    fi
    sleep 0.2
    i=$((i + 1))
  done
  log_ts "  [VERIFY FAIL] $target expected=$expected actual=${cur:-missing}"
  return 1
}

wait_out_present() {
  local target="$1"
  local want_present="$2"
  local max_polls="${3:-20}"
  local i=0
  while (( i < max_polls )); do
    if wlr-randr 2>/dev/null | grep -q "^${target} "; then
      if [[ "$want_present" == "yes" ]]; then
        log_ts "  [VERIFY OK] $target appeared in wlr-randr"
        return 0
      fi
    else
      if [[ "$want_present" == "no" ]]; then
        log_ts "  [VERIFY OK] $target disappeared from wlr-randr"
        return 0
      fi
    fi
    sleep 0.4
    i=$((i + 1))
  done
  log_ts "  [VERIFY FAIL] $target present expected=$want_present"
  return 1
}

snapshot_state() {
  local label="$1"
  local dsi_en hdmi_en hdmi_st hdmi_edid bl_pow
  dsi_en=$(get_out_enabled "DSI-2")
  hdmi_en=$(get_out_enabled "HDMI-A-1")
  hdmi_st="n/a"
  hdmi_edid="0"
  if [[ -n "$HDMI_SYSFS" ]]; then
    hdmi_st=$(cat "$HDMI_SYSFS/status" 2>/dev/null || echo "err")
    hdmi_edid=$(wc -c < "$HDMI_SYSFS/edid" 2>/dev/null || echo "0")
  fi
  bl_pow=$(cat /sys/class/backlight/*/bl_power 2>/dev/null \
    | head -n 1 || echo "n/a")
  log_ts "STATE [$label] DSI-2=${dsi_en:-missing} HDMI-A-1=${hdmi_en:-missing} \
drm_hdmi=${hdmi_st}(edid=${hdmi_edid}) bl_power=${bl_pow}"
}

run_wlr() {
  local desc="$1"
  shift
  local out=""
  local rc=0
  log_ts "CMD [$desc]: wlr-randr $*"
  out=$(wlr-randr "$@" 2>&1) || rc=$?
  log_ts "  rc=$rc${out:+ output=$out}"
  return "$rc"
}

restore_hdmi_detect() {
  if [[ "$HDMI_FORCED_OFF" == "true" && -n "$HDMI_SYSFS" ]]; then
    log_ts "SYSFS: Writing 'detect' -> $HDMI_SYSFS/status"
    printf "detect\n" | sudo -n tee "$HDMI_SYSFS/status" >/dev/null || true
    HDMI_FORCED_OFF=false
  fi
}

watch_wait() {
  local total_sec="$1"
  local tag="$2"
  local elapsed=0
  log_ts "WAIT [$tag]: sleeping ${total_sec}s (sampling every 5s)..."
  while (( elapsed < total_sec )); do
    sleep 5
    elapsed=$((elapsed + 5))
    snapshot_state "${tag} T+${elapsed}s"
  done
}

check_new_xerrors() {
  XERR_CHECKED=true
  printf "\n--- Checking ~/.xsession-errors (since line %d) ---\n" "$XERR_START"
  if [[ ! -f "$XERR" ]]; then
    printf "[INFO] No %s found.\n" "$XERR"
    return 0
  fi
  local drm_hits=""
  drm_hits=$(
    tail -n +"$((XERR_START + 1))" "$XERR" 2>/dev/null \
      | grep -E "ERROR|libliftoff|drmCrtcGetSequence|Swapchain|\
Basic output|Failed to commit|Failed to disable CRTC|wlr_swapchain" || true
  )
  if [[ -z "$drm_hits" ]]; then
    printf "[PASS] Zero libliftoff / DRM / Swapchain errors found.\n"
    return 0
  fi
  printf "[FAIL] Found DRM / Swapchain errors:\n%s\n" "$drm_hits"
  return 1
}

test13_cleanup() {
  restore_hdmi_detect
  if wlr-randr >/dev/null 2>&1; then
    local dsi_en hdmi_en
    dsi_en=$(get_out_enabled "DSI-2")
    hdmi_en=$(get_out_enabled "HDMI-A-1")
    if [[ "$dsi_en" != "yes" && "$hdmi_en" != "yes" ]]; then
      log_ts "SAFETY: No active screen! Enabling DSI-2 alone..."
      wlr-randr --output DSI-2 --on --mode 720x1280 \
        --transform 270 --pos 0,0 >/dev/null 2>&1 || true
    fi
  else
    log_ts "CRITICAL: Wayland compositor unreachable!"
  fi
  if [[ "$XERR_CHECKED" != "true" ]]; then
    check_new_xerrors || true
  fi
  if [[ "$USM_WAS_ACTIVE" == "true" ]]; then
    USM_WAS_ACTIVE=false
    log_ts "Restarting usm.service..."
    systemctl --user start usm.service >/dev/null 2>&1 || true
  fi
  manual_cleanup
}

trap test13_cleanup EXIT INT TERM

HDMI_SYSFS=$(find /sys/class/drm -maxdepth 1 -name "card*-HDMI-A-1" \
  | head -n 1 || true)
if [[ -z "$HDMI_SYSFS" || ! -f "$HDMI_SYSFS/status" ]]; then
  printf "[ERROR] Could not find /sys/class/drm/card*-HDMI-A-1/status.\n" >&2
  exit 1
fi

if ! wlr-randr >/dev/null 2>&1; then
  printf "[ERROR] wlr-randr cannot connect to Wayland compositor.\n" >&2
  exit 1
fi

printf "=== Manual Test 13: HDMI Sysfs status=off -> detect Sleep Test ===\n"
printf "Target sysfs: %s/status\n" "$HDMI_SYSFS"
printf "What this test checks:\n"
printf "  1. Pause usm.service temporarily and start the 120s safety timer.\n"
printf "  2. Enable DSI-2 anchor while HDMI-A-1 is still ON (vblank alive).\n"
printf "  3. Write 'off' to HDMI-A-1/status so wlroots runs dealloc_crtc.\n"
printf "  4. Turn OFF DSI-2 (both screens OFF) and wait %ds (past T+17s).\n" \
  "$WAIT_HPD_SEC"
printf "  5. Write 'detect' to HDMI-A-1/status, wake HDMI, turn DSI-2 OFF.\n"
printf "  6. Check ~/.xsession-errors for DRM / libliftoff / Swapchain.\n\n"

manual_wait_enter "Step 1: Confirm HDMI is connected and ON (EXT mode)"

if [[ "$(get_out_enabled "HDMI-A-1")" != "yes" ]]; then
  printf "[ERROR] HDMI-A-1 is not currently Enabled: yes. Aborting.\n" >&2
  exit 1
fi

if systemctl --user is-active --quiet usm.service 2>/dev/null; then
  USM_WAS_ACTIVE=true
  log_ts "Pausing usm.service during isolated hardware test..."
  systemctl --user stop usm.service
  sleep 1
fi

manual_start_watchdog
snapshot_state "INITIAL"
manual_show_displays

log_ts "--- SLEEP Step 1: Enable DSI-2 anchor (while HDMI-A-1 is ON) ---"
run_wlr "sleep-1-dsi-on" \
  --output DSI-2 --on --mode 720x1280 --transform 270 --pos 0,0 || true
wait_out_state "DSI-2" "yes" || exit 1

log_ts "--- SLEEP Step 2: Force HDMI-A-1/status = off ---"
log_ts "SYSFS: Writing 'off' -> $HDMI_SYSFS/status"
printf "off\n" | sudo -n tee "$HDMI_SYSFS/status" >/dev/null
HDMI_FORCED_OFF=true
wait_out_present "HDMI-A-1" "no" 20 || true
snapshot_state "AFTER-SYSFS-OFF"

log_ts "--- SLEEP Step 3: Turn OFF DSI-2 (both screens OFF) ---"
run_wlr "sleep-3-dsi-off" --output DSI-2 --off || true
wait_out_state "DSI-2" "no" || true
watch_wait "$WAIT_HPD_SEC" "SYSFS-OFF-SLEEP"

log_ts "--- RESUME Step 1: Restore HDMI-A-1/status = detect ---"
restore_hdmi_detect
if wait_out_present "HDMI-A-1" "yes" 25; then
  sleep 1
  if [[ "$(get_out_enabled "HDMI-A-1")" == "yes" ]]; then
    log_ts "OBSERVED: labwc auto-enabled HDMI-A-1 on detect!"
  else
    log_ts "--- RESUME Step 2: Enabling HDMI-A-1 via wlr-randr ---"
    run_wlr "resume-hdmi-on" \
      --output HDMI-A-1 --on --preferred --transform normal --pos 1280,0 || true
    wait_out_state "HDMI-A-1" "yes" 15 || true
  fi
fi

if [[ "$(get_out_enabled "HDMI-A-1")" == "yes" ]]; then
  if [[ "$(get_out_enabled "DSI-2")" == "yes" ]]; then
    log_ts "--- RESUME Step 3: EXT mode -> DSI-2 --off ---"
    run_wlr "resume-dsi-off" --output DSI-2 --off || true
    wait_out_state "DSI-2" "no" || true
  fi
else
  log_ts "FALLBACK: HDMI-A-1 did not wake; enabling DSI-2 safely..."
  run_wlr "fallback-dsi-on" \
    --output DSI-2 --on --mode 720x1280 --transform 270 --pos 0,0 || true
  wait_out_state "DSI-2" "yes" || true
fi

snapshot_state "FINAL"
manual_show_displays

manual_wait_pin_cancel \
  "Confirm display recovered (HDMI ON or safe DSI-2 fallback)."

if ! check_new_xerrors; then
  exit 1
fi

printf "\n[DONE] Manual Test 13 finished.\n"
