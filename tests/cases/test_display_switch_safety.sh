#!/bin/bash
# Display switch safety tests: Make-Before-Break, manual_mode, and locks.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
# shellcheck source=tests/lib/sandbox.sh
source "$SCRIPT_DIR/../lib/sandbox.sh"
# shellcheck source=tests/lib/assert.sh
source "$SCRIPT_DIR/../lib/assert.sh"

trap sandbox_cleanup EXIT

# T-R06-01: Make-Before-Break prevents 0-output black screen & labwc crash.
sandbox_init "hw_generic_1080p.env"
bash "$USM_CLI" screen-int >/dev/null
assert_file_contains "$USM_RUN_DIR_OVERRIDE/manual_mode" "^int$" \
  "T-R06-01 manual screen-int writes manual_mode=int when HDMI connected"
sandbox_set_mock_var "wlr.env" "WLR_HDMI_CRTC_DEADLOCK" "true"
sandbox_set_mock_var "wlr.env" "WLR_LABWC_CRASH_ON_ZERO_OUTPUT" "true"
rc=0
bash "$USM_CLI" screen-ext >/dev/null || rc=$?
assert_eq "1" "$rc" "T-R06-01 screen-ext fails cleanly under HDMI deadlock"
assert_file_contains "$USM_MOCK_STATE_DIR/wlr.env" 'WLR_DSI_ENABLED="yes"' \
  "T-R06-01 DSI-2 stays ON (no 0-output black screen)"
assert_file_not_contains "$USM_MOCK_STATE_DIR/wlr.env" \
  'WLR_COMPOSITOR_CRASHED="true"' \
  "T-R06-01 labwc never crashes on failed ext switch"
assert_file_contains "$USM_RUN_DIR_OVERRIDE/manual_mode" "^int$" \
  "T-R06-01 failed screen-ext preserves manual_mode=int"
sandbox_cleanup

# T-R06-02: screen-ext when DSI-2 is OFF and HDMI missing falls back to DSI-2.
sandbox_init "hw_generic_1080p.env"
sandbox_set_mock_var "wlr.env" "WLR_HAS_HDMI" "false"
sandbox_set_mock_var "wlr.env" "WLR_HDMI_ENABLED" "no"
sandbox_set_mock_var "wlr.env" "WLR_DSI_ENABLED" "no"
bash "$USM_CLI" screen-ext >/dev/null
assert_file_contains "$USM_MOCK_STATE_DIR/wlr.env" 'WLR_DSI_ENABLED="yes"' \
  "T-R06-02 screen-ext recovers DSI-2 when DSI-2 is OFF and HDMI absent"
sandbox_cleanup

# T-R06-03: screen-int with NO HDMI never leaves stale manual_mode=int.
sandbox_init "hw_generic_1080p.env"
sandbox_set_drm "HDMI-A-1" "disconnected" 0
sandbox_set_mock_var "wlr.env" "WLR_HAS_HDMI" "false"
sandbox_set_mock_var "wlr.env" "WLR_HDMI_ENABLED" "no"
bash "$USM_CLI" screen-int >/dev/null
assert_file_not_exists "$USM_RUN_DIR_OVERRIDE/manual_mode" \
  "T-R06-03 screen-int without HDMI clears manual_mode"
sandbox_cleanup

# T-R06-04: idle-on wakes DSI-2 under single USM_MODE with manual_mode=int/dual.
sandbox_init "hw_generic_1080p.env"
sandbox_set_conf "USM_MODE" "single"
printf 'int\n' > "$USM_RUN_DIR_OVERRIDE/manual_mode"
printf 'int\n' > "$USM_RUN_DIR_OVERRIDE/idle_off.lock"
sandbox_set_mock_var "wlr.env" "WLR_DSI_ENABLED" "no"
sandbox_set_mock_var "wlr.env" "WLR_HDMI_ENABLED" "no"
bash "$USM_CLI" idle-on >/dev/null
assert_file_contains "$USM_MOCK_STATE_DIR/wlr.env" 'WLR_DSI_ENABLED="yes"' \
  "T-R06-04 idle-on wakes DSI-2 under manual_mode=int"
