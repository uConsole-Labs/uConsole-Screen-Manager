#!/bin/bash
# Manual Test 12: DSI-anchor HDMI sleep/resume across T+17s monitor HPD.
#
# Usage:
#   bash tests/manual/12_dsi_anchor_hdmi_sleep.sh [case-b|case-a]
#     case-b (default): DSI ON -> HDMI OFF -> wait 25s (DSI ON) -> DSI OFF
#                       -> wait 5s -> DSI-anchor Resume (tests 2-stage flow)
#     case-a:           DSI ON -> HDMI OFF -> immediate DSI OFF -> wait 25s
#                       -> DSI-anchor Resume (tests immediate-off HPD safety)

set -euo pipefail

readonly MODE="${1:-case-b}"
readonly WAIT_HPD_SEC="${WAIT_HPD_SEC:-25}"
readonly WAIT_POST_DSI_OFF_SEC="${WAIT_POST_DSI_OFF_SEC:-5}"
readonly XERR="$HOME/.xsession-errors"

if [[ "$MODE" != "case-a" && "$MODE" != "case-b" ]]; then
  printf "Usage: bash %s [case-a|case-b]\n" "$0" >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/manual/lib_watchdog.sh
source "$SCRIPT_DIR/lib_watchdog.sh"

manual_init_log "12_dsi_anchor_hdmi_sleep_${MODE}"
manual_require_sudo

USM_WAS_ACTIVE=false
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
  local i=0
  local cur=""
  while (( i < 10 )); do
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

snapshot_state() {
  local label="$1"
  local dsi_en hdmi_en hdmi_sysfs hdmi_st hdmi_edid bl_pow
  dsi_en=$(get_out_enabled "DSI-2")
  hdmi_en=$(get_out_enabled "HDMI-A-1")
  hdmi_sysfs=$(find /sys/class/drm -maxdepth 1 -name "card*-HDMI-A-1" \
    | head -n 1 || true)
  hdmi_st="n/a"
  hdmi_edid="0"
  if [[ -n "$hdmi_sysfs" ]]; then
    hdmi_st=$(cat "$hdmi_sysfs/status" 2>/dev/null || echo "err")
    hdmi_edid=$(wc -c < "$hdmi_sysfs/edid" 2>/dev/null || echo "0")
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
Basic output|Failed to commit|wlr_swapchain|There are no outputs" || true
  )
  if [[ -z "$drm_hits" ]]; then
    printf "[PASS] Zero libliftoff / DRM / Swapchain errors found.\n"
    return 0
  fi
  printf "[FAIL] Found DRM / Swapchain errors:\n%s\n" "$drm_hits"
  return 1
}

