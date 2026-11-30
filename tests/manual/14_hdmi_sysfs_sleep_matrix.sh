#!/bin/bash
# Manual Test 14: Automated HDMI sysfs status=off -> detect sleep matrix.
#
# Runs 8 automatic rounds across 3 test cases (press Enter once at start,
# enter 4-digit PIN once at end; watchdog refreshes after each verified wake):
#   TC1 (single + DSI anchor):      4 rounds (5s, 18s, 25s, 65s)
#   TC2 (dual + post-wake wlr-randr): 2 rounds (5s, 25s)
#   TC3 (single, NO DSI anchor):    2 rounds (5s, 25s)
#
# Usage:
#   bash tests/manual/14_hdmi_sysfs_sleep_matrix.sh [all|tc1|tc2|tc3]

set -euo pipefail

readonly TARGET_TC="${1:-all}"
case "$TARGET_TC" in
  all|tc1|tc2|tc3) ;;
  *)
    printf "Usage: bash %s [all|tc1|tc2|tc3]\n" "$0" >&2
    exit 1
    ;;
esac

readonly XERR="$HOME/.xsession-errors"
readonly TC1_TIMEOUTS=(5 18 25 65)
readonly TC2_TIMEOUTS=(5 25)
readonly TC3_TIMEOUTS=(5 25)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/manual/lib_watchdog.sh
source "$SCRIPT_DIR/lib_watchdog.sh"

manual_init_log "14_hdmi_sysfs_sleep_matrix_${TARGET_TC}"
manual_require_sudo