printf 'dual\n' > "$USM_RUN_DIR_OVERRIDE/manual_mode"
printf 'dual\n' > "$USM_RUN_DIR_OVERRIDE/idle_off.lock"
sandbox_set_mock_var "wlr.env" "WLR_DSI_ENABLED" "no"
bash "$USM_CLI" idle-on >/dev/null
assert_file_contains "$USM_MOCK_STATE_DIR/wlr.env" 'WLR_DSI_ENABLED="yes"' \
  "T-R06-04 idle-on wakes DSI-2 under manual_mode=dual"
sandbox_cleanup

# T-R06-05: screen-on respects manual_mode=int, dual, and ext symmetrically.
sandbox_init "hw_generic_1080p.env"
sandbox_set_conf "USM_MODE" "single"
printf 'int\n' > "$USM_RUN_DIR_OVERRIDE/manual_mode"
sandbox_set_mock_var "wlr.env" "WLR_DSI_ENABLED" "no"
sandbox_set_mock_var "wlr.env" "WLR_HDMI_ENABLED" "no"
bash "$USM_CLI" screen-on >/dev/null
assert_file_contains "$USM_MOCK_STATE_DIR/wlr.env" 'WLR_DSI_ENABLED="yes"' \
  "T-R06-05 screen-on honors manual_mode=int (DSI-2 ON)"
assert_file_contains "$USM_MOCK_STATE_DIR/wlr.env" 'WLR_HDMI_ENABLED="no"' \
  "T-R06-05 screen-on honors manual_mode=int (HDMI OFF)"

printf 'dual\n' > "$USM_RUN_DIR_OVERRIDE/manual_mode"
bash "$USM_CLI" screen-on >/dev/null
assert_file_contains "$USM_MOCK_STATE_DIR/wlr.env" 'WLR_DSI_ENABLED="yes"' \
  "T-R06-05 screen-on honors manual_mode=dual (DSI-2 ON)"
assert_file_contains "$USM_MOCK_STATE_DIR/wlr.env" 'WLR_HDMI_ENABLED="yes"' \
  "T-R06-05 screen-on honors manual_mode=dual (HDMI ON)"

sandbox_set_conf "USM_MODE" "dual"
printf 'ext\n' > "$USM_RUN_DIR_OVERRIDE/manual_mode"
bash "$USM_CLI" screen-on >/dev/null
assert_file_contains "$USM_MOCK_STATE_DIR/wlr.env" 'WLR_DSI_ENABLED="no"' \
  "T-R06-05 screen-on honors manual_mode=ext (DSI-2 OFF)"
assert_file_contains "$USM_MOCK_STATE_DIR/wlr.env" 'WLR_HDMI_ENABLED="yes"' \
  "T-R06-05 screen-on honors manual_mode=ext (HDMI ON)"
sandbox_cleanup

# T-R06-06 & T-R06-07: HPD bounce ignored under manual_mode=int; real unplug
# clears manual_mode; race where manual_mode changed to ext still recovers DSI.
sandbox_init "hw_generic_1080p.env"
sandbox_set_conf "USM_MODE" "single"
printf 'int\n' > "$USM_RUN_DIR_OVERRIDE/manual_mode"
sandbox_set_mock_var "wlr.env" "WLR_DSI_ENABLED" "yes"
sandbox_set_mock_var "wlr.env" "WLR_HDMI_ENABLED" "no"
USM_CLI="$USM_CLI" bash -c '
  set -euo pipefail
  USM_LIB=$(mktemp)
  trap "rm -f \"$USM_LIB\"" EXIT
  sed "\$d" "$USM_CLI" > "$USM_LIB"
  # shellcheck disable=SC1090
  source "$USM_LIB"
  source "$USM_CONF_FILE"
  setup_runtime_dir
  LAST_STATE="disconnected"
  update_display_by_hdmi_state