test12_cleanup() {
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

trap test12_cleanup EXIT INT TERM

printf "=== Manual Test 12: DSI-Anchor HDMI Sleep/Resume (%s) ===\n" "$MODE"
printf "What this test checks:\n"
printf "  1. Pause usm.service temporarily and start the 120s safety timer.\n"
printf "  2. Enable DSI-2 alone, then turn OFF HDMI-A-1 via wlr-randr.\n"
if [[ "$MODE" == "case-a" ]]; then
  printf "  3. Turn OFF DSI-2 immediately, wait %ds across T+17s HPD.\n" \
    "$WAIT_HPD_SEC"
else
  printf "  3. Wait %ds with DSI-2 ON (T+17s HPD), then DSI-2 OFF (%ds).\n" \
    "$WAIT_HPD_SEC" "$WAIT_POST_DSI_OFF_SEC"
fi
printf "  4. Resume via DSI-2 anchor -> HDMI-A-1 ON -> DSI-2 OFF.\n"
printf "  5. Check ~/.xsession-errors for DRM / libliftoff / Swapchain.\n\n"

if ! wlr-randr >/dev/null 2>&1; then
  printf "[ERROR] wlr-randr cannot connect to Wayland compositor.\n" >&2
  exit 1
fi

manual_wait_enter "Step 1: Confirm HDMI is connected and ON (EXT mode)"

if systemctl --user is-active --quiet usm.service 2>/dev/null; then
  USM_WAS_ACTIVE=true
  log_ts "Pausing usm.service during isolated hardware test..."
  systemctl --user stop usm.service
  sleep 1
fi

manual_start_watchdog
snapshot_state "INITIAL"
manual_show_displays

log_ts "--- SLEEP Step 1: DSI-2 --on ---"
run_wlr "sleep-1-dsi-on" \
  --output DSI-2 --on --mode 720x1280 --transform 270 --pos 0,0 || true
wait_out_state "DSI-2" "yes" || exit 1

log_ts "--- SLEEP Step 2: HDMI-A-1 --off ---"
if [[ "$(get_out_enabled "HDMI-A-1")" == "yes" ]]; then
  run_wlr "sleep-2-hdmi-off" --output HDMI-A-1 --off || true
  if ! wait_out_state "HDMI-A-1" "no"; then
    log_ts "ABORT: HDMI-A-1 failed to turn off; keeping DSI-2 ON."
    exit 1
  fi
else
  log_ts "HDMI-A-1 already off."
fi
snapshot_state "AFTER-HDMI-OFF"

if [[ "$MODE" == "case-a" ]]; then
  log_ts "--- SLEEP Step 3 (case-a): Immediate DSI-2 --off ---"
  run_wlr "sleep-3-dsi-off" --output DSI-2 --off || true
  wait_out_state "DSI-2" "no" || exit 1
  watch_wait "$WAIT_HPD_SEC" "CASE-A-SLEEP"
else
  log_ts "--- SLEEP Step 3 (case-b): Wait ${WAIT_HPD_SEC}s with DSI-2 ON ---"
  watch_wait "$WAIT_HPD_SEC" "CASE-B-DSI-ANCHOR"
  if [[ "$(get_out_enabled "HDMI-A-1")" == "yes" ]]; then
    log_ts "OBSERVED: HDMI-A-1 auto-re-enabled by labwc during wait!"
  fi
  log_ts "--- SLEEP Step 4 (case-b): DSI-2 --off ---"
  run_wlr "sleep-4-dsi-off" --output DSI-2 --off || true
  wait_out_state "DSI-2" "no" || true
  watch_wait "$WAIT_POST_DSI_OFF_SEC" "CASE-B-POST-DSI-OFF"
fi

log_ts "--- RESUME Step 1: DSI-2 --on (safe anchor) ---"
run_wlr "resume-1-dsi-on" \
  --output DSI-2 --on --mode 720x1280 --transform 270 --pos 0,0 || true
wait_out_state "DSI-2" "yes" || exit 1

log_ts "--- RESUME Step 2/3: HDMI-A-1 --on ---"
if wlr-randr 2>/dev/null | grep -q "^HDMI-A-1"; then
  run_wlr "resume-3-hdmi-on" \
    --output HDMI-A-1 --on --preferred --transform normal --pos 1280,0 || true
  if wait_out_state "HDMI-A-1" "yes"; then
    log_ts "--- RESUME Step 4: EXT mode -> DSI-2 --off ---"
    run_wlr "resume-4-dsi-off" --output DSI-2 --off || true
    wait_out_state "DSI-2" "no" || true
  else
    log_ts "FALLBACK: HDMI-A-1 failed to wake; staying safely on DSI-2!"
  fi
else
  log_ts "HDMI-A-1 not detected in wlr-randr; staying on DSI-2."
fi

snapshot_state "FINAL"
manual_show_displays

manual_wait_pin_cancel \
  "Confirm display recovered (HDMI ON or safe DSI-2 fallback)."

if ! check_new_xerrors; then
  exit 1
fi

printf "\n[DONE] Manual Test 12 (%s) finished.\n" "$MODE"