USM_WAS_ACTIVE=false
HDMI_FORCED_OFF=false
HDMI_SYSFS=""
XERR_CHECKED=false
XERR_START=0
FAIL_COUNT=0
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
  local max_polls="${3:-15}"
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
  local max_polls="${3:-25}"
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
  local dsi_en hdmi_en noop_present hdmi_st hdmi_edid bl_pow
  dsi_en=$(get_out_enabled "DSI-2")
  hdmi_en=$(get_out_enabled "HDMI-A-1")
  noop_present="no"
  if wlr-randr 2>/dev/null | grep -q "^NOOP-"; then
    noop_present="yes"
  fi
  hdmi_st="n/a"
  hdmi_edid="0"
  if [[ -n "$HDMI_SYSFS" ]]; then
    hdmi_st=$(cat "$HDMI_SYSFS/status" 2>/dev/null || echo "err")
    hdmi_edid=$(wc -c < "$HDMI_SYSFS/edid" 2>/dev/null || echo "0")
  fi
  bl_pow=$(cat /sys/class/backlight/*/bl_power 2>/dev/null \
    | head -n 1 || echo "n/a")
  log_ts "STATE [$label] DSI-2=${dsi_en:-missing} HDMI-A-1=${hdmi_en:-missing} \
NOOP=${noop_present} drm_hdmi=${hdmi_st}(edid=${hdmi_edid}) bl=${bl_pow}"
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

force_hdmi_off() {
  log_ts "SYSFS: Writing 'off' -> $HDMI_SYSFS/status"
  printf "off\n" | sudo -n tee "$HDMI_SYSFS/status" >/dev/null
  HDMI_FORCED_OFF=true
}

restore_hdmi_detect() {
  if [[ "$HDMI_FORCED_OFF" == "true" && -n "$HDMI_SYSFS" ]]; then
    log_ts "SYSFS: Writing 'detect' -> $HDMI_SYSFS/status"
    printf "detect\n" | sudo -n tee "$HDMI_SYSFS/status" >/dev/null || true
    HDMI_FORCED_OFF=false
  fi
}

refresh_watchdog() {
  local tag="$1"
  if ! wlr-randr >/dev/null 2>&1; then
    log_ts "CRITICAL: Wayland unreachable; NOT refreshing watchdog ($tag)."
    return 1
  fi
  manual_stop_watchdog
  manual_start_watchdog
  log_ts "Watchdog refreshed (120s) after $tag."
}

watch_wait() {
  local total_sec="$1"
  local tag="$2"
  local elapsed=0
  local step=0
  log_ts "WAIT [$tag]: sleeping ${total_sec}s..."
  while (( elapsed < total_sec )); do
    step=$((total_sec - elapsed))
    if (( step > 5 )); then
      step=5
    fi
    sleep "$step"
    elapsed=$((elapsed + step))
    snapshot_state "${tag} T+${elapsed}s"
  done
}

xerr_line_count() {
  if [[ -f "$XERR" ]]; then
    wc -l < "$XERR"
  else
    printf "0\n"
  fi
}

check_xerrors_since() {
  local start_line="$1"
  local label="$2"
  if [[ ! -f "$XERR" ]]; then
    return 0
  fi
  local drm_hits=""
  drm_hits=$(
    tail -n +"$((start_line + 1))" "$XERR" 2>/dev/null \
      | grep -E "ERROR|libliftoff|drmCrtcGetSequence|Swapchain|\
Basic output|Failed to commit|Failed to disable CRTC|wlr_swapchain" || true
  )
  if [[ -z "$drm_hits" ]]; then
    log_ts "[PASS] $label: 0 DRM/libliftoff/Swapchain errors."
    return 0
  fi
  log_ts "[FAIL] $label: found DRM/Swapchain errors:"
  printf "%s\n" "$drm_hits"
  FAIL_COUNT=$((FAIL_COUNT + 1))
  return 1
}

run_tc1_round() {
  local round="$1"
  local wait_sec="$2"
  local tag="TC1-R${round}-${wait_sec}s"
  local err_mark
  err_mark=$(xerr_line_count)

  log_ts "=== $tag: single + DSI anchor (wait ${wait_sec}s) ==="
  run_wlr "${tag}-dsi-on" \
    --output DSI-2 --on --mode 720x1280 --transform 270 --pos 0,0 || true
  wait_out_state "DSI-2" "yes" || return 1

  force_hdmi_off
  wait_out_present "HDMI-A-1" "no" 25 || return 1
  snapshot_state "${tag}-AFTER-OFF"

  run_wlr "${tag}-dsi-off" --output DSI-2 --off || true
  wait_out_state "DSI-2" "no" || return 1
  watch_wait "$wait_sec" "$tag"

  restore_hdmi_detect
  wait_out_present "HDMI-A-1" "yes" 30 || return 1
  sleep 1
  if [[ "$(get_out_enabled "HDMI-A-1")" != "yes" ]]; then
    run_wlr "${tag}-hdmi-on" \
      --output HDMI-A-1 --on --preferred --transform normal --pos 1280,0 || true
  fi
  wait_out_state "HDMI-A-1" "yes" 15 || return 1
  if [[ "$(get_out_enabled "DSI-2")" == "yes" ]]; then
    run_wlr "${tag}-dsi-off-post" --output DSI-2 --off || true
    wait_out_state "DSI-2" "no" || return 1
  fi
  snapshot_state "${tag}-DONE"
  check_xerrors_since "$err_mark" "$tag" || true
  refresh_watchdog "$tag"
}

run_tc2_round() {
  local round="$1"
  local wait_sec="$2"
  local tag="TC2-R${round}-${wait_sec}s"
  local err_mark
  err_mark=$(xerr_line_count)

  log_ts "=== $tag: dual + post-wake wlr-randr (wait ${wait_sec}s) ==="
  if [[ "$(get_out_enabled "DSI-2")" != "yes" ]]; then
    run_wlr "${tag}-prep-dsi-on" \
      --output DSI-2 --on --mode 720x1280 --transform 270 --pos 0,0 || true
    wait_out_state "DSI-2" "yes" || return 1
  fi
  wait_out_state "HDMI-A-1" "yes" 15 || return 1
  snapshot_state "${tag}-DUAL-INIT"

  force_hdmi_off
  wait_out_present "HDMI-A-1" "no" 25 || return 1
  run_wlr "${tag}-dsi-off" --output DSI-2 --off || true
  wait_out_state "DSI-2" "no" || return 1
  watch_wait "$wait_sec" "$tag"

  restore_hdmi_detect
  wait_out_present "HDMI-A-1" "yes" 30 || return 1
  sleep 1
  run_wlr "${tag}-wake-hdmi" \
    --output HDMI-A-1 --on --preferred --transform normal --pos 1280,0 || true
  wait_out_state "HDMI-A-1" "yes" 15 || return 1
  run_wlr "${tag}-wake-dsi" \
    --output DSI-2 --on --mode 720x1280 --transform 270 --pos 0,0 || true
  wait_out_state "DSI-2" "yes" 15 || return 1
  snapshot_state "${tag}-DUAL-DONE"
  check_xerrors_since "$err_mark" "$tag" || true
  refresh_watchdog "$tag"
}

run_tc3_round() {
  local round="$1"
  local wait_sec="$2"
  local tag="TC3-R${round}-${wait_sec}s"
  local err_mark
  err_mark=$(xerr_line_count)

  log_ts "=== $tag: single NO DSI anchor (wait ${wait_sec}s) ==="
  if [[ "$(get_out_enabled "DSI-2")" == "yes" ]]; then
    run_wlr "${tag}-prep-dsi-off" --output DSI-2 --off || true
    wait_out_state "DSI-2" "no" || return 1
  fi
  wait_out_state "HDMI-A-1" "yes" 15 || return 1
  snapshot_state "${tag}-INIT"

  force_hdmi_off
  wait_out_present "HDMI-A-1" "no" 25 || return 1
  snapshot_state "${tag}-AFTER-OFF"
  watch_wait "$wait_sec" "$tag"

  restore_hdmi_detect
  wait_out_present "HDMI-A-1" "yes" 30 || return 1
  sleep 1
  if [[ "$(get_out_enabled "HDMI-A-1")" != "yes" ]]; then
    run_wlr "${tag}-hdmi-on" \
      --output HDMI-A-1 --on --preferred --transform normal --pos 1280,0 || true
  fi
  wait_out_state "HDMI-A-1" "yes" 15 || return 1
  wait_out_state "DSI-2" "no" 10 || return 1
  snapshot_state "${tag}-DONE"
  check_xerrors_since "$err_mark" "$tag" || true
  refresh_watchdog "$tag"
}

test14_cleanup() {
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
    XERR_CHECKED=true
    check_xerrors_since "$XERR_START" "FINAL-CLEANUP" || true
  fi
  if [[ "$USM_WAS_ACTIVE" == "true" ]]; then
    USM_WAS_ACTIVE=false
    log_ts "Restarting usm.service..."
    systemctl --user start usm.service >/dev/null 2>&1 || true
  fi
  manual_cleanup
}

trap test14_cleanup EXIT INT TERM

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

printf "=== Manual Test 14: Automated HDMI Sysfs Sleep Matrix (%s) ===\n" \
  "$TARGET_TC"
printf "Target sysfs: %s/status\n" "$HDMI_SYSFS"
printf "Selected scope (fully automatic after Enter):\n"
if [[ "$TARGET_TC" == "all" || "$TARGET_TC" == "tc1" ]]; then
  printf "  TC1 (single + DSI anchor):       4 rounds (5s, 18s, 25s, 65s)\n"
fi
if [[ "$TARGET_TC" == "all" || "$TARGET_TC" == "tc2" ]]; then
  printf "  TC2 (dual + post-wake wlr-randr): 2 rounds (5s, 25s)\n"
fi
if [[ "$TARGET_TC" == "all" || "$TARGET_TC" == "tc3" ]]; then
  printf "  TC3 (single, NO DSI anchor):     2 rounds (5s, 25s)\n"
fi
printf "Watchdog refreshes (120s) after each verified wake.\n\n"

manual_wait_enter "Confirm HDMI is connected and ON (EXT mode) to start"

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

if [[ "$TARGET_TC" == "all" || "$TARGET_TC" == "tc1" ]]; then
  r=1
  for sec in "${TC1_TIMEOUTS[@]}"; do
    run_tc1_round "$r" "$sec"
    r=$((r + 1))
  done
fi

if [[ "$TARGET_TC" == "all" || "$TARGET_TC" == "tc2" ]]; then
  r=1
  for sec in "${TC2_TIMEOUTS[@]}"; do
    run_tc2_round "$r" "$sec"
    r=$((r + 1))
  done
fi

if [[ "$TARGET_TC" == "all" || "$TARGET_TC" == "tc3" ]]; then
  r=1
  for sec in "${TC3_TIMEOUTS[@]}"; do
    run_tc3_round "$r" "$sec"
    r=$((r + 1))
  done
fi

snapshot_state "FINAL"
manual_show_displays

manual_wait_pin_cancel \
  "Test 14 ($TARGET_TC) completed! Confirm HDMI is ON and type PIN."

XERR_CHECKED=true
check_xerrors_since "$XERR_START" "FULL-RUN" || true

if (( FAIL_COUNT > 0 )); then
  printf "\n[FAIL] Manual Test 14 (%s) finished with %d error block(s).\n" \
    "$TARGET_TC" "$FAIL_COUNT"
  exit 1
fi
printf "\n[DONE] Manual Test 14 (%s) PASSED (0 DRM errors).\n" "$TARGET_TC"