' >/dev/null
assert_file_contains "$USM_MOCK_STATE_DIR/wlr.env" 'WLR_DSI_ENABLED="yes"' \
  "T-R06-06 update_display keeps DSI-2 ON under manual_mode=int"
assert_file_contains "$USM_MOCK_STATE_DIR/wlr.env" 'WLR_HDMI_ENABLED="no"' \
  "T-R06-06 update_display does not hijack to HDMI under manual_mode=int"

sandbox_set_drm "HDMI-A-1" "disconnected" 0
sandbox_set_mock_var "wlr.env" "WLR_HAS_HDMI" "false"
USM_CLI="$USM_CLI" bash -c '
  set -euo pipefail
  USM_LIB=$(mktemp)
  trap "rm -f \"$USM_LIB\"" EXIT
  sed -e "s/DEBOUNCE_SEC=5/DEBOUNCE_SEC=0/" -e "\$d" "$USM_CLI" > "$USM_LIB"
  # shellcheck disable=SC1090
  source "$USM_LIB"
  source "$USM_CONF_FILE"
  setup_runtime_dir
  LAST_STATE="connected"
  handle_event_udev
' >/dev/null
assert_file_not_exists "$USM_RUN_DIR_OVERRIDE/manual_mode" \
  "T-R06-06 real HDMI unplug clears manual_mode=int"

# T-R06-07: If DSI-2 is OFF during unplug check, must recover DSI-2.
printf 'int\n' > "$USM_RUN_DIR_OVERRIDE/manual_mode"
sandbox_set_mock_var "wlr.env" "WLR_DSI_ENABLED" "no"
USM_CLI="$USM_CLI" bash -c '
  set -euo pipefail
  USM_LIB=$(mktemp)
  trap "rm -f \"$USM_LIB\"" EXIT
  sed -e "s/DEBOUNCE_SEC=5/DEBOUNCE_SEC=0/" -e "\$d" "$USM_CLI" > "$USM_LIB"
  # shellcheck disable=SC1090
  source "$USM_LIB"
  source "$USM_CONF_FILE"
  setup_runtime_dir
  LAST_STATE="connected"
  handle_event_udev
' >/dev/null
assert_file_contains "$USM_MOCK_STATE_DIR/wlr.env" 'WLR_DSI_ENABLED="yes"' \
  "T-R06-07 unplug recovers DSI-2 when DSI-2 is OFF during debounce"
sandbox_cleanup

# T-R06-08 & T-R06-09: dual->ext skips HDMI re-enable & fails honestly if
# DSI-2 --off fails.
sandbox_init "hw_generic_1080p.env"
sandbox_set_mock_var "wlr.env" "WLR_DSI_ENABLED" "yes"
sandbox_set_mock_var "wlr.env" "WLR_HDMI_ENABLED" "yes"
: > "$USM_MOCK_LOG"
bash "$USM_CLI" screen-ext >/dev/null
assert_file_contains "$USM_MOCK_LOG" "--output DSI-2 --off" \
  "T-R06-09 dual->ext disables DSI-2"
assert_file_not_contains "$USM_MOCK_LOG" "--output HDMI-A-1 --on" \
  "T-R06-09 dual->ext skips redundant HDMI-A-1 --on"

sandbox_set_mock_var "wlr.env" "WLR_DSI_ENABLED" "yes"
sandbox_set_mock_var "wlr.env" "WLR_HDMI_ENABLED" "yes"
sandbox_set_mock_var "wlr.env" "WLR_FAIL_APPLY" "true"
rm -f "$USM_RUN_DIR_OVERRIDE/manual_mode"
rc=0
bash "$USM_CLI" screen-ext >/dev/null || rc=$?
assert_eq "1" "$rc" "T-R06-08 dual->ext returns 1 when DSI-2 --off fails"
assert_file_not_exists "$USM_RUN_DIR_OVERRIDE/manual_mode" \
  "T-R06-08 failed DSI-2 --off does not write manual_mode=ext"
assert_file_contains "$USM_RUN_DIR_OVERRIDE/runtime_state" \
  "^DISPLAY_STATE=dual$" "T-R06-08 runtime_state stays truthful (dual)"
