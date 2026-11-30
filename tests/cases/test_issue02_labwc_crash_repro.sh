#!/bin/bash
# TDD suite for ISSUE_02_01:
#   - Plan B anti-crash hardening under non-atomic labwc HDMI CRTC deadlock
#   - Fail-fast on compositor disconnect
#   - Opt-in USM_HDMI_IDLE_MODE="sysfs-off" sleep/wake/unplug/stale recovery

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib/sandbox.sh
source "$SCRIPT_DIR/../lib/sandbox.sh"
# shellcheck source=tests/lib/assert.sh
source "$SCRIPT_DIR/../lib/assert.sh"

trap sandbox_cleanup EXIT

# T1: 1:1 repro of 2026-11-27 18:59:34 -> 19:15:24 (HDMI CRTC deadlock +
#     screen-switch wake must recover DSI-2 without crashing labwc).
sandbox_init "hw_hp_e27u_g4.env"
sandbox_set_conf "USM_HDMI_IDLE_MODE" "enable"
bash "$USM_CLI" idle-off >/dev/null
assert_file_exists "$USM_RUN_DIR_OVERRIDE/idle_off.lock" \
  "T1: idle-off created lock"

sandbox_set_mock_var "wlr.env" "WLR_HDMI_ENABLED" "no"
sandbox_set_mock_var "wlr.env" "WLR_HDMI_CRTC_DEADLOCK" "true"
sandbox_set_mock_var "wlr.env" "WLR_LABWC_CRASH_ON_ZERO_OUTPUT" "true"

rc=0
bash "$USM_CLI" screen-switch >/dev/null 2>&1 || rc=$?
assert_eq "0" "$rc" "T1: screen-switch recovered DSI-2 cleanly"
assert_file_not_contains "$USM_MOCK_STATE_DIR/wlr.env" \
  'WLR_COMPOSITOR_CRASHED="true"' "T1: labwc did NOT crash"
assert_file_contains "$USM_MOCK_STATE_DIR/wlr.env" \
  'WLR_DSI_ENABLED="yes"' "T1: DSI-2 remained enabled"
assert_eq "0" \
  "$(cat "$USM_SYSFS_ROOT/class/backlight/backlight@0/bl_power")" \
  "T1: DSI-2 backlight power is ON (0)"
assert_file_not_exists "$USM_RUN_DIR_OVERRIDE/idle_off.lock" \
  "T1: idle_off.lock cleared after DSI-2 recovery"
sandbox_cleanup

# T2: Direct cmd_screen_int under HDMI deadlock never executes DSI-2 --off.
sandbox_init "hw_hp_e27u_g4.env"
sandbox_set_mock_var "wlr.env" "WLR_DSI_ENABLED" "no"
sandbox_set_mock_var "wlr.env" "WLR_HDMI_ENABLED" "yes"
sandbox_set_mock_var "wlr.env" "WLR_HDMI_CRTC_DEADLOCK" "true"
sandbox_set_mock_var "wlr.env" "WLR_LABWC_CRASH_ON_ZERO_OUTPUT" "true"

rc=0
bash "$USM_CLI" screen-int >/dev/null 2>&1 || rc=$?
assert_eq "0" "$rc" "T2: screen-int succeeded via DSI-2 state verify"
assert_file_not_contains "$USM_MOCK_STATE_DIR/wlr.env" \
  'WLR_COMPOSITOR_CRASHED="true"' "T2: labwc did NOT crash"
assert_file_not_contains "$USM_MOCK_LOG" "wlr-randr --output DSI-2 --off" \
  "T2: never executed destructive DSI-2 --off"
assert_file_contains "$USM_MOCK_STATE_DIR/wlr.env" \
  'WLR_DSI_ENABLED="yes"' "T2: DSI-2 stayed enabled"
sandbox_cleanup

# T3: cmd_screen_ext and cmd_screen_dual under HDMI deadlock fall back safely.
sandbox_init "hw_hp_e27u_g4.env"
sandbox_set_mock_var "wlr.env" "WLR_DSI_ENABLED" "no"
sandbox_set_mock_var "wlr.env" "WLR_HDMI_ENABLED" "no"
sandbox_set_mock_var "wlr.env" "WLR_HDMI_CRTC_DEADLOCK" "true"
sandbox_set_mock_var "wlr.env" "WLR_LABWC_CRASH_ON_ZERO_OUTPUT" "true"

rc=0
bash "$USM_CLI" screen-dual >/dev/null 2>&1 || rc=$?
assert_eq "0" "$rc" "T3: screen-dual fell back cleanly to DSI-2"
assert_file_not_contains "$USM_MOCK_STATE_DIR/wlr.env" \
  'WLR_COMPOSITOR_CRASHED="true"' "T3: labwc did NOT crash"
assert_file_not_contains "$USM_MOCK_LOG" "wlr-randr --output DSI-2 --off" \
  "T3: fallback never turned off already-on DSI-2"
assert_file_contains "$USM_MOCK_STATE_DIR/wlr.env" \
  'WLR_DSI_ENABLED="yes"' "T3: DSI-2 stayed enabled"
sandbox_cleanup

# T4: Fail-fast when Wayland compositor dies on apply (no 3x retry storm).
sandbox_init "hw_hp_e27u_g4.env"
sandbox_set_mock_var "wlr.env" "WLR_FAIL_CONNECT_ON_APPLY" "true"
: > "$USM_MOCK_LOG"
rc=0
bash "$USM_CLI" screen-int >/dev/null 2>&1 || rc=$?
assert_eq "1" "$rc" "T4: screen-int returns 1 on dead compositor"
apply_calls=$(grep -c "^wlr-randr --output" "$USM_MOCK_LOG" || true)
assert_eq "1" "$apply_calls" "T4: aborted after 1 attempt (no retry storm)"
sandbox_cleanup