sandbox_cleanup

# T-R06-10: Static locks, helper placement above main(), and tray watchdog.
assert_file_contains "$REPO_ROOT/src/usm-cli.sh" \
  "screen-ext\).*_with_display_lock _cmd_manual_screen_ext" \
  "T-R06-10 screen-ext serialized via _with_display_lock"
assert_file_contains "$REPO_ROOT/src/usm-cli.sh" \
  "screen-int\).*_with_display_lock _cmd_manual_screen_int" \
  "T-R06-10 screen-int serialized via _with_display_lock"
assert_file_contains "$REPO_ROOT/src/usm-cli.sh" \
  "screen-dual\).*_with_display_lock _cmd_manual_screen_dual" \
  "T-R06-10 screen-dual serialized via _with_display_lock"
assert_order "$REPO_ROOT/src/usm-cli.sh" \
  "^_cmd_manual_screen_ext\(\)" "^main\(\)" \
  "T-R06-10 manual wrapper helpers defined above main()"
assert_file_contains "$REPO_ROOT/ui/usm_tray/usm_tray.c" \
  "g_timeout_add_seconds\(15" \
  "T-R06-10 usm_tray.c defines 15s g_busy watchdog"

# T-R07-01: ext -> int uses EXT-only sysfs-off (DSI-2 ON first, no HDMI --off)
# and keeps manual_mode=int + hdmi_sysfs_off.lock + HDMI_CONNECTED=true.
sandbox_init "hw_hp_e27u_g4.env"
hdmi_st="$USM_SYSFS_ROOT/class/drm/card2-HDMI-A-1/status"
: > "$USM_MOCK_LOG"
bash "$USM_CLI" screen-int >/dev/null
assert_eq "off" "$(cat "$hdmi_st")" \
  "T-R07-01 screen-int writes off to EXT HDMI status"
assert_file_not_contains "$USM_MOCK_LOG" "--output HDMI-A-1 --off" \
  "T-R07-01 screen-int avoids wlr-randr HDMI-A-1 --off"
assert_file_contains "$USM_MOCK_STATE_DIR/wlr.env" 'WLR_DSI_ENABLED="yes"' \
  "T-R07-01 DSI-2 enabled via wlr-randr"
assert_file_not_exists "$USM_MOCK_STATE_DIR/dsi_drm_poisoned" \
  "T-R07-01 DSI-2 DRM never touched via sysfs"
assert_file_contains "$USM_RUN_DIR_OVERRIDE/manual_mode" "^int$" \
  "T-R07-01 manual_mode stays int"
assert_file_exists "$USM_RUN_DIR_OVERRIDE/hdmi_sysfs_off.lock" \
  "T-R07-01 hdmi_sysfs_off.lock created for EXT sysfs-off"
assert_file_contains "$USM_RUN_DIR_OVERRIDE/runtime_state" \
  "^HDMI_CONNECTED=true$" \
  "T-R07-01 runtime_state keeps HDMI_CONNECTED=true for tray"

# T-R07-02: Repeated screen-int while hdmi_sysfs_off.lock active is idempotent;
# then screen-ext & screen-dual restore EXT via detect and clear the lock.
bash "$USM_CLI" screen-int >/dev/null
assert_file_exists "$USM_RUN_DIR_OVERRIDE/hdmi_sysfs_off.lock" \
  "T-R07-02 repeated screen-int preserves hdmi_sysfs_off.lock"
assert_file_contains "$USM_RUN_DIR_OVERRIDE/manual_mode" "^int$" \
  "T-R07-02 repeated screen-int preserves manual_mode=int"

bash "$USM_CLI" screen-ext >/dev/null
assert_eq "connected" "$(cat "$hdmi_st")" \
  "T-R07-02 screen-ext restored HDMI status via detect"
assert_file_not_exists "$USM_RUN_DIR_OVERRIDE/hdmi_sysfs_off.lock" \
  "T-R07-02 screen-ext cleared hdmi_sysfs_off.lock"
assert_file_contains "$USM_MOCK_STATE_DIR/wlr.env" 'WLR_HDMI_ENABLED="yes"' \
  "T-R07-02 HDMI-A-1 ON after detect restore"
assert_file_contains "$USM_MOCK_STATE_DIR/wlr.env" 'WLR_DSI_ENABLED="no"' \
  "T-R07-02 DSI-2 OFF after HDMI-A-1 ON"
assert_file_contains "$USM_RUN_DIR_OVERRIDE/manual_mode" "^ext$" \
  "T-R07-02 manual_mode updated to ext"

bash "$USM_CLI" screen-int >/dev/null
bash "$USM_CLI" screen-dual >/dev/null
assert_eq "connected" "$(cat "$hdmi_st")" \
  "T-R07-02 screen-dual restored HDMI status via detect"
assert_file_not_exists "$USM_RUN_DIR_OVERRIDE/hdmi_sysfs_off.lock" \
  "T-R07-02 screen-dual cleared hdmi_sysfs_off.lock"
assert_file_contains "$USM_MOCK_STATE_DIR/wlr.env" 'WLR_DSI_ENABLED="yes"' \
  "T-R07-02 dual keeps DSI-2 ON"
assert_file_contains "$USM_MOCK_STATE_DIR/wlr.env" 'WLR_HDMI_ENABLED="yes"' \
  "T-R07-02 dual enables HDMI-A-1 ON"
assert_file_contains "$USM_RUN_DIR_OVERRIDE/manual_mode" "^dual$" \
  "T-R07-02 manual_mode updated to dual"
sandbox_cleanup

# T-R07-03: HDMI unplugged while hdmi_sysfs_off.lock active -> screen-ext
# clears both locks, updates HDMI_CONNECTED=false, sets state_dirty, DSI ON.
sandbox_init "hw_hp_e27u_g4.env"
hdmi_st="$USM_SYSFS_ROOT/class/drm/card2-HDMI-A-1/status"
bash "$USM_CLI" screen-int >/dev/null
sandbox_set_mock_var "wlr.env" "WLR_HDMI_PHYS_CONNECTED" "false"
rc=0
bash "$USM_CLI" screen-ext >/dev/null || rc=$?
assert_eq "1" "$rc" "T-R07-03 screen-ext returns 1 when HDMI unplugged"
assert_eq "disconnected" "$(cat "$hdmi_st")" \
  "T-R07-03 detect reflected physical unplug"
assert_file_not_exists "$USM_RUN_DIR_OVERRIDE/hdmi_sysfs_off.lock" \
  "T-R07-03 hdmi_sysfs_off.lock cleared after unplug detect"
assert_file_not_exists "$USM_RUN_DIR_OVERRIDE/manual_mode" \
  "T-R07-03 manual_mode cleared after unplug detect"
assert_file_contains "$USM_RUN_DIR_OVERRIDE/runtime_state" \
  "^HDMI_CONNECTED=false$" \
  "T-R07-03 runtime_state updated HDMI_CONNECTED=false"
assert_file_exists "$USM_RUN_DIR_OVERRIDE/state_dirty" \
  "T-R07-03 state_dirty set for daemon resync"
assert_file_contains "$USM_MOCK_STATE_DIR/wlr.env" 'WLR_DSI_ENABLED="yes"' \
  "T-R07-03 DSI-2 kept ON safely"
sandbox_cleanup

# T-R07-04: handle_event_udev ignores DRM change while hdmi_sysfs_off.lock is
# active; idle-on wakes DSI-2 cleanly.
sandbox_init "hw_hp_e27u_g4.env"
bash "$USM_CLI" screen-int >/dev/null
USM_CLI="$USM_CLI" bash -c '
  set -euo pipefail
  USM_LIB=$(mktemp)
  trap "rm -f \"$USM_LIB\"" EXIT
  sed "\$d" "$USM_CLI" > "$USM_LIB"
  # shellcheck disable=SC1090
  source "$USM_LIB"
  source "$USM_CONF_FILE"
  setup_runtime_dir
  LAST_STATE="connected"
  handle_event_udev