# T5: USM_HDMI_IDLE_MODE="sysfs-off" sleeps HDMI via status=off without
#     touching DSI-2 in single mode; wakes via detect; handles unplug.
sandbox_init "hw_hp_e27u_g4.env"
sandbox_set_conf "USM_HDMI_IDLE_MODE" "sysfs-off"
hdmi_status="$USM_SYSFS_ROOT/class/drm/card2-HDMI-A-1/status"
: > "$USM_MOCK_LOG"
rc=0
bash "$USM_CLI" idle-off >/dev/null 2>&1 || rc=$?
assert_eq "0" "$rc" "T5: sysfs-off idle-off returns 0"
assert_eq "ext-sysfs" "$(cat "$USM_RUN_DIR_OVERRIDE/idle_off.lock")" \
  "T5: idle_off.lock recorded ext-sysfs"
assert_eq "off" "$(cat "$hdmi_status")" \
  "T5: HDMI-A-1/status written as off"
assert_file_not_contains "$USM_MOCK_LOG" "wlr-randr --output DSI-2" \
  "T5: single-mode sysfs-off never touched DSI-2"
assert_file_not_contains "$USM_MOCK_LOG" "wlopm --off" \
  "T5: sysfs-off did not call wlopm --off"

# T5a: Normal wake (cable still connected) restores detect & HDMI-A-1.
: > "$USM_MOCK_LOG"
bash "$USM_CLI" idle-on >/dev/null 2>&1
assert_eq "connected" "$(cat "$hdmi_status")" \
  "T5a: idle-on restored HDMI-A-1/status via detect"
assert_file_contains "$USM_MOCK_STATE_DIR/wlr.env" \
  'WLR_HDMI_ENABLED="yes"' "T5a: HDMI-A-1 recovered ON"
assert_file_not_exists "$USM_RUN_DIR_OVERRIDE/idle_off.lock" \
  "T5a: idle_off.lock cleared after wake"

# T5b: Unplug during sysfs sleep -> idle-on falls back to DSI-2.
bash "$USM_CLI" idle-off >/dev/null 2>&1
sandbox_set_mock_var "wlr.env" "WLR_HDMI_PHYS_CONNECTED" "false"
: > "$USM_MOCK_LOG"
bash "$USM_CLI" idle-on >/dev/null 2>&1
assert_eq "disconnected" "$(cat "$hdmi_status")" \
  "T5b: detect reflected physical unplug"
assert_file_contains "$USM_MOCK_STATE_DIR/wlr.env" \
  'WLR_DSI_ENABLED="yes"' "T5b: idle-on recovered DSI-2 on unplug"
assert_file_exists "$USM_RUN_DIR_OVERRIDE/state_dirty" \
  "T5b: state_dirty set for daemon resync"
assert_file_not_exists "$USM_RUN_DIR_OVERRIDE/idle_off.lock" \
  "T5b: idle_off.lock cleared after unplug recovery"
sandbox_cleanup

# T6: Stale ext-sysfs lock is restored via detect on cmd_screen_on.
sandbox_init "hw_hp_e27u_g4.env"
sandbox_set_conf "USM_HDMI_IDLE_MODE" "sysfs-off"
hdmi_status="$USM_SYSFS_ROOT/class/drm/card2-HDMI-A-1/status"
printf "ext-sysfs\n" > "$USM_RUN_DIR_OVERRIDE/idle_off.lock"
printf "off\n" > "$hdmi_status"
sandbox_set_mock_var "wlr.env" "WLR_HAS_HDMI" "false"
sandbox_set_mock_var "wlr.env" "WLR_HDMI_ENABLED" "no"
bash "$USM_CLI" screen-on >/dev/null 2>&1
assert_eq "connected" "$(cat "$hdmi_status")" \
  "T6: cmd_screen_on restored HDMI-A-1/status via detect"
assert_file_not_exists "$USM_RUN_DIR_OVERRIDE/idle_off.lock" \
  "T6: cmd_screen_on cleared stale ext-sysfs lock"
sandbox_cleanup

# T7: cmd_screen_ext with HDMI already Enabled: yes under CRTC deadlock must
#     NOT false-succeed; it must fall back to DSI-2.
sandbox_init "hw_hp_e27u_g4.env"
sandbox_set_mock_var "wlr.env" "WLR_DSI_ENABLED" "no"
sandbox_set_mock_var "wlr.env" "WLR_HDMI_ENABLED" "yes"
sandbox_set_mock_var "wlr.env" "WLR_HDMI_CRTC_DEADLOCK" "true"
sandbox_set_mock_var "wlr.env" "WLR_LABWC_CRASH_ON_ZERO_OUTPUT" "true"
rc=0
bash "$USM_CLI" screen-ext >/dev/null 2>&1 || rc=$?
assert_eq "0" "$rc" "T7: screen-ext fell back cleanly to DSI-2"
assert_file_contains "$USM_MOCK_STATE_DIR/wlr.env" \
  'WLR_DSI_ENABLED="yes"' "T7: DSI-2 recovered ON instead of false success"
assert_file_not_contains "$USM_MOCK_STATE_DIR/wlr.env" \
  'WLR_COMPOSITOR_CRASHED="true"' "T7: labwc did NOT crash"
sandbox_cleanup

assert_summary "test_issue02_labwc_crash_repro"