' >/dev/null
assert_file_exists "$USM_RUN_DIR_OVERRIDE/hdmi_sysfs_off.lock" \
  "T-R07-04 handle_event_udev preserves hdmi_sysfs_off.lock on DRM change"

printf 'int\n' > "$USM_RUN_DIR_OVERRIDE/idle_off.lock"
sandbox_set_mock_var "wlr.env" "WLR_DSI_ENABLED" "no"
bash "$USM_CLI" idle-on >/dev/null
assert_file_contains "$USM_MOCK_STATE_DIR/wlr.env" 'WLR_DSI_ENABLED="yes"' \
  "T-R07-04 idle-on wakes DSI-2 under manual_mode=int + hdmi_sysfs_off"
sandbox_cleanup

# T-R07-05: handle_event_resume and cleanup_on_exit restore detect & clear lock.
sandbox_init "hw_hp_e27u_g4.env"
hdmi_st="$USM_SYSFS_ROOT/class/drm/card2-HDMI-A-1/status"
bash "$USM_CLI" screen-int >/dev/null
USM_CLI="$USM_CLI" bash -c '
  set -euo pipefail
  USM_LIB=$(mktemp)
  trap "rm -f \"$USM_LIB\"" EXIT
  sed -e "s/sleep 3/sleep 0/" -e "\$d" "$USM_CLI" > "$USM_LIB"
  # shellcheck disable=SC1090
  source "$USM_LIB"
  source "$USM_CONF_FILE"
  setup_runtime_dir
  handle_event_resume
' >/dev/null
assert_eq "connected" "$(cat "$hdmi_st")" \
  "T-R07-05 handle_event_resume restored HDMI status via detect"
assert_file_not_exists "$USM_RUN_DIR_OVERRIDE/hdmi_sysfs_off.lock" \
  "T-R07-05 handle_event_resume cleared hdmi_sysfs_off.lock"
assert_file_not_exists "$USM_RUN_DIR_OVERRIDE/manual_mode" \
  "T-R07-05 handle_event_resume cleared manual_mode"

bash "$USM_CLI" screen-int >/dev/null
USM_CLI="$USM_CLI" bash -c '
  set -euo pipefail
  USM_LIB=$(mktemp)
  trap "rm -f \"$USM_LIB\"" EXIT
  sed "\$d" "$USM_CLI" > "$USM_LIB"
  # shellcheck disable=SC1090
  source "$USM_LIB"
  source "$USM_CONF_FILE"
  setup_runtime_dir
  cleanup_on_exit
' >/dev/null
assert_eq "detect" "$(cat "$hdmi_st")" \
  "T-R07-05 cleanup_on_exit wrote detect to HDMI status"
assert_file_not_exists "$USM_RUN_DIR_OVERRIDE/hdmi_sysfs_off.lock" \
  "T-R07-05 cleanup_on_exit cleared hdmi_sysfs_off.lock"
sandbox_cleanup

# T-R07-06: Failed screen-ext after detect still clears hdmi_sysfs_off.lock.
sandbox_init "hw_hp_e27u_g4.env"
bash "$USM_CLI" screen-int >/dev/null
sandbox_set_mock_var "wlr.env" "WLR_FAIL_APPLY" "true"
rc=0
bash "$USM_CLI" screen-ext >/dev/null || rc=$?
assert_eq "1" "$rc" "T-R07-06 screen-ext returns 1 on WLR_FAIL_APPLY"
assert_file_not_exists "$USM_RUN_DIR_OVERRIDE/hdmi_sysfs_off.lock" \
  "T-R07-06 hdmi_sysfs_off.lock cleared even when cmd_screen_ext fails"
sandbox_cleanup

# T-R07-07: install.sh defaults HDMI sysfs udev rule prompt to [Y/n].
assert_file_contains "$REPO_ROOT/install.sh" \
  'Install HDMI sysfs udev rule\? \(requires sudo\) \[Y/n\]' \
  "T-R07-07 install.sh HDMI sysfs udev prompt defaults to [Y/n]"

assert_summary "test_display_switch_safety"
