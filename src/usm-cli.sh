#!/bin/bash
# CLI tool and core logic for USM features.

set -euo pipefail

# --- 1. General Config ---
readonly CONF_FILE="${USM_CONF_FILE:-$HOME/.config/usm/usm.conf}"
readonly SYSFS_ROOT="${USM_SYSFS_ROOT:-/sys}"
readonly DRM_PATH="$SYSFS_ROOT/class/drm"
readonly LOG_PREFIX="[USM] CLI:"
readonly SVC_NAME="usm.service"
readonly TRAY_SVC_NAME="usm-tray.service"
readonly VALID_SYSTEM_STATES=("running" "degraded")
readonly VER_FILE="$HOME/.config/usm/VERSION"

# --- 2. Timeouts & Delays ---
readonly ASYNC_WAIT_MAX_SEC=10
readonly DEBOUNCE_SEC=5
readonly DSI_POLL_INTERVAL_SEC="0.5"
readonly DSI_POLL_MAX_ATTEMPTS=6
readonly DSI_POLL_TIMEOUT_SEC=3
readonly NOTIFY_TIMEOUT_MS=10000
readonly NOTIFY_DELAY_SEC=4
readonly RETRY_DELAY_SEC=2
readonly SYSTEMD_RUN_TIMEOUT_SEC="2"

# --- 3. Hooks ---
readonly HOOK_HDMI_PLUG="usm_hook_hdmi_plug.sh"
readonly HOOK_HDMI_UNPLUG="usm_hook_hdmi_unplug.sh"
readonly HOOK_USM_START="usm_hook_usm_start.sh"
readonly HOOK_USM_STOP="usm_hook_usm_stop.sh"

# --- 4. Screen & Display ---
# shellcheck disable=SC2034
readonly CONF_MODE_DUAL="dual"
readonly CONF_MODE_SINGLE="single"
readonly HDMI_IDLE_DISABLE="disable"
readonly HDMI_IDLE_ENABLE="enable"
readonly HDMI_IDLE_NO_SCREEN_OFF="no-screen-off"
readonly HDMI_IDLE_SYSFS_OFF="sysfs-off"
readonly FLAG_NO="no"
readonly FLAG_SILENT="--silent"
readonly FLAG_YES="yes"
readonly PANEL_DRIVER_PATH="$SYSFS_ROOT/bus/mipi-dsi/drivers/panel-cwu50"
readonly MODE_DUAL="dual"
readonly MODE_DUAL_SYSFS="dual-sysfs"
readonly MODE_EXT="ext"
readonly MODE_EXT_SYSFS="ext-sysfs"
readonly MODE_INT="int"
readonly MODE_NONE="none"
readonly SCREEN_ENABLED_NO="SCREEN_ENABLED_NO"
readonly SCREEN_ENABLED_SKIP="SCREEN_ENABLED_SKIP"
readonly SCREEN_ENABLED_YES="SCREEN_ENABLED_YES"
readonly SCREEN_OUT_EXT="HDMI-A-1"
readonly SCREEN_OUT_INT="DSI-2"
readonly SCREEN_POS_EXT="1280,0"
readonly SCREEN_POS_INT="0,0"
readonly SCREEN_RES_1024_768="1024x768"
readonly SCREEN_RES_720_1280="720x1280"
readonly SCREEN_TRANS_NORMAL="normal"
readonly SCREEN_TRANS_RIGHT="270"
readonly STATE_HDMI_CONN="connected"
readonly STATE_HDMI_DISC="disconnected"
readonly SYSFS_BACKLIGHT_POWER_OFF="4"
readonly SYSFS_BACKLIGHT_POWER_ON="0"
readonly SYSFS_FRAMEBUFFER_BLANK="1"
readonly SYSFS_FRAMEBUFFER_UNBLANK="0"
readonly WLR_RETRY_MAX=3

# --- 5. Audio ---
readonly AUDIO_DEVICE_HDMI="vc4-hdmi"
readonly AUDIO_STATE_OFF="off"
readonly AUDIO_STATE_ON="on"
readonly PROFILE_IDX_OFF=0
readonly PROFILE_IDX_ON=1

# --- 6. Mutable Globals & Init ---
LAST_STATE="unknown"
LAST_SWAYIDLE_HDMI_STATE="unknown"
USM_VERSION="unknown"
_USM_LOCK_FD=""
_usm_notify_seq=0
START_TIME_YYMMDD=$(date +%y%m%d)

if [[ -f "$VER_FILE" ]]; then
  USM_VERSION=$(cat "$VER_FILE")
fi

printf "uConsole Screen Manager (USM) Version: %s\n" "$USM_VERSION"


################################################################################
# 1. Basic Utilities
################################################################################


# --- Helpers ---

# ==============================================================================
# log
#
# Writes a timestamped log message to stdout. If LOG_FILE is set, also
# appends the message to that file.
#
# Globals:
#   LOG_PREFIX
#   LOG_FILE
# Arguments:
#   $1 - message: The message text to log.
# Outputs:
#   Writes the message to stdout and LOG_FILE.
# Returns:
#   0 on success.
# ==============================================================================
log() {
  local msg
  msg="[$(date '+%Y-%m-%d %H:%M:%S')] $LOG_PREFIX $1"
  printf "%s\n" "$msg"
  if [[ -n "${LOG_FILE:-}" ]]; then
    printf "%s\n" "$msg" >> "$LOG_FILE"
  fi
}

# ==============================================================================
# notify_user
#
# Sends a desktop notification using notify-send if it is available.
# Errors are silently ignored so the caller is not interrupted.
#
# Globals:
#   NOTIFY_TIMEOUT_MS
# Arguments:
#   $1 - message: The message text to display.
# Outputs:
#   Executes notify-send command.
# Returns:
#   0 on success.
# ==============================================================================
notify_user() {
  local msg="$1"
  if command -v notify-send >/dev/null 2>&1; then
    notify-send -t "$NOTIFY_TIMEOUT_MS" "USM" "$msg" || true
  fi
}

# ==============================================================================
# _notify_delayed
#
# Sends a desktop notification asynchronously after NOTIFY_DELAY_SEC seconds
# if the sequence token, lock state, and expected display mode still match.
# ==============================================================================
_notify_delayed() {
  local mode="$1"
  local expected_mode="$2"
  local msg="$3"
  [[ "$mode" == "$FLAG_SILENT" ]] && return 0

  local notify_bin=""
  notify_bin=$(command -v notify-send 2>/dev/null || true)
  [[ -n "$notify_bin" ]] || return 0

  setup_runtime_dir
  _usm_notify_seq=$(( _usm_notify_seq + 1 ))
  local token
  token="$(date +%s%N 2>/dev/null || date +%s)_$$_${_usm_notify_seq}"
  local uid=""
  uid=$(id -u)
  local seq_file="$USM_RUN_DIR/usm_notify_${uid}.seq"
  local tmp_file="${seq_file}.$$.${_usm_notify_seq}"
  if ! printf "%s\n" "$token" > "$tmp_file" 2>/dev/null || \
     ! mv -f "$tmp_file" "$seq_file" 2>/dev/null; then
    rm -f "$tmp_file" 2>/dev/null || true
    return 0
  fi

  (
    set +e
    set +o pipefail
    trap - EXIT INT TERM HUP
    if [[ -n "${_USM_LOCK_FD:-}" ]]; then
      exec {_USM_LOCK_FD}>&- 2>/dev/null || true
    fi
    sleep "$NOTIFY_DELAY_SEC"
    [[ -x "$notify_bin" ]] || exit 0
    local cur=""
    cur=$(cat "$seq_file" 2>/dev/null || true)
    [[ "$cur" == "$token" ]] || exit 0
    [[ ! -f "$USM_RUN_DIR/usm_suspending.lock" ]] || exit 0
    [[ ! -f "$USM_RUN_DIR/idle_off.lock" ]] || exit 0
    [[ ! -f "$USM_RUN_DIR/manual_off.lock" ]] || exit 0
    is_state_matching "$expected_mode" || exit 0
    "$notify_bin" -t "$NOTIFY_TIMEOUT_MS" "USM" "$msg" || true
  ) </dev/null >/dev/null 2>&1 &
  return 0
}

# ==============================================================================
# show_usage
#
# Prints the list of available USM commands to stdout.
#
# Globals:
#   None
# Arguments:
#   None
# Outputs:
#   Writes usage instructions to stdout.
# Returns:
#   0 on success.
# ==============================================================================
show_usage() {
  printf "Usage: usm [command]\n"
  printf "Commands:\n"
  printf "  read-conf    Print the current usm.conf\n"
  printf "  monitor      Start the DRM event monitor daemon\n"
  printf "  screen-int   Switch output to internal display only\n"
  printf "  screen-ext   Switch output to external display only\n"
  printf "  screen-dual  Switch output to both displays\n"
  printf "  screen-on    Turn on screens based on detected hardware and mode\n"
  printf "  screen-off   Turn off all screens\n"
  printf "  screen-switch Toggle screen state (on to off, off to on)\n"
  printf "  idle-on      Wake screen(s) if turned off by idle-off (silent)\n"
  printf "  idle-off     Turn off active screen(s) on idle (silent)\n"
  printf "  screen-reset [%s] Reset DSI panel state via safe hotplug\n" \
         "$FLAG_SILENT"
  printf "  swayidle-enable  Enables swayidle by reading autostart config.\n"
  printf "  swayidle-disable Disables swayidle by terminating its process.\n"
  printf "  status       Print current service and display status\n"
  printf "  start        Start the USM background service\n"
  printf "  stop         Stop the USM background service\n"
  printf "  restart      Restart the USM background service\n"
  printf "  log-enable   Enable file logging\n"
  printf "  log-disable  Disable file logging\n"
  printf "  hdmi-audio-on    Enable HDMI audio devices (Digital Stereo)\n"
  printf "  hdmi-audio-off   Disable HDMI audio devices to prevent crashes\n"
  printf "  hdmi-audio-state Print current state of HDMI audio devices\n"
  printf "  notify-test  Test desktop notification\n"
  printf "  hw_status    Print all hardware parameters\n"
  printf "  version      Print version information\n"
}


################################################################################
# 2. Config & Init
################################################################################

# ==============================================================================
# set_log_file_var
#
# Reads the USM_LOG_ENABLE setting and sets the LOG_FILE global variable.
# If logging is enabled, creates the log directory if it does not exist.
# If logging is disabled, sets LOG_FILE to an empty string.
#
# Globals:
#   USM_LOG_ENABLE
#   LOG_DIR
#   LOG_FILE
#   START_TIME_YYMMDD
# Arguments:
#   None
# Outputs:
#   Creates the log directory.
# Returns:
#   0 on success.
# ==============================================================================
set_log_file_var() {
  USM_LOG_ENABLE="${USM_LOG_ENABLE:-true}"
  if [[ "$USM_LOG_ENABLE" == "true" ]]; then
    LOG_DIR="${USM_LOG_DIR:-$HOME/.local/state/usm/logs}"
    mkdir -p "$LOG_DIR"
    LOG_FILE="$LOG_DIR/usm_log_${START_TIME_YYMMDD}.log"
  else
    LOG_FILE=""
  fi
}

# ==============================================================================
# reload_config
#
# Reloads the configuration file and updates the log file variable.
# Called upon receiving a SIGHUP signal.
#
# Globals:
#   CONF_FILE
# Arguments:
#   None
# Outputs:
#   Writes execution logs to stdout/log file.
# Returns:
#   0 on success.
# ==============================================================================

# ==============================================================================
# usm_validate_config
#
# Normalizes legacy config keys, validates all USM_* configuration values, and
# emits warnings/errors to stderr (suppressed with --quiet).
#
# Returns:
#   0 if all fail-closed checks pass, 1 if any invalid configuration is found.
# ==============================================================================
usm_validate_config() {
  local quiet=false
  [[ "${1:-}" == "--quiet" ]] && quiet=true
  local has_err=0

  _cfg_err() {
    has_err=1
    if [[ "$quiet" != "true" ]]; then
      printf "Error: %s\n" "$1" >&2
    fi
  }
  _cfg_warn() {
    if [[ "$quiet" != "true" ]]; then
      printf "Warning: %s\n" "$1" >&2
    fi
  }

  # 1. Backward-compatible mapping for deprecated legacy keys.
  if [[ -z "${USM_HDMI_IDLE_MODE:-}" ]]; then
    if [[ "${USM_HDMI_DISABLE_SWAYIDLE:-}" == "true" ]]; then
      USM_HDMI_IDLE_MODE="$HDMI_IDLE_DISABLE"
      _cfg_warn \
        "USM_HDMI_DISABLE_SWAYIDLE is deprecated; use USM_HDMI_IDLE_MODE."
    elif [[ "${USM_HDMI_DISABLE_SCREEN_OFF:-}" == "false" ]]; then
      USM_HDMI_IDLE_MODE="$HDMI_IDLE_ENABLE"
      _cfg_warn \
        "USM_HDMI_DISABLE_SCREEN_OFF is deprecated; use USM_HDMI_IDLE_MODE."
    else
      USM_HDMI_IDLE_MODE="$HDMI_IDLE_NO_SCREEN_OFF"
      if [[ -n "${USM_HDMI_DISABLE_SWAYIDLE:-}" || \
            -n "${USM_HDMI_DISABLE_SCREEN_OFF:-}" ]]; then
        _cfg_warn \
          "USM_HDMI_DISABLE_* keys are deprecated; use USM_HDMI_IDLE_MODE."
      fi
    fi
  elif [[ -n "${USM_HDMI_DISABLE_SWAYIDLE:-}" || \
          -n "${USM_HDMI_DISABLE_SCREEN_OFF:-}" ]]; then
    _cfg_warn \
      "USM_HDMI_DISABLE_* keys are deprecated; USM_HDMI_IDLE_MODE wins."
  fi

  if [[ "${USM_ENABLE_HW_POWER_CONTROL:-}" == "true" ]]; then
    _cfg_warn "USM_ENABLE_HW_POWER_CONTROL is deprecated and ignored."
  fi
  if [[ "${USM_HDMI_DRM_FORCE_OFF:-}" == "true" ]]; then
    _cfg_warn "USM_HDMI_DRM_FORCE_OFF is deprecated and ignored."
  fi
  if [[ -n "${USM_IDLE_SCREEN_OFF_CMD:-}" ]]; then
    _cfg_warn "USM_IDLE_SCREEN_OFF_CMD is deprecated and ignored."
  fi
  if [[ -n "${USM_IDLE_SCREEN_ON_CMD:-}" ]]; then
    _cfg_warn "USM_IDLE_SCREEN_ON_CMD is deprecated and ignored."
  fi

  # 2. Fail-closed checks.
  USM_MODE="${USM_MODE:-$CONF_MODE_SINGLE}"
  case "$USM_MODE" in
    "$CONF_MODE_SINGLE"|"$CONF_MODE_DUAL") ;;
    *)
      _cfg_err \
        "Invalid USM_MODE '$USM_MODE' (expected 'single' or 'dual')."
      ;;
  esac

  case "$USM_HDMI_IDLE_MODE" in
    "$HDMI_IDLE_NO_SCREEN_OFF"|"$HDMI_IDLE_DISABLE"|\
    "$HDMI_IDLE_ENABLE"|"$HDMI_IDLE_SYSFS_OFF") ;;
    *)
      _cfg_err \
        "Invalid USM_HDMI_IDLE_MODE '$USM_HDMI_IDLE_MODE'."
      ;;
  esac

  local audio_state="${USM_HDMI_AUDIO_DEFAULT_STATE-off}"
  case "$audio_state" in
    "$AUDIO_STATE_OFF"|"$AUDIO_STATE_ON"|"") ;;
    *)
      _cfg_err \
        "Invalid USM_HDMI_AUDIO_DEFAULT_STATE '$audio_state'."
      ;;
  esac

  local hooks_en="${USM_HOOKS_ENABLE:-false}"
  case "$hooks_en" in
    "true"|"false") ;;
    *)
      _cfg_err "Invalid USM_HOOKS_ENABLE '$hooks_en' (true/false)."
      ;;
  esac

  local log_en="${USM_LOG_ENABLE:-true}"
  case "$log_en" in
    "true"|"false") ;;
    *)
      _cfg_err "Invalid USM_LOG_ENABLE '$log_en' (true/false)."
      ;;
  esac

  local ss_to="${USM_IDLE_SCREENSAVER_TIMEOUT:-0}"
  local off_to="${USM_IDLE_SCREEN_OFF_TIMEOUT:-600}"
  local ss_valid=true
  local off_valid=true
  if [[ -n "$ss_to" ]] && ! [[ "$ss_to" =~ ^(0|[1-9][0-9]*)$ ]]; then
    ss_valid=false
    _cfg_err \
      "Invalid USM_IDLE_SCREENSAVER_TIMEOUT '$ss_to' (decimal integer)."
  fi
  if [[ -n "$off_to" ]] && ! [[ "$off_to" =~ ^(0|[1-9][0-9]*)$ ]]; then
    off_valid=false
    _cfg_err \
      "Invalid USM_IDLE_SCREEN_OFF_TIMEOUT '$off_to' (decimal integer)."
  fi

  # 3. Warn-only risk & consistency checks.
  if [[ "$ss_valid" == "true" && -n "$ss_to" ]] && (( 10#$ss_to > 0 )); then
    if [[ -z "${USM_IDLE_SCREENSAVER_CMD:-}" ]]; then
      _cfg_warn \
        "USM_IDLE_SCREENSAVER_TIMEOUT > 0 but USM_IDLE_SCREENSAVER_CMD empty."
    fi
    if [[ "$off_valid" == "true" && -n "$off_to" ]] && \
       (( 10#$off_to > 0 && 10#$ss_to >= 10#$off_to )); then
      _cfg_warn \
        "USM_IDLE_SCREENSAVER_TIMEOUT >= USM_IDLE_SCREEN_OFF_TIMEOUT."
    fi
  fi
  if [[ "$audio_state" == "$AUDIO_STATE_ON" ]]; then
    _cfg_warn \
      "USM_HDMI_AUDIO_DEFAULT_STATE='on' may risk CM5 hotplug crashes."
  fi
  if [[ "$USM_HDMI_IDLE_MODE" == "$HDMI_IDLE_ENABLE" ]]; then
    _cfg_warn \
      "USM_HDMI_IDLE_MODE='enable' may trigger HPD drops on some monitors."
  fi

  return "$has_err"
}

_unset_usm_conf_vars() {
  unset USM_MODE USM_EXT_RES USM_EXT_SCALE USM_EXT_POS \
    USM_IDLE_SCREEN_OFF_TIMEOUT USM_HDMI_IDLE_MODE \
    USM_IDLE_SCREENSAVER_TIMEOUT USM_IDLE_SCREENSAVER_CMD \
    USM_IDLE_SCREENSAVER_STOP_CMD USM_HDMI_AUDIO_DEFAULT_STATE \
    USM_HOOKS_ENABLE USM_LOG_ENABLE USM_HDMI_DISABLE_SWAYIDLE \
    USM_HDMI_DISABLE_SCREEN_OFF USM_ENABLE_HW_POWER_CONTROL \
    USM_HDMI_DRM_FORCE_OFF USM_IDLE_SCREEN_OFF_CMD USM_IDLE_SCREEN_ON_CMD
}

reload_config() {
  if [[ ! -f "$CONF_FILE" ]]; then
    log "Warning: SIGHUP received, but $CONF_FILE is missing. Ignored."
    return 0
  fi
  if ! (
    set -euo pipefail
    _unset_usm_conf_vars
    # shellcheck disable=SC1090
    source "$CONF_FILE"
    usm_validate_config --quiet
  ); then
    log "Error: Invalid config at $CONF_FILE on SIGHUP; keeping prior config."
    return 0
  fi
  _unset_usm_conf_vars
  # shellcheck disable=SC1090
  source "$CONF_FILE"
  usm_validate_config || true
  set_log_file_var
  log "Configuration reloaded via SIGHUP."
}

# ==============================================================================
# update_conf
#
# Updates or appends a key=value pair in the USM configuration file.
# If the key already exists its value is replaced; otherwise a new
# line is appended.
#
# Globals:
#   CONF_FILE
# Arguments:
#   $1 - key: The configuration key name.
#   $2 - val: The value to set.
# Outputs:
#   Modifies the configuration file.
# Returns:
#   0 on success.
# ==============================================================================
update_conf() {
  local key="$1"
  local val="$2"
  if grep -q "^${key}=" "$CONF_FILE"; then
    sed -i "s/^${key}=.*/${key}=\"${val}\"/" "$CONF_FILE"
  else
    echo "${key}=\"${val}\"" >> "$CONF_FILE"
  fi
}

# ==============================================================================
# setup_runtime_dir
#
# Determines and creates a writable runtime directory for USM.
# Applies fallbacks if the primary XDG_RUNTIME_DIR is unavailable.
#
# Globals:
#   USM_RUN_DIR (writes)
# Arguments:
#   None
# Outputs:
#   Writes logs to stdout if fallbacks are used.
# Returns:
#   0 on success.
# ==============================================================================
setup_runtime_dir() {
  local dirs=()
  if [[ -n "${USM_RUN_DIR_OVERRIDE:-}" ]]; then
    dirs+=("$USM_RUN_DIR_OVERRIDE")
  fi
  dirs+=(
    "${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/usm"
    "/tmp/usm_$(id -u)"
    "$HOME/.local/state/usm/run"
  )

  local d
  for d in "${dirs[@]}"; do
    local err_msg
    if err_msg=$(mkdir -p "$d" 2>&1); then
      if [[ -w "$d" ]]; then
        USM_RUN_DIR="$d"
        return 0
      else
        log "Warning: Directory $d created but is not writable."
      fi
    else
      log "Warning: Failed to create $d. Error: $err_msg"
    fi
  done

  USM_RUN_DIR="/tmp"
  log "Error: All runtime directories failed. Using fallback: $USM_RUN_DIR"
  return 0
}

_usm_write_runtime_state() {
  local dstate="$1"
  setup_runtime_dir
  local hdmi="false"
  if is_ext_connected || _is_hdmi_sysfs_off_active; then
    hdmi="true"
  fi
  local tmp="${USM_RUN_DIR}/runtime_state.tmp.$$"
  if printf 'DISPLAY_STATE=%s\nHDMI_CONNECTED=%s\n' "$dstate" "$hdmi" \
     > "$tmp" 2>/dev/null; then
    mv -f "$tmp" "${USM_RUN_DIR}/runtime_state" 2>/dev/null || rm -f "$tmp"
  else
    rm -f "$tmp" 2>/dev/null || true
  fi
}

_usm_sync_runtime_state() {
  local int_on="false" ext_on="false"
  usm_is_screen_on "$SCREEN_OUT_INT" && int_on="true"
  usm_is_screen_on "$SCREEN_OUT_EXT" && ext_on="true"
  if [[ "$int_on" == "true" && "$ext_on" == "true" ]]; then
    _usm_write_runtime_state "$MODE_DUAL"
  elif [[ "$ext_on" == "true" ]]; then
    _usm_write_runtime_state "$MODE_EXT"
  elif [[ "$int_on" == "true" ]]; then
    _usm_write_runtime_state "$MODE_INT"
  else
    _usm_write_runtime_state "off"
  fi
}

_usm_get_manual_mode() {
  [[ -n "${USM_RUN_DIR:-}" ]] || setup_runtime_dir
  local mf="${USM_RUN_DIR:-}/manual_mode"
  [[ -n "${USM_RUN_DIR:-}" && -f "$mf" ]] || return 0
  local val=""
  val=$(cat "$mf" 2>/dev/null || true)
  case "$val" in
    "$MODE_INT"|"$MODE_EXT"|"$MODE_DUAL") printf "%s\n" "$val" ;;
  esac
}

_usm_set_manual_mode() {
  local m="$1"
  setup_runtime_dir
  local tmp="${USM_RUN_DIR}/manual_mode.tmp.$$"
  if printf '%s\n' "$m" > "$tmp" 2>/dev/null; then
    mv -f "$tmp" "${USM_RUN_DIR}/manual_mode" 2>/dev/null || rm -f "$tmp"
  else
    rm -f "$tmp" 2>/dev/null || true
  fi
}

_usm_clear_manual_mode() {
  [[ -z "${USM_RUN_DIR:-}" ]] || rm -f "$USM_RUN_DIR/manual_mode"
}

# ==============================================================================
# _with_display_lock
#
# Serializes display/sysfs mutations across concurrent USM processes using
# flock on a dynamic FD in the current shell (no subshell, so LAST_STATE and
# WAYLAND_DISPLAY mutations persist). Re-entrant via non-exported guard.
# ==============================================================================
_with_display_lock() {
  if [[ "${USM_DISPLAY_LOCK_HELD:-0}" == "1" ]] || \
     ! command -v flock >/dev/null 2>&1; then
    "$@"
    return "$?"
  fi
  setup_runtime_dir
  local lock_path="$USM_RUN_DIR/usm_display.lock"
  local lock_fd=""
  exec {lock_fd}>"$lock_path"
  if ! flock -w 10 "$lock_fd"; then
    exec {lock_fd}>&-
    log "Warning: timed out waiting for display lock ($lock_path)."
    return 1
  fi
  USM_DISPLAY_LOCK_HELD=1
  _USM_LOCK_FD="$lock_fd"
  local rc=0
  "$@" || rc=$?
  _USM_LOCK_FD=""
  USM_DISPLAY_LOCK_HELD=0
  flock -u "$lock_fd" || true
  exec {lock_fd}>&-
  return "$rc"
}

_is_ext_idle_off_active() {
  local lock_file="${USM_RUN_DIR:-}/idle_off.lock"
  [[ -n "${USM_RUN_DIR:-}" && -f "$lock_file" ]] || return 1
  local state=""
  state=$(cat "$lock_file" 2>/dev/null || true)
  [[ "$state" == "$MODE_EXT" || "$state" == "$MODE_DUAL" || \
     "$state" == "$MODE_EXT_SYSFS" || "$state" == "$MODE_DUAL_SYSFS" ]]
}

_is_sysfs_idle_off_state() {
  [[ "${1:-}" == "$MODE_EXT_SYSFS" || "${1:-}" == "$MODE_DUAL_SYSFS" ]]
}

_is_hdmi_sysfs_off_active() {
  [[ -n "${USM_RUN_DIR:-}" && -f "$USM_RUN_DIR/hdmi_sysfs_off.lock" ]]
}

_usm_can_hdmi_sysfs_off() {
  local sp=""
  sp=$(_get_hdmi_drm_status_path)
  [[ -n "$sp" && -w "$sp" ]]
}

_usm_is_hdmi_sysfs_status_off() {
  local sp=""
  sp=$(_get_hdmi_drm_status_path)
  [[ -n "$sp" && -r "$sp" && "$(cat "$sp" 2>/dev/null || true)" == "off" ]]
}

_usm_restore_hdmi_from_sysfs_off() {
  _is_hdmi_sysfs_off_active || return 0
  log "Restoring $SCREEN_OUT_EXT from hdmi_sysfs_off via detect..."
  _usm_hdmi_sysfs_detect_and_wait 20
  rm -f "$USM_RUN_DIR/hdmi_sysfs_off.lock"
  if is_ext_connected || usm_is_screen_detected "$SCREEN_OUT_EXT"; then
    sleep 1
    return 0
  fi
  log "HDMI unplugged during hdmi_sysfs_off; keeping $SCREEN_OUT_INT ON."
  _usm_clear_manual_mode
  _usm_write_runtime_state "$MODE_INT"
  touch "$USM_RUN_DIR/state_dirty"
  notify_user "External display not detected."
  return 1
}

_get_hdmi_drm_status_path() {
  local stat_dir
  stat_dir=$(find "$DRM_PATH" -maxdepth 1 -name "card*-$SCREEN_OUT_EXT" \
    2>/dev/null | head -n 1 || true)
  if [[ -n "$stat_dir" && -f "$stat_dir/status" ]]; then
    printf "%s/status\n" "$stat_dir"
  fi
}

_usm_hdmi_sysfs_off() {
  local status_path
  status_path=$(_get_hdmi_drm_status_path)
  if [[ -z "$status_path" || ! -w "$status_path" ]]; then
    log "Error: $SCREEN_OUT_EXT DRM status unwritable (${status_path:-none})."
    return 1
  fi
  if ! usm_is_screen_on "$SCREEN_OUT_EXT"; then
    log "Warning: Refusing sysfs-off while $SCREEN_OUT_EXT is not enabled."
    return 1
  fi
  if ! printf "off\n" > "$status_path" 2>/dev/null; then
    log "Error: Failed to write 'off' to $status_path."
    return 1
  fi
  local i=0
  while (( i < 15 )); do
    if ! usm_is_screen_detected "$SCREEN_OUT_EXT"; then
      return 0
    fi
    sleep 0.2
    i=$((i + 1))
  done
  log "Warning: $SCREEN_OUT_EXT still detected after sysfs off; restoring."
  printf "detect\n" > "$status_path" 2>/dev/null || true
  return 1
}

_usm_hdmi_sysfs_detect_and_wait() {
  local wait_polls="${1:-15}"
  local status_path
  status_path=$(_get_hdmi_drm_status_path)
  if [[ -z "$status_path" || ! -w "$status_path" ]]; then
    return 0
  fi
  printf "detect\n" > "$status_path" 2>/dev/null || true
  local i=0
  while (( i < wait_polls )); do
    if is_ext_connected || usm_is_screen_detected "$SCREEN_OUT_EXT"; then
      return 0
    fi
    sleep 0.2
    i=$((i + 1))
  done
  return 0
}

_clear_manual_off_and_restore_swayidle() {
  local manual_lock="${USM_RUN_DIR:-}/manual_off.lock"
  [[ -n "${USM_RUN_DIR:-}" && -f "$manual_lock" ]] || return 0
  rm -f "$manual_lock"
  if [[ "${USM_HDMI_IDLE_MODE:-$HDMI_IDLE_NO_SCREEN_OFF}" != \
        "$HDMI_IDLE_DISABLE" ]] || ! is_ext_connected; then
    cmd_start_swayidle || true
  fi
}

_is_hdmi_dpms_on() {
  command -v wlopm >/dev/null 2>&1 || return 1
  local opm_out=""
  opm_out=$(wlopm 2>/dev/null || true)
  grep -qx "${SCREEN_OUT_EXT} on" <<< "$opm_out"
}

_reconcile_external_wake() {
  local lock_file="${USM_RUN_DIR:-}/idle_off.lock"
  [[ -n "${USM_RUN_DIR:-}" ]] || return 0
  if [[ ! -f "$lock_file" ]]; then
    if [[ -f "$USM_RUN_DIR/manual_off.lock" ]] && \
       usm_is_screen_on "$SCREEN_OUT_INT"; then
      log "External DSI wake detected: clearing stale manual_off.lock."
      _clear_manual_off_and_restore_swayidle
    fi
    return 0
  fi
  local state=""
  state=$(cat "$lock_file" 2>/dev/null || true)
  _is_sysfs_idle_off_state "$state" && return 0
  local woken=false
  if [[ "$state" == "$MODE_EXT" ]] && _is_hdmi_dpms_on; then
    woken=true
  elif [[ "$state" == "$MODE_INT" ]] && usm_is_screen_on "$SCREEN_OUT_INT"; then
    woken=true
  elif [[ "$state" == "$MODE_DUAL" ]] && _is_hdmi_dpms_on && \
       usm_is_screen_on "$SCREEN_OUT_INT"; then
    woken=true
  fi
  if [[ "$woken" == "true" ]]; then
    log "External wake detected ($state): clearing stale idle_off.lock."
    rm -f "$lock_file"
    _clear_manual_off_and_restore_swayidle
  fi
}


################################################################################
# 3. Hardware & State
################################################################################

# ==============================================================================
# check_hdmi_state
#
# Checks whether the external HDMI display is physically connected by
# reading the DRM sysfs status file and verifying EDID data is present.
#
# Globals:
#   DRM_PATH
#   SCREEN_OUT_EXT
#   STATE_HDMI_CONN
#   STATE_HDMI_DISC
# Arguments:
#   None
# Outputs:
#   Writes "connected" or "disconnected" to stdout.
# Returns:
#   0 on success.
# ==============================================================================
check_hdmi_state() {
  local stat_dir
  stat_dir=$(
    find "$DRM_PATH" -maxdepth 1 \
      -name "card*-$SCREEN_OUT_EXT" \
      | head -n 1
  )

  if [[ -z "$stat_dir" ]]; then
    printf "%s\n" "$STATE_HDMI_DISC"
    return
  fi

  local status
  local edid_size
  status=$(cat "$stat_dir/status" 2>/dev/null || echo "disconnected")
  edid_size=$(wc -c < "$stat_dir/edid" 2>/dev/null || echo "0")

  if [[ "$status" == "$STATE_HDMI_CONN" ]] && (( edid_size > 0 )); then
    printf "%s\n" "$STATE_HDMI_CONN"
  else
    printf "%s\n" "$STATE_HDMI_DISC"
  fi
}

# ==============================================================================
# is_ext_connected
#
# Returns true (exit 0) if the external HDMI display is connected,
# false (exit 1) otherwise.
#
# Globals:
#   STATE_HDMI_CONN
# Arguments:
#   None
# Outputs:
#   None
# Returns:
#   0 if connected, 1 otherwise.
# ==============================================================================
is_ext_connected() {
  [[ "$(check_hdmi_state)" == "$STATE_HDMI_CONN" ]]
}

# ==============================================================================
# check_display_state
#
# Checks whether a given display output matches the expected enabled
# state by querying wlr-randr.
#
# Globals:
#   None
# Arguments:
#   $1 - output: The output name (e.g. DSI-2, HDMI-A-1).
#   $2 - expected: "$FLAG_YES" to expect enabled,
#        "$FLAG_NO" to expect disabled.
# Outputs:
#   None
# Returns:
#   0 if the output state matches expected, 1 otherwise.
# ==============================================================================
check_display_state() {
  local output="$1"
  local expected="$2"
  if usm_is_screen_on "$output"; then
    [[ "$expected" == "$FLAG_YES" ]]
  else
    [[ "$expected" == "$FLAG_NO" ]]
  fi
}

# ==============================================================================
# is_state_matching
#
# Checks whether the current display configuration matches a target mode
# by verifying the enabled/disabled state of each output.
#
# Globals:
#   MODE_EXT
#   MODE_INT
#   MODE_DUAL
#   SCREEN_OUT_INT
#   SCREEN_OUT_EXT
# Arguments:
#   $1 - target: Target mode: int, ext, or dual.
# Outputs:
#   None
# Returns:
#   0 if the current state matches the target mode, 1 otherwise.
# ==============================================================================
is_state_matching() {
  local target="$1"
  case "$target" in
    "$MODE_EXT")
      check_display_state "$SCREEN_OUT_INT" "$FLAG_NO" \
        && check_display_state "$SCREEN_OUT_EXT" "$FLAG_YES"
      ;;
    "$MODE_INT")
      check_display_state "$SCREEN_OUT_INT" "$FLAG_YES" \
        && check_display_state "$SCREEN_OUT_EXT" "$FLAG_NO"
      ;;
    "$MODE_DUAL")
      check_display_state "$SCREEN_OUT_INT" "$FLAG_YES" \
        && check_display_state "$SCREEN_OUT_EXT" "$FLAG_YES"
      ;;
    *)
      return 1
      ;;
  esac
}

# ==============================================================================
# usm_is_screen_detected
#
# Checks if a specific screen output is currently detected by the Wayland
# compositor using wlr-randr.
#
# Globals:
#   None
# Arguments:
#   $1 - target_screen: The name of the screen output (e.g. HDMI-A-1).
# Outputs:
#   None
# Returns:
#   0 if the screen is detected, 1 otherwise.
# ==============================================================================
usm_is_screen_detected() {
  local target_screen="$1"
  local ret=0

  wlr-randr 2>/dev/null \
    | awk '/^[a-zA-Z0-9_-]+/ {print $1}' \
    | grep -qx "$target_screen" || ret=$?

  return "$ret"
}

# ==============================================================================
# usm_is_screen_on
#
# Checks whether a specified Wayland output is currently enabled via wlr-randr.
#
# Globals:
#   None
# Arguments:
#   $1 - target_screen: The name of the screen output (e.g. HDMI-A-1).
# Outputs:
#   None
# Returns:
#   0 if the screen is enabled, 1 otherwise.
# ==============================================================================
usm_is_screen_on() {
  local target_screen="$1"
  local is_target_screen_enabled
  local wlr_out
  wlr_out=$(wlr-randr 2>/dev/null || true)
  is_target_screen_enabled=$(
    printf '%s\n' "$wlr_out" | awk -v sc="$target_screen" '
      $1 == sc { found = 1 }
      found && $1 == "Enabled:" { print $2; exit }
    ' || true
  )
  if [[ "$is_target_screen_enabled" == "$FLAG_YES" ]]; then
    return 0
  else
    return 1
  fi
}

_usm_wait_output_state() {
  local target="$1"
  local expected="$2"
  local max_polls="${3:-5}"
  local interval="${4:-0.2}"
  local i=0
  while (( i < max_polls )); do
    if [[ "$expected" == "$FLAG_YES" ]]; then
      usm_is_screen_on "$target" && return 0
    else
      ! usm_is_screen_on "$target" && return 0
    fi
    i=$((i + 1))
    (( i < max_polls )) && sleep "$interval"
  done
  return 1
}

# ==============================================================================
# usm_get_current_usm_mode
#
# Determines the current display mode by checking hardware connectivity via
# wlr-randr and combining it with the configured USM_MODE target.
#
# Globals:
#   SCREEN_OUT_EXT
#   SCREEN_OUT_INT
#   USM_MODE
#   MODE_EXT
#   MODE_DUAL
#   MODE_INT
# Arguments:
#   None
# Outputs:
#   Writes the resulting mode string to stdout ("ext", "dual", "int", "none").
# Returns:
#   0 on success.
# ==============================================================================
usm_get_current_usm_mode() {
  local has_ext=1
  local has_int=1

  while read -r line; do
    if [[ "$line" =~ ^([a-zA-Z0-9_-]+) ]]; then
      local out="${BASH_REMATCH[1]}"
      if [[ "$out" == "$SCREEN_OUT_EXT" ]]; then
        has_ext=0
      elif [[ "$out" == "$SCREEN_OUT_INT" ]]; then
        has_int=0
      fi
    fi
  done < <(wlr-randr 2>/dev/null || true)

  if [[ $has_ext -eq 0 ]]; then
    if [[ "${USM_MODE:-$CONF_MODE_SINGLE}" == "$CONF_MODE_SINGLE" ]]; then
      printf "%s\n" "$MODE_EXT"
    else
      printf "%s\n" "$MODE_DUAL"
    fi
  elif [[ $has_int -eq 0 ]]; then
    printf "%s\n" "$MODE_INT"
  else
    printf "%s\n" "$MODE_NONE"
  fi
}

# ==============================================================================
# _get_backlight_path
#
# Helper function to find the sysfs path for the internal screen backlight.
#
# Globals:
#   SYSFS_ROOT
# Arguments:
#   None
# Outputs:
#   Writes the backlight path to stdout.
# Returns:
#   Always 0.
# ==============================================================================
_get_backlight_path() {
  find "$SYSFS_ROOT/class/backlight" \
    -maxdepth 1 -mindepth 1 2>/dev/null \
    | head -n 1 || true
}

# ==============================================================================
# _stop_kanshi_if_running
#
# Synchronously stops the current user's /usr/bin/kanshi (launched by default
# from /etc/xdg/labwc/autostart on Raspberry Pi OS Trixie) so it cannot race
# with USM over zwlr_output_management_v1. Polls up to 1s to confirm exit.
#
# Returns:
#   Always 0.
# ==============================================================================
_stop_kanshi_if_running() {
  local uid
  uid=$(id -u)
  if ! pgrep -u "$uid" -x "kanshi" >/dev/null 2>&1; then
    return 0
  fi
  log "Stopping background kanshi to prevent display conflicts..."
  pkill -u "$uid" -x "kanshi" 2>/dev/null || true
  local attempt=0
  while (( attempt < 10 )); do
    if ! pgrep -u "$uid" -x "kanshi" >/dev/null 2>&1; then
      log "Background kanshi stopped."
      return 0
    fi
    sleep 0.1
    attempt=$((attempt + 1))
  done
  log "Warning: background kanshi still running after 1s timeout."
  return 0
}





################################################################################
# 4. Wayland & Swayidle
################################################################################

# ==============================================================================
# _build_wlr_internal_cmd
#
# Helper function to build the wlr-randr internal screen parameters.
#
# Globals:
#   SCREEN_ENABLED_SKIP, SCREEN_OUT_INT, SCREEN_ENABLED_YES,
#   SCREEN_RES_720_1280, SCREEN_TRANS_RIGHT, SCREEN_POS_INT
# Arguments:
#   $1 - int_enabled: SCREEN_ENABLED_YES or SCREEN_ENABLED_NO or SKIP
#   $2 - has_int: 0 if detected, 1 if not
#   $3 - int_ref_cmd: nameref to the array holding the command
# Outputs:
#   Writes logs to stdout/log file.
# Returns:
#   0 on success.
# ==============================================================================
_build_wlr_internal_cmd() {
  local int_enabled="$1"
  local has_int="$2"
  local -n int_ref_cmd="$3"

  if [[ "$int_enabled" == "$SCREEN_ENABLED_SKIP" ]]; then
    log "Internal screen ($SCREEN_OUT_INT) config explicitly skipped."
  elif [[ "$has_int" -eq 0 ]]; then
    if [[ "$int_enabled" == "$SCREEN_ENABLED_YES" ]]; then
      int_ref_cmd+=(
        "--output" "$SCREEN_OUT_INT"
        "--on"
        "--mode" "$SCREEN_RES_720_1280"
        "--transform" "$SCREEN_TRANS_RIGHT"
        "--pos" "$SCREEN_POS_INT"
      )
    else
      int_ref_cmd+=("--output" "$SCREEN_OUT_INT" "--off")
    fi
    log "Internal screen ($SCREEN_OUT_INT) config added."
  else
    log "Internal screen ($SCREEN_OUT_INT) not detected. Skipped."
  fi
  return 0
}

# ==============================================================================
# _build_wlr_external_cmd
#
# Helper function to build the wlr-randr external screen parameters.
#
# Globals:
#   SCREEN_ENABLED_SKIP, SCREEN_OUT_EXT, SCREEN_ENABLED_YES,
#   SCREEN_TRANS_NORMAL, SCREEN_POS_EXT
# Arguments:
#   $1 - ext_enabled: SCREEN_ENABLED_YES or SCREEN_ENABLED_NO or SKIP
#   $2 - has_ext: 0 if detected, 1 if not
#   $3 - ext_mode: The resolution/mode to apply (empty for preferred)
#   $4 - ext_ref_cmd: nameref to the array holding the command
# Outputs:
#   Writes logs to stdout/log file.
# Returns:
#   0 on success.
# ==============================================================================
_has_wlr_preferred_mode() {
  local wlr_out="$1"
  local target="$2"
  printf '%s\n' "$wlr_out" | awk -v sc="$target" '
    /^[^[:space:]]/ { in_out = ($1 == sc); in_modes = 0; next }
    in_out && /^[[:space:]]+Modes:/ { in_modes = 1; next }
    in_out && in_modes && /^[[:space:]]{2}[^[:space:]]/ { in_modes = 0 }
    in_out && in_modes && /\(preferred(,|\))/ { found = 1; exit }
    END { exit !found }
  '
}

_build_wlr_external_cmd() {
  local ext_enabled="$1"
  local has_ext="$2"
  local ext_mode="${3:-}"
  local -n ext_ref_cmd="$4"
  local has_ext_pref="${5:-1}"

  if [[ "$ext_enabled" == "$SCREEN_ENABLED_SKIP" ]]; then
    log "External screen ($SCREEN_OUT_EXT) config explicitly skipped."
  elif [[ "$has_ext" -eq 0 ]]; then
    if [[ "$ext_enabled" == "$SCREEN_ENABLED_YES" ]]; then
      ext_ref_cmd+=("--output" "$SCREEN_OUT_EXT" "--on")
      if [[ -n "$ext_mode" ]]; then
        ext_ref_cmd+=("--mode" "$ext_mode")
      elif [[ "$has_ext_pref" -eq 0 ]]; then
        ext_ref_cmd+=("--preferred")
      fi
      ext_ref_cmd+=(
        "--transform" "$SCREEN_TRANS_NORMAL"
        "--pos" "$SCREEN_POS_EXT"
      )
    else
      ext_ref_cmd+=("--output" "$SCREEN_OUT_EXT" "--off")
    fi
    log "External screen ($SCREEN_OUT_EXT) config added."
  else
    log "External screen ($SCREEN_OUT_EXT) not detected. Skipped."
  fi
  return 0
}

# ==============================================================================
# exec_wlr_randr
#
# Execute wlr-randr with per-screen parameters.
#
# Globals:
#   SCREEN_OUT_INT
#   SCREEN_OUT_EXT
#   SCREEN_ENABLED_YES
#   SCREEN_RES_720_1280
#   SCREEN_TRANS_RIGHT
#   SCREEN_POS_INT
#   SCREEN_POS_EXT
#   SCREEN_TRANS_NORMAL
# Arguments:
#   $1 - int_enabled: SCREEN_ENABLED_YES or SCREEN_ENABLED_NO
#   $2 - ext_enabled: SCREEN_ENABLED_YES or SCREEN_ENABLED_NO
#   $3 - ext_mode: SCREEN_RES_1024_768, SCREEN_RES_2560_1440, etc.
# Outputs:
#   Writes execution logs to stdout/log file.
# Returns:
#   0 on success, 1 on failure.
# ==============================================================================
exec_wlr_randr() {
  local int_enabled="$1"
  local ext_enabled="$2"
  local ext_mode="${3:-}"
  local max_retries="${4:-$WLR_RETRY_MAX}"

  auto_update_wayland_display

  local full_cmd=(wlr-randr)
  local wlr_output
  local rc_wlr=0
  wlr_output=$(wlr-randr 2>&1) || rc_wlr=$?

  if [[ $rc_wlr -ne 0 ]]; then
    local err_msg="Error: wlr-randr failed to connect to display "
    err_msg+="(exit code: $rc_wlr, output: $wlr_output)"
    log "$err_msg"
    return 1
  fi

  local active_outputs=()
  mapfile -t active_outputs < <(
    printf "%s\n" "$wlr_output" \
      | grep -E "^[a-zA-Z0-9_-]+" \
      | awk '{print $1}'
  )

  local has_int=1
  local has_ext=1
  local noop_output=""
  local o
  for o in "${active_outputs[@]}"; do
    if [[ "$o" == "$SCREEN_OUT_INT" ]]; then
      has_int=0
    elif [[ "$o" == "$SCREEN_OUT_EXT" ]]; then
      has_ext=0
    elif [[ "$o" =~ ^NOOP ]]; then
      noop_output="$o"
    fi
  done

  log "Detected outputs: ${active_outputs[*]}"

  local has_ext_pref=1
  if [[ "$has_ext" -eq 0 ]] && \
     _has_wlr_preferred_mode "$wlr_output" "$SCREEN_OUT_EXT"; then
    has_ext_pref=0
  fi

  _build_wlr_internal_cmd "$int_enabled" "$has_int" full_cmd
  _build_wlr_external_cmd "$ext_enabled" "$has_ext" "$ext_mode" \
    full_cmd "$has_ext_pref"

  # Prevent blackout: do not disable internal screen if requested external
  # screen is missing.
  if [[ "$ext_enabled" == "$SCREEN_ENABLED_YES" && \
        "$has_ext" -ne 0 && \
        "$int_enabled" == "$SCREEN_ENABLED_NO" ]]; then
    local err_msg="Error: External screen ($SCREEN_OUT_EXT) requested ON but "
    err_msg+="not detected. Aborting to prevent blackout."
    log "$err_msg"
    return 1
  fi

  if (( ${#full_cmd[@]} == 1 )); then
    log "Error: No target outputs configured. Aborting."
    return 1
  fi

  local attempt=1
  local rc=0
  local wlr_out=""
  while (( attempt <= max_retries )); do
    # Pre-cleanup: Gracefully disable placeholder output (NOOP) if present
    # to prevent coordinate overlap conflicts.
    if [[ -n "$noop_output" ]]; then
      log "Pre-cleanup: Disabling placeholder output $noop_output..."
      wlr-randr --output "$noop_output" --off >/dev/null 2>&1 || true
    fi

    log "Final command (attempt $attempt/$max_retries): ${full_cmd[*]}"

    rc=0
    wlr_out=""
    wlr_out=$("${full_cmd[@]}" 2>&1) || rc=$?

    if [[ $rc -eq 0 ]]; then
      log "exec_wlr_randr succeeded."
      return 0
    fi

    log "exec_wlr_randr failed (attempt $attempt/$max_retries, rc: $rc)."
    [[ -n "$wlr_out" ]] && log "exec_wlr_randr output: $wlr_out"
    if [[ "$wlr_out" == *"failed to connect to display"* ]]; then
      log "Error: Wayland compositor unreachable. Aborting retries."
      return 1
    fi
    if (( attempt < max_retries )); then
      sleep "$RETRY_DELAY_SEC"
    fi
    attempt=$((attempt + 1))
  done

  return 1
}

# ==============================================================================
# wait_for_compositor
#
# Blocks until the Wayland compositor is ready by polling wlr-randr
# once per second. Used at startup before applying any display config.
#
# Globals:
#   None
# Arguments:
#   None
# Outputs:
#   Writes waiting status logs.
# Returns:
#   0 on success.
# ==============================================================================
wait_for_compositor() {
  log "Waiting for Wayland compositor..."
  while ! wlr-randr >/dev/null 2>&1; do
    sleep 1
  done
  log "Wayland compositor is ready."
}

# ==============================================================================
# _test_wayland_socket
#
# Tests if a given Wayland socket is active by running wlr-randr against it.
#
# Globals:
#   None
# Arguments:
#   $1 - socket_name (e.g., wayland-0)
# Outputs:
#   Writes a probing log to standard output.
# Returns:
#   0 if the socket is alive, 1 otherwise.
# ==============================================================================
_test_wayland_socket() {
  local socket="$1"
  log "Probing socket: $socket..."
  WAYLAND_DISPLAY="$socket" wlr-randr >/dev/null 2>&1
}

# ==============================================================================
# _apply_wayland_socket
#
# Updates the system environment and notifies the user of the socket change.
#
# Globals:
#   WAYLAND_DISPLAY (Write)
# Arguments:
#   $1 - socket_name (e.g., wayland-0)
# Outputs:
#   Writes an application log to standard output.
#   Sends a desktop notification.
# Returns:
#   0 on normal completion.
# ==============================================================================
_apply_wayland_socket() {
  local socket="$1"
  log "Applying active socket: $socket..."
  export WAYLAND_DISPLAY="$socket"
  systemctl --user import-environment WAYLAND_DISPLAY 2>/dev/null || true
  notify-send "USM" "WAYLAND_DISPLAY auto-updated to $socket" \
    2>/dev/null || true
}

# ==============================================================================
# auto_update_wayland_display
#
# Automatically detects and updates WAYLAND_DISPLAY if the environment is out of
# sync. This function checks $XDG_RUNTIME_DIR for Wayland socket lock files.
#
# Principle:
# - Single lock: Fast path, blindly trusts and applies the socket.
# - Multiple locks: Probes current cache first; if dead, actively probes others
#   descendingly to prevent race conditions and connect to the living socket.
#
# Globals:
#   XDG_RUNTIME_DIR (Read)
#   WAYLAND_DISPLAY (Read/Write)
# Arguments:
#   None
# Outputs:
#   Writes status or warning logs to standard output.
# Returns:
#   0 on normal completion.
# ==============================================================================
auto_update_wayland_display() {
  local runtime_dir="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
  local lock_files=("$runtime_dir"/wayland-*.lock)
  local count="${#lock_files[@]}"

  # Guard 1: Zero locks
  if [[ "$count" -eq 0 || ! -e "${lock_files[0]}" ]]; then
    return 0
  fi

  # Guard 2: Single lock optimization
  if [[ "$count" -eq 1 ]]; then
    local socket_name
    socket_name=$(basename "${lock_files[0]%.lock}")
    if [[ "${WAYLAND_DISPLAY:-}" != "$socket_name" ]]; then
      log "Single lock found. Trusting $socket_name."
      _apply_wayland_socket "$socket_name"
    fi
    return 0
  fi

  # Guard 3: Fast path cache validation
  log "Validating current cache: ${WAYLAND_DISPLAY:-<unset>}"
  if [[ -n "${WAYLAND_DISPLAY:-}" ]] && \
     _test_wayland_socket "$WAYLAND_DISPLAY"; then
    log "Cache valid."
    return 0
  fi

  # Main logic: Active probing for multiple locks
  # Reverse sort the array to prioritize newer sockets (e.g., wayland-1)
  mapfile -t lock_files < <(printf "%s\n" "${lock_files[@]}" | sort -r)

  local socket_name
  for lock_file in "${lock_files[@]}"; do
    socket_name=$(basename "${lock_file%.lock}")
    if _test_wayland_socket "$socket_name"; then
      _apply_wayland_socket "$socket_name"
      return 0
    fi
  done

  # Fallback: All probed sockets are dead
  log "Error: All sockets dead."
}

# ==============================================================================
# cmd_stop_swayidle
#
# Terminates the swayidle process if it is currently running.
#
# Globals:
#   None
# Arguments:
#   None
# Outputs:
#   Writes execution logs to stdout/log file.
# Returns:
#   0 on success.
# ==============================================================================
cmd_stop_swayidle() {
  _with_display_lock _cmd_stop_swayidle_locked
}

_cmd_stop_swayidle_locked() {
  if ! pgrep -x "swayidle" >/dev/null 2>&1; then
    log "swayidle not running"
    return 0
  fi
  pkill -x "swayidle" || true
  local attempt=0
  while (( attempt < 10 )); do
    if ! pgrep -x "swayidle" >/dev/null 2>&1; then
      log "swayidle killed"
      return 0
    fi
    sleep 0.1
    attempt=$((attempt + 1))
  done
  log "Warning: swayidle still running after 1s timeout."
}

# ==============================================================================
# try_systemd_run
#
# Attempts to execute the given swayidle command via systemd-run.
# Uses timeout to prevent the command from hanging indefinitely during
# system shutdown when D-Bus might be unresponsive.
#
# Globals:
#   None
# Arguments:
#   $1 - swayidle_cmd: The command string to execute.
# Outputs:
#   None
# Returns:
#   0 if systemd-run exists and executes successfully, 1 otherwise.
# ==============================================================================
try_systemd_run() {
  local swayidle_cmd="$1"
  command -v systemd-run >/dev/null 2>&1 || return 1
  local systemd_args=(--user)
  if [[ -n "${WAYLAND_DISPLAY:-}" ]]; then
    systemd_args+=(--setenv="WAYLAND_DISPLAY=$WAYLAND_DISPLAY")
  fi
  timeout "$SYSTEMD_RUN_TIMEOUT_SEC" systemd-run \
    "${systemd_args[@]}" bash -c "$swayidle_cmd" 2>/dev/null
}

# ==============================================================================
# cmd_start_swayidle
#
# Starts the swayidle process by extracting its command from the autostart
# configuration file, provided it is not already running.
#
# Globals:
#   None
# Arguments:
#   None
# Outputs:
#   Writes execution logs to stdout/log file.
# Returns:
#   0 on success.
# ==============================================================================
cmd_start_swayidle() {
  _with_display_lock _cmd_start_swayidle_locked
}

_cmd_start_swayidle_locked() {
  if pgrep -x "swayidle" >/dev/null 2>&1; then
    log "swayidle already running"
    return 0
  fi

  auto_update_wayland_display

  local autostart_file="$HOME/.config/labwc/autostart"
  local swayidle_cmd=""

  if [[ -f "$autostart_file" ]] && \
     grep -qxF "# === USM Swayidle Config Start ===" "$autostart_file"; then
    local idle_mode="${USM_HDMI_IDLE_MODE:-$HDMI_IDLE_NO_SCREEN_OFF}"
    if [[ "$idle_mode" == "$HDMI_IDLE_DISABLE" ]] && is_ext_connected; then
      log "HDMI connected & USM_HDMI_IDLE_MODE=disable: skipping swayidle."
      return 0
    fi

    local args=(swayidle -w)
    local ss_to="${USM_IDLE_SCREENSAVER_TIMEOUT:-0}"
    local off_to="${USM_IDLE_SCREEN_OFF_TIMEOUT:-600}"
    local off_cmd="$HOME/.local/bin/usm-cli.sh idle-off"
    local on_cmd="$HOME/.local/bin/usm-cli.sh idle-on"
    local stop_ss="${USM_IDLE_SCREENSAVER_STOP_CMD:-}"
    if [[ -n "$stop_ss" ]]; then
      off_cmd="($stop_ss) || true; $off_cmd"
    fi

    local skip_screen_off=false
    if [[ "$idle_mode" == "$HDMI_IDLE_NO_SCREEN_OFF" ]] && \
       is_ext_connected; then
      skip_screen_off=true
      log "HDMI connected: skipping Stage 2 screen-off swayidle timeout."
    fi

    if [[ "$ss_to" =~ ^[1-9][0-9]*$ ]] && \
       [[ -n "${USM_IDLE_SCREENSAVER_CMD:-}" ]]; then
      args+=(timeout "$ss_to" "$USM_IDLE_SCREENSAVER_CMD")
    fi
    if [[ "$off_to" =~ ^[1-9][0-9]*$ ]] && \
       [[ "$skip_screen_off" != "true" ]]; then
      args+=(timeout "$off_to" "$off_cmd" resume "$on_cmd")
    fi
    if (( ${#args[@]} == 2 )); then
      log "All USM idle timeouts disabled. Skipping swayidle."
      return 0
    fi
    printf -v swayidle_cmd '%q ' "${args[@]}"
    swayidle_cmd="${swayidle_cmd% }"
  else
    if [[ ! -f "$autostart_file" ]]; then
      log "Autostart file $autostart_file not found"
      return 0
    fi
    swayidle_cmd=$(
      sed -n '/^[ \t]*swayidle/{:a; /\\$/{N; s/\\\n/ /; ba}; p; q}' \
        "$autostart_file"
    )
    swayidle_cmd=$(
      printf '%s' "$swayidle_cmd" | sed 's/[[:space:]]*&[[:space:]]*$//'
    )
  fi
  if [[ -z "$swayidle_cmd" ]]; then
    log "No swayidle command found in $autostart_file"
    return 0
  fi

  log "Executing via systemd-run: $swayidle_cmd"
  if ! try_systemd_run "$swayidle_cmd"; then
    log "Warning: Falling back to nohup to start swayidle"
    nohup bash -c "$swayidle_cmd" >/dev/null 2>&1 &
  fi

  local attempt=0
  while (( attempt < 10 )); do
    if pgrep -x "swayidle" >/dev/null 2>&1; then
      log "swayidle started successfully"
      return 0
    fi
    sleep 0.1
    attempt=$((attempt + 1))
  done
  log "Error: swayidle failed to start within 1s timeout."
  return 1
}

# ==============================================================================
# _restart_swayidle_on_hdmi_change
#
# Rebuilds swayidle arguments when the HDMI state changes, so that the Stage 2
# screen-off timeout is dropped while HDMI is connected
# (USM_HDMI_DISABLE_SCREEN_OFF) and restored after unplug. Only USM-managed
# swayidle is restarted; custom user swayidle configs are never touched.
# If an HDMI/dual idle-off is active, the HDMI output is woken and the lock is
# removed first, because no resume event will fire after the restart.
#
# Globals:
#   LAST_SWAYIDLE_HDMI_STATE
#   USM_RUN_DIR
#   STATE_HDMI_CONN
# Arguments:
#   $1 - hdmi_state: The current HDMI state.
# Outputs:
#   Writes execution logs to stdout/log file.
# Returns:
#   Always 0.
# ==============================================================================
_restart_swayidle_on_hdmi_change() {
  local hdmi_state="$1"
  [[ "$hdmi_state" != "$LAST_SWAYIDLE_HDMI_STATE" ]] || return 0

  local autostart_file="$HOME/.config/labwc/autostart"
  if [[ ! -f "$autostart_file" ]] || \
     ! grep -qxF "# === USM Swayidle Config Start ===" "$autostart_file"; then
    log "Custom swayidle config: USM_HDMI_IDLE_MODE not applied."
    LAST_SWAYIDLE_HDMI_STATE="$hdmi_state"
    return 0
  fi

  log "HDMI state is '$hdmi_state': restarting swayidle."
  cmd_stop_swayidle
  cmd_start_swayidle || true
  LAST_SWAYIDLE_HDMI_STATE="$hdmi_state"
  return 0
}

# ==============================================================================
# _sync_usm_swayidle_on_startup
#
# Rebuilds USM-managed swayidle once when the monitor daemon starts (including
# `usm restart`), ensuring edited usm.conf idle settings always take effect.
# Custom non-USM swayidle configs in autostart are never touched.
# ==============================================================================
_sync_usm_swayidle_on_startup() {
  local autostart_file="$HOME/.config/labwc/autostart"
  if [[ ! -f "$autostart_file" ]] || \
     ! grep -qxF "# === USM Swayidle Config Start ===" "$autostart_file"; then
    return 0
  fi

  local hdmi_state
  hdmi_state=$(check_hdmi_state)
  local idle_mode="${USM_HDMI_IDLE_MODE:-$HDMI_IDLE_NO_SCREEN_OFF}"
  log "Syncing USM-managed swayidle on daemon startup..."
  cmd_stop_swayidle
  if [[ "$idle_mode" != "$HDMI_IDLE_DISABLE" ]] || \
     [[ "$hdmi_state" != "$STATE_HDMI_CONN" ]]; then
    cmd_start_swayidle || true
  fi
  LAST_SWAYIDLE_HDMI_STATE="$hdmi_state"
}

# ==============================================================================
# manage_swayidle
#
# Manages swayidle based on HDMI state and USM_HDMI_IDLE_MODE:
#   - "disable": stops swayidle while HDMI is connected, restarts on unplug.
#   - "no-screen-off": restarts USM-managed swayidle on HDMI state change.
#   - "enable": leaves swayidle running across HDMI state changes.
# ==============================================================================
manage_swayidle() {
  local hdmi_state="$1"
  local idle_mode="${USM_HDMI_IDLE_MODE:-$HDMI_IDLE_NO_SCREEN_OFF}"
  local lock_file="${USM_RUN_DIR:-}/idle_off.lock"
  if [[ "$hdmi_state" == "$STATE_HDMI_CONN" && \
        -n "${USM_RUN_DIR:-}" && -f "$lock_file" ]]; then
    local stale_st=""
    stale_st=$(cat "$lock_file" 2>/dev/null || true)
    log "HDMI connected during idle-off ($stale_st): clearing stale lock."
    _is_sysfs_idle_off_state "$stale_st" && _usm_hdmi_sysfs_detect_and_wait 10
    if [[ "$stale_st" == "$MODE_EXT" || "$stale_st" == "$MODE_DUAL" ]]; then
      _usm_wake_hdmi_dpms || true
    fi
    rm -f "$lock_file"
  fi

  if [[ "$idle_mode" != "$HDMI_IDLE_DISABLE" ]]; then
    if [[ "$idle_mode" == "$HDMI_IDLE_NO_SCREEN_OFF" ]]; then
      _restart_swayidle_on_hdmi_change "$hdmi_state"
    fi
    return 0
  fi

  if [[ "$hdmi_state" == "$STATE_HDMI_CONN" ]]; then
    log "HDMI connected: stopping swayidle"
    cmd_stop_swayidle
    return 0
  fi

  if [[ "$hdmi_state" == "$STATE_HDMI_DISC" ]]; then
    log "HDMI disconnected: starting swayidle"
    cmd_start_swayidle || true
    return 0
  fi
}


################################################################################
# 5. Audio Management
################################################################################


# ==============================================================================
# get_hdmi_audio_device_ids
#
# Helper function to find all HDMI audio output device IDs.
#
# Globals:
#   AUDIO_DEVICE_HDMI
# Arguments:
#   None
# Outputs:
#   Writes the PipeWire device IDs (newline-separated) to stdout.
# Returns:
#   0 on success.
# ==============================================================================
get_hdmi_audio_device_ids() {
  pw-cli ls Device 2>/dev/null \
    | awk -v dev="$AUDIO_DEVICE_HDMI" \
        '$0 ~ dev {print id} {if($1=="id") id=$2}' \
    | tr -d ','
}

# ==============================================================================
# get_hdmi_audio_state
#
# Helper function to query the current active profile name for a device ID.
#
# Globals:
#   None
# Arguments:
#   $1 - id: The PipeWire device ID to query.
# Outputs:
#   Writes the active profile name string to stdout.
# Returns:
#   0 on success.
# ==============================================================================
get_hdmi_audio_state() {
  local id="$1"
  pw-cli e "$id" Profile 2>/dev/null \
    | awk -F '"' '/Profile:name/{getline; print $2}'
}

# ==============================================================================
# cmd_hdmi_audio_off
#
# Disables all HDMI audio output devices to prevent kernel crashes during
# hotplug events.
#
# Globals:
#   AUDIO_STATE_OFF
#   PROFILE_IDX_OFF
# Arguments:
#   None
# Outputs:
#   Writes execution logs to stdout/log file.
# Returns:
#   0 on success.
# ==============================================================================
cmd_hdmi_audio_off() {
  log "Executing cmd_hdmi_audio_off..."

  local ids=()
  mapfile -t ids < <(get_hdmi_audio_device_ids)

  local id
  for id in "${ids[@]}"; do
    [[ -z "$id" ]] && continue
    local state
    state=$(get_hdmi_audio_state "$id")
    if [[ "$state" == "$AUDIO_STATE_OFF" ]]; then
      log "HDMI Audio (ID: $id) is already Off. Skipped."
      continue
    fi

    wpctl set-profile "$id" "$PROFILE_IDX_OFF" 2>/dev/null || true
    log "HDMI Audio (ID: $id) is now set to Off."
  done

  log "cmd_hdmi_audio_off completed."
}

# ==============================================================================
# cmd_hdmi_audio_on
#
# Enables all HDMI audio output devices and sets their profile to Digital
# Stereo.
#
# Globals:
#   AUDIO_STATE_OFF
#   PROFILE_IDX_ON
# Arguments:
#   None
# Outputs:
#   Writes execution logs to stdout/log file.
# Returns:
#   0 on success.
# ==============================================================================
cmd_hdmi_audio_on() {
  log "Executing cmd_hdmi_audio_on..."

  local ids=()
  mapfile -t ids < <(get_hdmi_audio_device_ids)

  local id
  for id in "${ids[@]}"; do
    [[ -z "$id" ]] && continue
    local state
    state=$(get_hdmi_audio_state "$id")
    if [[ "$state" != "$AUDIO_STATE_OFF" && -n "$state" ]]; then
      log "HDMI Audio (ID: $id) is already On ($state). Skipped."
      continue
    fi

    wpctl set-profile "$id" "$PROFILE_IDX_ON" 2>/dev/null || true
    log "HDMI Audio (ID: $id) is now set to On (Digital Stereo)."
  done

  log "cmd_hdmi_audio_on completed."
}

# ==============================================================================
# cmd_hdmi_audio_state
#
# Checks and prints the current active profile name for each HDMI audio
# device using pw-cli.
#
# Globals:
#   None
# Arguments:
#   None
# Outputs:
#   Prints the audio state to stdout. If no devices are found, prints an
#   unknown state message.
# Returns:
#   0 on success.
# ==============================================================================
cmd_hdmi_audio_state() {
  local ids=()
  mapfile -t ids < <(get_hdmi_audio_device_ids)

  if [[ ${#ids[@]} -eq 0 || -z "${ids[0]}" ]]; then
    printf "HDMI Audio state: unknown (no device found or PipeWire not ready)\n"
    return 0
  fi

  local id
  for id in "${ids[@]}"; do
    [[ -z "$id" ]] && continue
    local state
    state=$(get_hdmi_audio_state "$id")
    printf "HDMI Audio (ID: %s) state: %s\n" "$id" "${state:-unknown}"
  done
}

# ==============================================================================
# init_hdmi_audio_default_async
#
# A background process that waits for PipeWire to detect HDMI audio devices,
# then applies the default audio state configured in the config file.
# It loops up to a maximum defined seconds to prevent blocking the monitor.
#
# Globals:
#   ASYNC_WAIT_MAX_SEC
#   AUDIO_DEVICE_HDMI
#   USM_HDMI_AUDIO_DEFAULT_STATE
#   AUDIO_STATE_OFF
#   AUDIO_STATE_ON
# Arguments:
#   None
# Outputs:
#   Writes execution logs to stdout/log file.
# Returns:
#   0 on success.
# ==============================================================================
init_hdmi_audio_default_async() {
  local device_found=1
  local i

  for (( i=1; i<=ASYNC_WAIT_MAX_SEC; i++ )); do
    if pw-cli ls Device 2>/dev/null | grep -q "$AUDIO_DEVICE_HDMI"; then
      device_found=0
      break
    fi
    sleep 1
  done

  if [[ $device_found -ne 0 ]]; then
    log "Async Audio Init: Timeout waiting for PipeWire devices."
    return 0
  fi

  local default_state="${USM_HDMI_AUDIO_DEFAULT_STATE:-}"
  log "Async Audio Init: Checking DEFAULT_STATE: $default_state"

  if [[ "$default_state" == "$AUDIO_STATE_OFF" || \
        "$default_state" == "$AUDIO_STATE_ON" ]]; then
    log "Async Audio Init: Recording current HDMI audio state:"

    cmd_hdmi_audio_state | while read -r line; do
      log "  $line"
    done

    if [[ "$default_state" == "$AUDIO_STATE_OFF" ]]; then
      log "Async Audio Init: Applying hdmi-audio-off."
      cmd_hdmi_audio_off
    else
      log "Async Audio Init: Applying hdmi-audio-on."
      cmd_hdmi_audio_on
    fi
  else
    log "Async Audio Init: Default state not set to on/off. Ignored."
  fi
}


################################################################################
# 6. Event Handlers
################################################################################


# ==============================================================================
# run_hook
#
# Executes a hook script in the background if hooks are enabled and the
# script file exists and is executable.
#
# Globals:
#   USM_HOOKS_ENABLE
# Arguments:
#   $1 - hook_name: The filename of the hook script.
# Outputs:
#   None
# Returns:
#   0 on success.
# ==============================================================================
run_hook() {
  if [[ "${USM_HOOKS_ENABLE:-false}" != "true" ]]; then
    return 0
  fi
  local hook_file="$HOME/.config/usm/hooks/$1"
  if [[ -x "$hook_file" ]]; then
    log "Executing hook: $1"
    "$hook_file"
  fi
}

# ==============================================================================
# update_display_by_hdmi_state
#
# Changes the screen display mode and runs hook scripts based on the HDMI
# cable status. Stop at start if the screen is already set right.
#
# Globals:
#   LAST_STATE
#   MODE_INT
#   MODE_EXT
#   MODE_DUAL
#   STATE_HDMI_CONN
#   STATE_HDMI_DISC
#   USM_MODE
# Arguments:
#   None
# Outputs:
#   Writes execution logs to stdout/log file.
# Returns:
#   0 on success or if no changes are needed. Always returns 0 to prevent
#   set -e from terminating the monitor daemon.
# ==============================================================================
update_display_by_hdmi_state() {
  local current_hdmi_state
  current_hdmi_state=$(check_hdmi_state)

  manage_swayidle "$current_hdmi_state"

  # Find the needed screen mode
  local target_screen_mode="$MODE_INT"
  local man_mode=""
  man_mode=$(_usm_get_manual_mode)
  if [[ "$current_hdmi_state" == "$STATE_HDMI_CONN" ]]; then
    if [[ -n "$man_mode" ]]; then
      target_screen_mode="$man_mode"
    elif [[ "${USM_MODE:-$CONF_MODE_SINGLE}" == "$CONF_MODE_SINGLE" ]]; then
      target_screen_mode="$MODE_EXT"
    else
      target_screen_mode="$MODE_DUAL"
    fi
  fi

  # Stop if state has not changed and display matches target mode
  if [[ "$current_hdmi_state" == "$LAST_STATE" ]] \
    && is_state_matching "$target_screen_mode"; then
    return 0
  fi

  # Check screen mode at startup
  if [[ "$LAST_STATE" == "unknown" ]] \
    && is_state_matching "$target_screen_mode"; then
    log "Screen mode matches '$target_screen_mode' at start. Stop here."
    LAST_STATE="$current_hdmi_state"
    return 0
  fi

  log "State changed to: $current_hdmi_state"

  # 3. Run switch command and 4. Run hook scripts
  local target_cmd=""
  local hook_name=""

  if [[ "$current_hdmi_state" == "$STATE_HDMI_CONN" ]]; then
    if [[ "$target_screen_mode" == "$MODE_INT" ]]; then
      target_cmd="cmd_screen_int"
    elif [[ "$target_screen_mode" == "$MODE_EXT" ]]; then
      target_cmd="cmd_screen_ext"
    else
      target_cmd="cmd_screen_dual"
    fi
    hook_name="$HOOK_HDMI_PLUG"
  elif [[ "$current_hdmi_state" == "$STATE_HDMI_DISC" ]]; then
    target_cmd="cmd_screen_int"
    hook_name="$HOOK_HDMI_UNPLUG"
  fi

  if [[ -n "$target_cmd" ]]; then
    local ret=0
    "$target_cmd" || ret=$?
    if [[ $ret -ne 0 ]]; then
      log "Error: $target_cmd returned $ret"
      return 0
    fi
    log "$target_cmd returned 0"
    [[ -z "${USM_RUN_DIR:-}" ]] || rm -f "$USM_RUN_DIR/idle_off.lock"
    _clear_manual_off_and_restore_swayidle
    run_hook "$hook_name"
  fi

  LAST_STATE="$current_hdmi_state"
  return 0
}

# ==============================================================================
# handle_event_suspend
#
# Handles the system suspend event from logind. Creates a lock file so
# that incoming udev events are ignored during the suspend/resume cycle.
#
# Globals:
#   None
# Arguments:
#   None
# Outputs:
#   Writes execution logs and creates a lock file in /tmp.
# Returns:
#   0 on success.
# ==============================================================================
handle_event_suspend() {
  log "System is suspending (PrepareForSleep: true)"
  touch "$USM_RUN_DIR/usm_suspending.lock"
}

# ==============================================================================
# handle_event_resume
#
# Handles the system resume event from logind. Removes the suspend lock
# file and re-evaluates the display state after a short delay to allow
# hardware to stabilise.
#
# Globals:
#   None
# Arguments:
#   None
# Outputs:
#   Writes execution logs and removes the lock file.
# Returns:
#   0 on success.
# ==============================================================================
handle_event_resume() {
  log "System has resumed (PrepareForSleep: false)"
  rm -f "$USM_RUN_DIR/usm_suspending.lock"
  sleep 3
  if _is_hdmi_sysfs_off_active; then
    log "Resume: restoring $SCREEN_OUT_EXT from hdmi_sysfs_off via detect."
    _usm_hdmi_sysfs_detect_and_wait 15
    rm -f "$USM_RUN_DIR/hdmi_sysfs_off.lock"
    _usm_clear_manual_mode
  fi
  if [[ -n "${USM_RUN_DIR:-}" && -f "$USM_RUN_DIR/idle_off.lock" ]]; then
    local res_st=""
    res_st=$(cat "$USM_RUN_DIR/idle_off.lock" 2>/dev/null || true)
    if _is_sysfs_idle_off_state "$res_st"; then
      _usm_hdmi_sysfs_detect_and_wait 15
    fi
    _usm_wake_hdmi_dpms || true
    rm -f "$USM_RUN_DIR/idle_off.lock"
  fi
  _clear_manual_off_and_restore_swayidle
  log "Re-evaluating display state after resume"
  _with_display_lock update_display_by_hdmi_state || true
}

# ==============================================================================
# handle_event_udev
#
# Handles a DRM udev change event. Ignores the event if a suspend/resume
# lock is active. Applies a debounce wait to filter rapid repeated events
# before re-evaluating the display state.
#
# Globals:
#   DEBOUNCE_SEC
#   DSI_POLL_INTERVAL_SEC
#   DSI_POLL_MAX_ATTEMPTS
#   DSI_POLL_TIMEOUT_SEC
#   LAST_STATE
#   SCREEN_OUT_INT
#   STATE_HDMI_DISC
#   USM_RUN_DIR
# Arguments:
#   None
# Outputs:
#   Writes execution logs to stdout/log file.
# Returns:
#   0 on success.
# ==============================================================================
handle_event_udev() {
  if [[ -f "$USM_RUN_DIR/usm_suspending.lock" ]]; then
    log "Ignoring event due to suspend/resume"
    return 0
  fi

  _with_display_lock _reconcile_external_wake || true
  if _is_ext_idle_off_active; then
    log "DRM change during external idle-off. Ignored."
    return 0
  fi
  if _is_hdmi_sysfs_off_active; then
    log "DRM change during EXT hdmi_sysfs_off. Ignored."
    return 0
  fi

  if [[ -f "$USM_RUN_DIR/state_dirty" ]]; then
    rm -f "$USM_RUN_DIR/state_dirty"
    LAST_STATE="unknown"
    LAST_SWAYIDLE_HDMI_STATE="unknown"
  fi

  local current_state
  current_state=$(check_hdmi_state)

  if [[ "$current_state" == "$LAST_STATE" ]]; then
    log "DRM change event: state unchanged ($current_state). Ignored."
    return 0
  fi

  # Handle HDMI disconnect (unplug):
  # Poll Wayland for internal display (DSI) to appear, then switch immediately.
  if [[ "$current_state" == "$STATE_HDMI_DISC" ]]; then
    local disc_man=""
    disc_man=$(_usm_get_manual_mode)
    if [[ "$disc_man" == "$MODE_INT" ]]; then
      log "Manual mode 'int': verifying HDMI unplug (${DEBOUNCE_SEC}s)..."
      sleep "$DEBOUNCE_SEC"
      if [[ -f "$USM_RUN_DIR/usm_suspending.lock" ]] || \
         _is_ext_idle_off_active; then
        log "Unplug verify finished during suspend/idle-off. Ignored."
        return 0
      fi
      current_state=$(check_hdmi_state)
      if [[ "$current_state" == "$STATE_HDMI_CONN" ]] && \
         [[ "$(_usm_get_manual_mode)" == "$MODE_INT" ]]; then
        log "HDMI HPD bounce ignored under manual mode 'int'."
        LAST_STATE="$STATE_HDMI_CONN"
        _with_display_lock _usm_sync_runtime_state || true
        return 0
      fi
      if [[ "$(_usm_get_manual_mode)" == "$MODE_INT" ]] && \
         usm_is_screen_on "$SCREEN_OUT_INT"; then
        log "Physical HDMI unplug confirmed; clearing manual mode 'int'."
        _usm_clear_manual_mode
        LAST_STATE="$STATE_HDMI_DISC"
        _with_display_lock _usm_sync_runtime_state || true
        manage_swayidle "$STATE_HDMI_DISC"
        run_hook "$HOOK_HDMI_UNPLUG"
        return 0
      fi
    fi
    _usm_clear_manual_mode
    log "HDMI unplug detected. Polling Wayland for $SCREEN_OUT_INT..."
    local attempt=0
    local dsi_ready=false

    while (( attempt < DSI_POLL_MAX_ATTEMPTS )); do
      if wlr-randr 2>/dev/null | grep -q "^$SCREEN_OUT_INT"; then
        dsi_ready=true
        log "$SCREEN_OUT_INT detected on attempt $((attempt + 1))."
        break
      fi
      sleep "$DSI_POLL_INTERVAL_SEC"
      attempt=$((attempt + 1))
    done

    if [[ "$dsi_ready" != "true" ]]; then
      local warn_msg="Warning: $SCREEN_OUT_INT not found after "
      warn_msg+="${DSI_POLL_TIMEOUT_SEC}s timeout. Proceeding with switch..."
      log "$warn_msg"
    fi

    _with_display_lock update_display_by_hdmi_state || true
    return 0
  fi

  # Handle HDMI connect (plug-in):
  # Debounce to allow EDID handshake and modes to stabilize.
  log "HDMI plug-in detected. Initiating ${DEBOUNCE_SEC}s debounce..."
  sleep "$DEBOUNCE_SEC"

  current_state=$(check_hdmi_state)
  log "Debounce wait finished. Re-verified state: $current_state"

  if [[ -f "$USM_RUN_DIR/usm_suspending.lock" ]] || \
     _is_ext_idle_off_active; then
    log "Debounce finished during suspend/idle-off. Ignored."
    return 0
  fi

  if [[ "$current_state" != "$LAST_STATE" ]]; then
    if [[ "$current_state" == "$STATE_HDMI_CONN" ]] && \
       [[ "$(_usm_get_manual_mode)" == "$MODE_INT" ]]; then
      log "Manual mode 'int' active; keeping internal screen on HDMI event."
      LAST_STATE="$current_state"
      _with_display_lock _usm_sync_runtime_state || true
      return 0
    fi
    _with_display_lock update_display_by_hdmi_state || true
  else
    log "State unchanged after debounce. Ignored."
  fi
}


################################################################################
# 7. CLI Commands
################################################################################


# ==============================================================================
# cmd_log_enable
#
# Sets USM_LOG_ENABLE=true in the configuration file and reloads the
# USM service if it is currently running.
#
# Globals:
#   CONF_FILE
# Arguments:
#   None
# Outputs:
#   Writes status to stdout.
# Returns:
#   0 on success.
# ==============================================================================
cmd_log_enable() {
  update_conf "USM_LOG_ENABLE" "true"
  printf "Logging enabled in %s.\n" "$CONF_FILE"
  reload_svc_if_active
}

# ==============================================================================
# cmd_log_disable
#
# Sets USM_LOG_ENABLE=false in the configuration file and reloads the
# USM service if it is currently running.
#
# Globals:
#   CONF_FILE
# Arguments:
#   None
# Outputs:
#   Writes status to stdout.
# Returns:
#   0 on success.
# ==============================================================================
cmd_log_disable() {
  update_conf "USM_LOG_ENABLE" "false"
  printf "Logging disabled in %s.\n" "$CONF_FILE"
  reload_svc_if_active
}
# ==============================================================================
# cmd_screen_int
#
# Sets the display to internal screen only. Uses a fallback sequence if
# the first try fails.
#
# Globals:
#   SCREEN_ENABLED_YES
#   SCREEN_ENABLED_NO
#   SCREEN_RES_2560_1440
#   SCREEN_RES_1024_768
#   RETRY_DELAY_SEC
# Arguments:
#   None
# Outputs:
#   Writes execution logs to stdout/log file.
# Returns:
#   0 on success, 1 on failure.
#
# Flow:
#   [usm_hw_screen_on] --> [wlr-randr: target mode] --> [usm_hw_screen_off]
#
# Hardware must be powered on before Wayland configures the DRM connector.
# ==============================================================================
cmd_screen_int() {
  local mode="${1:-}"
  log "Starting cmd_screen_int."
  auto_update_wayland_display
  local was_int_on=false
  usm_is_screen_on "$SCREEN_OUT_INT" && was_int_on=true
  local ret=0
  if usm_is_screen_on "$SCREEN_OUT_EXT" && _usm_can_hdmi_sysfs_off; then
    if [[ "$was_int_on" != "true" ]]; then
      if ! exec_wlr_randr "$SCREEN_ENABLED_YES" "$SCREEN_ENABLED_SKIP" "" 1 \
         && ! _usm_wait_output_state "$SCREEN_OUT_INT" "$FLAG_YES" 3 0.2; then
        log "Error: Failed to enable $SCREEN_OUT_INT before HDMI sysfs-off."
        return 1
      fi
    fi
    setup_runtime_dir
    touch "$USM_RUN_DIR/hdmi_sysfs_off.lock"
    if _usm_hdmi_sysfs_off; then
      _usm_write_runtime_state "$MODE_INT"
      _notify_delayed "$mode" "$MODE_INT" "Internal Screen Enabled"
      log "Switched to internal screen via EXT HDMI sysfs-off."
      return 0
    fi
    rm -f "$USM_RUN_DIR/hdmi_sysfs_off.lock"
    log "Warning: EXT HDMI sysfs-off failed; falling back to wlr-randr."
  fi

  exec_wlr_randr \
    "$SCREEN_ENABLED_YES" \
    "$SCREEN_ENABLED_NO" \
    "" || ret=$?
  log "First exec_wlr_randr returned: $ret"

  if [[ $ret -eq 0 ]]; then
    _usm_write_runtime_state "$MODE_INT"
    _notify_delayed "$mode" "$MODE_INT" "Internal Screen Enabled"
    log "Successfully set to internal screen."
    return 0
  fi

  if ! wlr-randr >/dev/null 2>&1; then
    log "Error: Wayland compositor unreachable during cmd_screen_int."
    return 1
  fi

  # Ground-truth check: labwc commits heads sequentially without rollback.
  # Never turn off an already-enabled DSI-2 (prevents 0x0 swapchain crash).
  if _usm_wait_output_state "$SCREEN_OUT_INT" "$FLAG_YES" 3 0.2; then
    if usm_is_screen_on "$SCREEN_OUT_EXT"; then
      log "Best-effort: Turning off external screen ($SCREEN_OUT_EXT)..."
      exec_wlr_randr \
        "$SCREEN_ENABLED_SKIP" "$SCREEN_ENABLED_NO" "" 1 || true
    fi
    if [[ "$was_int_on" != "true" ]]; then
      _usm_write_runtime_state "$MODE_INT"
      _notify_delayed "$mode" "$MODE_INT" "Internal Screen Enabled"
      log "State verify: $SCREEN_OUT_INT is ON; recovered internal screen."
      return 0
    fi
    log "Error: $SCREEN_OUT_INT was already ON; transition failed."
    return 1
  fi

  log "First try failed and $SCREEN_OUT_INT is OFF. Enabling $SCREEN_OUT_INT."
  ret=0
  exec_wlr_randr \
    "$SCREEN_ENABLED_YES" "$SCREEN_ENABLED_SKIP" "" 1 || ret=$?
  if [[ $ret -ne 0 ]] && usm_is_screen_on "$SCREEN_OUT_EXT"; then
    log "Fallback: Turning off external screen before final DSI retry..."
    exec_wlr_randr \
      "$SCREEN_ENABLED_SKIP" "$SCREEN_ENABLED_NO" "" 1 || true
    ret=0
    exec_wlr_randr \
      "$SCREEN_ENABLED_YES" "$SCREEN_ENABLED_SKIP" "" 1 || ret=$?
  fi

  if _usm_wait_output_state "$SCREEN_OUT_INT" "$FLAG_YES" 3 0.2; then
    _usm_write_runtime_state "$MODE_INT"
    _notify_delayed "$mode" "$MODE_INT" "Internal Screen Enabled"
    log "Fallback internal enable verified ON."
    return 0
  fi
  log "Fallback internal enable failed (ret: $ret)."
  return 1
}

# ==============================================================================
# cmd_screen_ext
#
# Sets the display to external screen only. Falls back to internal screen
# only if the first try fails.
# ==============================================================================
cmd_screen_ext() {
  local mode="${1:-}"
  log "Starting cmd_screen_ext."
  auto_update_wayland_display
  _usm_restore_hdmi_from_sysfs_off || return 1
  local was_int_on=false
  usm_is_screen_on "$SCREEN_OUT_INT" && was_int_on=true
  local was_ext_on=false
  usm_is_screen_on "$SCREEN_OUT_EXT" && was_ext_on=true
  local ret=0
  local used_bridge=false

  if ! usm_is_screen_detected "$SCREEN_OUT_EXT"; then
    if [[ "$was_int_on" == "true" ]]; then
      log "Error: $SCREEN_OUT_EXT not detected; keeping $SCREEN_OUT_INT ON."
      return 1
    fi
    log "Warning: $SCREEN_OUT_EXT missing with DSI-2 OFF; recovering DSI-2."
    cmd_screen_int "$mode"
    return "$?"
  fi

  if [[ "$was_int_on" == "true" ]]; then
    if [[ "$was_ext_on" != "true" ]]; then
      # Make-Before-Break: enable HDMI while DSI-2 stays ON.
      exec_wlr_randr \
        "$SCREEN_ENABLED_SKIP" \
        "$SCREEN_ENABLED_YES" \
        "${USM_EXT_RES:-}" 1 || ret=$?
      if [[ $ret -ne 0 ]] && \
         ! _usm_wait_output_state "$SCREEN_OUT_EXT" "$FLAG_YES" 2 0.2; then
        log "Direct HDMI enable failed with DSI-2 ON; trying 1024x768..."
        used_bridge=true
        ret=0
        exec_wlr_randr \
          "$SCREEN_ENABLED_SKIP" \
          "$SCREEN_ENABLED_YES" \
          "$SCREEN_RES_1024_768" 1 || ret=$?
      fi
      if [[ $ret -ne 0 ]] && \
         ! _usm_wait_output_state "$SCREEN_OUT_EXT" "$FLAG_YES" 2 0.2; then
        log "Error: $SCREEN_OUT_EXT failed to enable; DSI-2 kept ON safely."
        return 1
      fi
    fi
    local off_rc=0
    exec_wlr_randr \
      "$SCREEN_ENABLED_NO" "$SCREEN_ENABLED_SKIP" "" 1 || off_rc=$?
    if ! usm_is_screen_on "$SCREEN_OUT_EXT"; then
      log "Error: $SCREEN_OUT_EXT not ON after DSI-2 off; recovering DSI-2."
      cmd_screen_int "$mode" || true
      return 1
    fi
    if [[ $off_rc -ne 0 ]] && \
       ! _usm_wait_output_state "$SCREEN_OUT_INT" "$FLAG_NO" 2 0.2; then
      log "Error: Failed to disable $SCREEN_OUT_INT after HDMI enable."
      _usm_sync_runtime_state || true
      return 1
    fi
    if [[ "$used_bridge" == "true" ]]; then
      exec_wlr_randr \
        "$SCREEN_ENABLED_SKIP" \
        "$SCREEN_ENABLED_YES" \
        "${USM_EXT_RES:-}" 1 || true
    fi
    _usm_wake_hdmi_dpms || true
    _usm_write_runtime_state "$MODE_EXT"
    _notify_delayed "$mode" "$MODE_EXT" "External Screen Enabled"
    log "Successfully set to external screen."
    return 0
  fi

  exec_wlr_randr \
    "$SCREEN_ENABLED_NO" \
    "$SCREEN_ENABLED_YES" \
    "${USM_EXT_RES:-}" || ret=$?
  log "First exec_wlr_randr returned: $ret"

  if [[ $ret -eq 0 ]] || \
     ([[ "$was_ext_on" != "true" ]] && \
      _usm_wait_output_state "$SCREEN_OUT_EXT" "$FLAG_YES" 2 0.2); then
    if [[ $ret -ne 0 ]] && usm_is_screen_on "$SCREEN_OUT_INT"; then
      log "State verify: $SCREEN_OUT_EXT is ON; disabling $SCREEN_OUT_INT..."
      exec_wlr_randr \
        "$SCREEN_ENABLED_NO" "$SCREEN_ENABLED_SKIP" "" 1 || true
    fi
    _usm_wake_hdmi_dpms || true
    _usm_write_runtime_state "$MODE_EXT"
    _notify_delayed "$mode" "$MODE_EXT" "External Screen Enabled"
    log "Successfully set to external screen."
    return 0
  fi

  log "First try failed. Waiting before fallback."
  sleep "$RETRY_DELAY_SEC"

  log "Starting fallback to internal screen."
  ret=0
  cmd_screen_int "$mode" || ret=$?
  log "Fallback cmd_screen_int returned: $ret"
  return "$ret"
}

# ==============================================================================
# cmd_screen_dual
#
# Sets the display to dual screen mode using a safe mode sequence. Falls
# back to internal screen only if it fails.
# ==============================================================================
cmd_screen_dual() {
  local mode="${1:-}"
  log "Starting cmd_screen_dual."
  auto_update_wayland_display
  _usm_restore_hdmi_from_sysfs_off || return 1
  if ! usm_is_screen_detected "$SCREEN_OUT_EXT"; then
    if usm_is_screen_on "$SCREEN_OUT_INT"; then
      log "Error: $SCREEN_OUT_EXT not detected; aborting dual mode."
      return 1
    fi
    cmd_screen_int "$mode"
    return "$?"
  fi
  local was_int_on=false
  usm_is_screen_on "$SCREEN_OUT_INT" && was_int_on=true
  local was_ext_on=false
  usm_is_screen_on "$SCREEN_OUT_EXT" && was_ext_on=true
  local ret=0

  exec_wlr_randr \
    "$SCREEN_ENABLED_YES" \
    "$SCREEN_ENABLED_YES" \
    "$SCREEN_RES_1024_768" || ret=$?
  log "Applied safe mode for dual screen (ret: $ret)."

  sleep "$RETRY_DELAY_SEC"
  log "Waiting completed. Applying target mode."

  ret=0
  exec_wlr_randr \
    "$SCREEN_ENABLED_YES" \
    "$SCREEN_ENABLED_YES" \
    "${USM_EXT_RES:-}" || ret=$?
  log "Second exec_wlr_randr returned: $ret"

  if [[ $ret -eq 0 ]] || \
     ([[ "$was_int_on" != "true" || "$was_ext_on" != "true" ]] && \
      _usm_wait_output_state "$SCREEN_OUT_INT" "$FLAG_YES" 2 0.2 && \
      _usm_wait_output_state "$SCREEN_OUT_EXT" "$FLAG_YES" 2 0.2); then
    _usm_wake_hdmi_dpms || true
    _usm_write_runtime_state "$MODE_DUAL"
    _notify_delayed "$mode" "$MODE_DUAL" "Dual Screen Enabled"
    log "Successfully set to dual screen."
    return 0
  fi

  if [[ "$was_int_on" != "true" ]] && \
     _usm_wait_output_state "$SCREEN_OUT_INT" "$FLAG_YES" 2 0.2 && \
     ! usm_is_screen_on "$SCREEN_OUT_EXT"; then
    _usm_write_runtime_state "$MODE_INT"
    _notify_delayed "$mode" "$MODE_INT" "Internal Screen Enabled"
    log "Dual failed; $SCREEN_OUT_INT already verified ON as safe fallback."
    return 0
  fi

  log "Dual screen setup failed. Waiting before fallback."
  sleep "$RETRY_DELAY_SEC"

  log "Starting fallback to internal screen."
  ret=0
  cmd_screen_int "$mode" || ret=$?
  log "Fallback cmd_screen_int returned: $ret"
  return "$ret"
}

# ==============================================================================
# cmd_screen_off
#
# Disables the internal screen, but only if the external screen is disconnected
# or disabled. Aborts if the external screen is active.
#
# Globals:
#   SCREEN_ENABLED_NO
#   SCREEN_ENABLED_SKIP
#   SCREEN_RES_1024_768
#   SCREEN_OUT_EXT
#   SCREEN_OUT_INT
# Arguments:
#   None
# Outputs:
#   Writes execution logs to stdout/log file.
# Returns:
#   0 on success, 1 on failure.
# ==============================================================================
cmd_screen_off() {
  _with_display_lock _cmd_screen_off_locked
}

_cmd_screen_off_locked() {
  log "Starting cmd_screen_off."

  # Check if external screen is enabled; if so, disallow screen-off
  if usm_is_screen_on "$SCREEN_OUT_EXT"; then
    log "External screen is active. screen-off is not allowed."
    notify_user "Screen-off disabled in Dual/Ext mode."
    return 1
  fi

  setup_runtime_dir
  local off_st=""
  [[ -f "$USM_RUN_DIR/idle_off.lock" ]] && \
    off_st=$(cat "$USM_RUN_DIR/idle_off.lock" 2>/dev/null || true)
  _is_sysfs_idle_off_state "$off_st" && _usm_hdmi_sysfs_detect_and_wait 0
  rm -f "$USM_RUN_DIR/idle_off.lock"

  # Check internal screen state
  local int_on=1
  usm_is_screen_on "$SCREEN_OUT_INT" && int_on=0

  if [[ $int_on -eq 1 ]]; then
    log "Internal screen is already off. Expected state matched. Skip."
    return 0
  fi

  # Turn off internal screen and explicitly skip external screen
  local ret=0
  exec_wlr_randr \
    "$SCREEN_ENABLED_NO" \
    "$SCREEN_ENABLED_SKIP" \
    "$SCREEN_RES_1024_768" || ret=$?

  if [[ $ret -eq 0 ]] || \
     (wlr-randr >/dev/null 2>&1 && \
      _usm_wait_output_state "$SCREEN_OUT_INT" "$FLAG_NO" 2 0.2); then
    _usm_write_runtime_state "off"
    notify_user "Screen Turned Off"
    log "Successfully turned off internal screen."
    ret=0
  else
    log "Failed to turn off screen. (ret: $ret)"
  fi
  return "$ret"
}

# ==============================================================================
# cmd_screen_reset
#
# Safely resets the DSI panel state machine by coordinating Wayland
# and kernel driver hotplugging to avoid compositor crashes.
# Prints recent cwu50 driver errors before prompting for confirmation.
#
# Globals:
#   FLAG_SILENT
#   PANEL_DRIVER_PATH
#   SCREEN_OUT_INT
# Arguments:
#   $1 - mode: Set to $FLAG_SILENT to bypass the confirmation prompt.
# Outputs:
#   Writes unbind/bind commands to sysfs and logs progress to stdout.
# Returns:
#   0 on success, 1 on error if no DSI device is found or user aborts.
# ==============================================================================
cmd_screen_reset() {
  local mode="${1:-}"
  log "Starting cmd_screen_reset (Safe DSI Hotplug Sequence)."
  local dsi_dev
  local dsi_match=("$PANEL_DRIVER_PATH"/*.dsi.*)
    if [[ -e "${dsi_match[0]}" ]]; then
      dsi_dev=$(basename "${dsi_match[0]}")
    else
      dsi_dev=""
    fi

  if [[ -z "$dsi_dev" ]]; then
    log "Error: No DSI device found in $PANEL_DRIVER_PATH."
    return 1
  fi

  if [[ "$mode" != "$FLAG_SILENT" ]]; then
    printf "Recent cwu50 driver errors:\n"
    dmesg | grep "cwu50" | grep -i "failed to" | tail -n 10 || \
      printf "  (No 'failed to' errors found)\n"
    printf "\n"

    local confirm
    read -r -p "Reset the DSI panel state? [y/N]: " confirm
    case "$confirm" in
      [yY][eE][sS]|[yY])
        ;;
      *)
        log "cmd_screen_reset aborted by user."
        return 1
        ;;
    esac
  fi

  log "1. Soft Disconnect: Releasing Wayland output $SCREEN_OUT_INT..."
  wlr-randr --output "$SCREEN_OUT_INT" --off
  sleep 1

  log "2. Hard Disconnect: Unbinding driver for $dsi_dev..."
  echo "$dsi_dev" | sudo tee "$PANEL_DRIVER_PATH/unbind" > /dev/null
  sleep 1

  log "3. Hard Reconnect: Binding driver to force init sequence..."
  echo "$dsi_dev" | sudo tee "$PANEL_DRIVER_PATH/bind" > /dev/null
  sleep 1

  log "4. Soft Reconnect: Resuming Wayland output $SCREEN_OUT_INT..."
  wlr-randr --output "$SCREEN_OUT_INT" --on
  log "cmd_screen_reset completed."
  return 0
}

# ==============================================================================
# cmd_screen_on
#
# Enables screens based on detected hardware via wlr-randr and the configured
# USM_MODE. Falls back to internal screen if external is not found.
#
# Globals:
#   SCREEN_OUT_EXT
#   SCREEN_OUT_INT
#   USM_MODE
# Arguments:
#   None
# Outputs:
#   Writes execution logs to stdout/log file.
# Returns:
#   0 on success, 1 on failure.
# ==============================================================================
cmd_screen_on() {
  _with_display_lock _cmd_screen_on_locked
}

_cmd_screen_on_locked() {
  log "Starting cmd_screen_on."

  auto_update_wayland_display
  if ! wlr-randr >/dev/null 2>&1; then
    log "Error: wlr-randr failed to connect to Wayland compositor."
    return 1
  fi

  setup_runtime_dir
  local on_st=""
  [[ -f "$USM_RUN_DIR/idle_off.lock" ]] && \
    on_st=$(cat "$USM_RUN_DIR/idle_off.lock" 2>/dev/null || true)
  if _is_sysfs_idle_off_state "$on_st"; then
    _usm_hdmi_sysfs_detect_and_wait 15
    if is_ext_connected; then
      sleep 1
    fi
  fi
  rm -f "$USM_RUN_DIR/idle_off.lock"
  _clear_manual_off_and_restore_swayidle

  local cur_mode
  cur_mode=$(usm_get_current_usm_mode)

  local int_on=1
  usm_is_screen_on "$SCREEN_OUT_INT" && int_on=0
  local ext_on=1
  usm_is_screen_on "$SCREEN_OUT_EXT" && ext_on=0

  if usm_is_screen_detected "$SCREEN_OUT_EXT"; then
    local target_on=""
    target_on=$(_usm_get_manual_mode)
    if [[ -z "$target_on" ]]; then
      if [[ "${USM_MODE:-$CONF_MODE_SINGLE}" == "$CONF_MODE_SINGLE" ]]; then
        target_on="$MODE_EXT"
      else
        target_on="$MODE_DUAL"
      fi
    fi
    if [[ "$target_on" == "$MODE_INT" ]]; then
      if [[ $int_on -eq 0 && $ext_on -eq 1 ]]; then
        log "Screen state already matches manual mode (int). Skip."
        return 0
      fi
      log "Manual mode 'int' active. Applying internal screen."
      cmd_screen_int
      return "$?"
    elif [[ "$target_on" == "$MODE_EXT" ]]; then
      if [[ "$cur_mode" == "$MODE_EXT" && \
            $ext_on -eq 0 && $int_on -eq 1 ]]; then
        _usm_wake_hdmi_dpms || true
        log "Screen state already matches expected (ext only). Skip."
        return 0
      fi
      log "External screen detected. Applying single mode (ext)."
      cmd_screen_ext
      return "$?"
    else
      if [[ "$cur_mode" == "$MODE_DUAL" && \
            $ext_on -eq 0 && $int_on -eq 0 ]]; then
        _usm_wake_hdmi_dpms || true
        log "Screen state already matches expected (dual). Skip."
        return 0
      fi
      log "External screen detected. Applying dual mode."
      cmd_screen_dual
      return "$?"
    fi
  elif usm_is_screen_detected "$SCREEN_OUT_INT"; then
    if [[ "$cur_mode" == "$MODE_INT" && $int_on -eq 0 && $ext_on -eq 1 ]]; then
      log "Screen state already matches expected (int only). Skip."
      return 0
    fi
    log "Only internal screen detected. Applying internal mode."
    cmd_screen_int
    return "$?"
  else
    log "No active outputs in wlr-randr. Attempting internal screen recovery."
    cmd_screen_int
    return "$?"
  fi
}

# ==============================================================================
# _usm_wake_hdmi_dpms
#
# Wakes the external HDMI output from Wayland DPMS standby using targeted
# wlopm (never wildcard '*'). Safe under set -e if wlopm or HDMI is absent.
#
# Returns:
#   Always 0.
# ==============================================================================
_usm_wake_hdmi_dpms() {
  if ! command -v wlopm >/dev/null 2>&1; then
    log "Warning: wlopm not found; cannot wake $SCREEN_OUT_EXT via DPMS."
    return 1
  fi
  if ! usm_is_screen_on "$SCREEN_OUT_EXT"; then
    log "Info: $SCREEN_OUT_EXT not enabled; wlopm cannot wake it."
    return 1
  fi
  local err_msg=""
  if ! err_msg=$(wlopm --on "$SCREEN_OUT_EXT" 2>&1); then
    log "Warning: wlopm --on $SCREEN_OUT_EXT failed: $err_msg"
    return 1
  fi
  return 0
}

# ==============================================================================
# cmd_idle_off
#
# Silently turns off active screen(s) on swayidle timeout: external HDMI via
# targeted wlopm DPMS and/or internal DSI via wlr-randr + hardware power off.
# Persists target state (ext/int/dual) in idle_off.lock.
#
# Returns:
#   0 on success or skip, 1 if Wayland compositor is unreachable.
# ==============================================================================
cmd_idle_off() {
  _with_display_lock _cmd_idle_off_locked
}

_cmd_idle_off_locked() {
  log "Starting cmd_idle_off."
  setup_runtime_dir
  if [[ -f "$USM_RUN_DIR/idle_off.lock" ]]; then
    log "Idle-off skipped: idle_off.lock already active."
    return 0
  fi

  auto_update_wayland_display
  if ! wlr-randr >/dev/null 2>&1; then
    log "Error: wlr-randr failed to connect to Wayland compositor."
    return 1
  fi

  local ext_off=1
  local int_off=1
  local idle_mode="${USM_HDMI_IDLE_MODE:-$HDMI_IDLE_NO_SCREEN_OFF}"
  local used_sysfs=false

  if [[ "$idle_mode" == "$HDMI_IDLE_SYSFS_OFF" ]] && \
     usm_is_screen_on "$SCREEN_OUT_EXT"; then
    local pre_st="$MODE_EXT_SYSFS"
    usm_is_screen_on "$SCREEN_OUT_INT" && pre_st="$MODE_DUAL_SYSFS"
    printf "%s\n" "$pre_st" > "$USM_RUN_DIR/idle_off.lock"
    log "Idle-off: turning off $SCREEN_OUT_EXT via DRM sysfs status=off."
    if _usm_hdmi_sysfs_off; then
      ext_off=0
      used_sysfs=true
      if usm_is_screen_on "$SCREEN_OUT_INT"; then
        log "Idle-off: turning off internal screen ($SCREEN_OUT_INT)."
        if exec_wlr_randr "$SCREEN_ENABLED_NO" "$SCREEN_ENABLED_SKIP" \
             "$SCREEN_RES_1024_768" || \
           (wlr-randr >/dev/null 2>&1 && \
            _usm_wait_output_state "$SCREEN_OUT_INT" "$FLAG_NO" 2 0.2); then
          int_off=0
        else
          log "Warning: Idle-off failed to disable $SCREEN_OUT_INT."
        fi
      fi
    else
      rm -f "$USM_RUN_DIR/idle_off.lock"
      log "Error: sysfs-off failed for $SCREEN_OUT_EXT; aborting idle-off."
      return 1
    fi
  else
    # Turn off internal DSI-2 BEFORE external wlopm --off: wlr-randr commits
    # all enabled heads and would otherwise re-enable HDMI-A-1 DPMS in dual.
    if usm_is_screen_on "$SCREEN_OUT_INT"; then
      log "Idle-off: turning off internal screen ($SCREEN_OUT_INT)."
      if exec_wlr_randr "$SCREEN_ENABLED_NO" "$SCREEN_ENABLED_SKIP" \
           "$SCREEN_RES_1024_768" || \
         (wlr-randr >/dev/null 2>&1 && \
          _usm_wait_output_state "$SCREEN_OUT_INT" "$FLAG_NO" 2 0.2); then
        int_off=0
      else
        log "Warning: Idle-off failed to disable $SCREEN_OUT_INT."
      fi
    fi

    if usm_is_screen_on "$SCREEN_OUT_EXT"; then
      if command -v wlopm >/dev/null 2>&1; then
        log "Idle-off: turning off $SCREEN_OUT_EXT via wlopm."
        local pre_state="$MODE_EXT"
        [[ $int_off -eq 0 ]] && pre_state="$MODE_DUAL"
        printf "%s\n" "$pre_state" > "$USM_RUN_DIR/idle_off.lock"
        local err_msg=""
        if err_msg=$(wlopm --off "$SCREEN_OUT_EXT" 2>&1); then
          ext_off=0
        else
          if [[ $int_off -ne 0 ]]; then
            rm -f "$USM_RUN_DIR/idle_off.lock"
          fi
          log "Warning: wlopm --off $SCREEN_OUT_EXT failed: $err_msg"
        fi
      else
        log "Warning: wlopm not found; skipping external screen idle-off."
      fi
    fi
  fi

  local idle_state=""
  if [[ $ext_off -eq 0 && $int_off -eq 0 ]]; then
    idle_state="$MODE_DUAL"
  elif [[ $ext_off -eq 0 ]]; then
    idle_state="$MODE_EXT"
  elif [[ $int_off -eq 0 ]]; then
    idle_state="$MODE_INT"
  else
    log "Idle-off skipped: no active screens turned off."
    return 0
  fi

  if [[ "$used_sysfs" == "true" ]]; then
    [[ "$idle_state" == "$MODE_DUAL" ]] && idle_state="$MODE_DUAL_SYSFS"
    [[ "$idle_state" == "$MODE_EXT" ]] && idle_state="$MODE_EXT_SYSFS"
  fi
  printf "%s\n" "$idle_state" > "$USM_RUN_DIR/idle_off.lock"
  log "Idle-off completed (state: $idle_state)."
}

# ==============================================================================
# cmd_idle_on
#
# Silently wakes screen(s) on swayidle resume based on idle_off.lock state
# (ext/int/dual). Never wakes DSI-2 when HDMI is active in single mode.
#
# Returns:
#   0 on success or skip, 1 if Wayland compositor is unreachable.
# ==============================================================================
cmd_idle_on() {
  _with_display_lock _cmd_idle_on_locked
}

_cmd_idle_on_locked() {
  setup_runtime_dir
  if [[ ! -f "$USM_RUN_DIR/idle_off.lock" ]]; then
    log "Idle-on skipped: idle_off.lock not found."
    return 0
  fi

  local idle_state
  idle_state=$(cat "$USM_RUN_DIR/idle_off.lock" 2>/dev/null || true)
  [[ -z "$idle_state" ]] && idle_state="$MODE_INT"
  log "Starting cmd_idle_on (saved state: $idle_state)."

  auto_update_wayland_display
  if ! wlr-randr >/dev/null 2>&1; then
    log "Error: wlr-randr failed to connect to Wayland compositor."
    return 1
  fi

  local wake_rc=0
  local handled_int=false
  if [[ "$idle_state" == "$MODE_EXT" || "$idle_state" == "$MODE_DUAL" || \
        "$idle_state" == "$MODE_EXT_SYSFS" || \
        "$idle_state" == "$MODE_DUAL_SYSFS" ]]; then
    if _is_sysfs_idle_off_state "$idle_state"; then
      log "Idle-on: restoring $SCREEN_OUT_EXT via DRM sysfs status=detect."
      _usm_hdmi_sysfs_detect_and_wait 20
      if is_ext_connected || usm_is_screen_detected "$SCREEN_OUT_EXT"; then
        sleep 1
        if ! usm_is_screen_on "$SCREEN_OUT_EXT" || \
           [[ -n "${USM_EXT_RES:-}" ]]; then
          exec_wlr_randr "$SCREEN_ENABLED_SKIP" "$SCREEN_ENABLED_YES" \
            "${USM_EXT_RES:-}" 1 || true
        fi
        if ! _usm_wait_output_state "$SCREEN_OUT_EXT" "$FLAG_YES" 5 0.2; then
          cmd_screen_int "$FLAG_SILENT" || wake_rc=$?
          handled_int=true
        fi
      else
        log "Idle-on: HDMI unplugged during sysfs sleep; recovering DSI-2."
        cmd_screen_int "$FLAG_SILENT" || wake_rc=$?
        handled_int=true
        touch "$USM_RUN_DIR/state_dirty"
        manage_swayidle "$STATE_HDMI_DISC"
      fi
    elif is_ext_connected || usm_is_screen_detected "$SCREEN_OUT_EXT"; then
      if usm_is_screen_on "$SCREEN_OUT_EXT" && _usm_wake_hdmi_dpms; then
        log "Idle-on: woke $SCREEN_OUT_EXT via wlopm."
      else
        log "Idle-on: $SCREEN_OUT_EXT disabled/unresponsive; re-enabling."
        if [[ "$idle_state" == "$MODE_DUAL" ]]; then
          cmd_screen_dual "$FLAG_SILENT" || wake_rc=$?
          handled_int=true
        else
          cmd_screen_ext "$FLAG_SILENT" || wake_rc=$?
        fi
      fi
    else
      log "Idle-on: HDMI unplugged during idle; recovering $SCREEN_OUT_INT."
      cmd_screen_int "$FLAG_SILENT" || wake_rc=$?
      handled_int=true
      touch "$USM_RUN_DIR/state_dirty"
      manage_swayidle "$STATE_HDMI_DISC"
    fi
  fi

  if [[ "$handled_int" != "true" ]] && \
     [[ "$idle_state" == "$MODE_INT" || "$idle_state" == "$MODE_DUAL" || \
        "$idle_state" == "$MODE_DUAL_SYSFS" ]]; then
    local man_idle=""
    man_idle=$(_usm_get_manual_mode)
    if [[ "$man_idle" != "$MODE_INT" && "$man_idle" != "$MODE_DUAL" ]] && \
       usm_is_screen_detected "$SCREEN_OUT_EXT" && \
       [[ "${USM_MODE:-$CONF_MODE_SINGLE}" == "$CONF_MODE_SINGLE" ]]; then
      log "Idle-on: HDMI active in single mode; skipping DSI wake."
    elif ! usm_is_screen_on "$SCREEN_OUT_INT"; then
      log "Idle-on: waking internal screen ($SCREEN_OUT_INT)."
      if ! exec_wlr_randr "$SCREEN_ENABLED_YES" "$SCREEN_ENABLED_SKIP" \
             "$SCREEN_RES_1024_768" && \
         ! (wlr-randr >/dev/null 2>&1 && \
            _usm_wait_output_state "$SCREEN_OUT_INT" "$FLAG_YES" 2 0.2); then
        log "Error: Idle-on failed to enable $SCREEN_OUT_INT."
        return 1
      fi
    else
      log "Idle-on: $SCREEN_OUT_INT is already on."
    fi
  fi

  if [[ $wake_rc -ne 0 ]]; then
    log "Error: Idle-on failed to restore display (rc: $wake_rc)."
    return 1
  fi
  rm -f "$USM_RUN_DIR/idle_off.lock"
  _clear_manual_off_and_restore_swayidle
  log "Idle-on completed."
}

# ==============================================================================
# cmd_screen_switch
#
# Toggles the screen state. If the screen is currently in idle-off state,
# wakes it via cmd_idle_on (including external HDMI). Otherwise, if the
# external screen is active, pauses swayidle and turns it off via cmd_idle_off;
# if internal is on, calls cmd_screen_off; if off, calls cmd_screen_on.
#
# Globals:
#   SCREEN_OUT_EXT
#   SCREEN_OUT_INT
# Arguments:
#   None
# Outputs:
#   Writes execution logs to stdout/log file.
# Returns:
#   0 on success, 1 on failure.
# ==============================================================================
cmd_screen_switch() {
  _with_display_lock _cmd_screen_switch_locked
}

_cmd_screen_switch_locked() {
  log "Starting cmd_screen_switch."

  auto_update_wayland_display
  if ! wlr-randr >/dev/null 2>&1; then
    log "Error: wlr-randr failed to connect to Wayland compositor."
    return 1
  fi

  setup_runtime_dir
  _reconcile_external_wake
  if [[ -f "$USM_RUN_DIR/idle_off.lock" ]]; then
    log "Screen is in idle-off state. Waking via cmd_idle_on."
    cmd_idle_on
    return "$?"
  fi

  local ext_on=1
  usm_is_screen_on "$SCREEN_OUT_EXT" && ext_on=0

  if [[ $ext_on -eq 0 ]]; then
    log "External screen is active. Turning off via idle-off (manual)."
    cmd_stop_swayidle
    touch "$USM_RUN_DIR/manual_off.lock"
    if ! cmd_idle_off || [[ ! -f "$USM_RUN_DIR/idle_off.lock" ]]; then
      _clear_manual_off_and_restore_swayidle
      return 1
    fi
    return 0
  fi

  local int_on=1
  usm_is_screen_on "$SCREEN_OUT_INT" && int_on=0

  if [[ $int_on -eq 0 ]]; then
    log "Internal screen is on (and external is off). Calling cmd_screen_off."
    cmd_stop_swayidle
    touch "$USM_RUN_DIR/manual_off.lock"
    if ! cmd_screen_off; then
      _clear_manual_off_and_restore_swayidle
      return 1
    fi
  else
    log "Internal screen is off (and external is off). Calling cmd_screen_on."
    cmd_screen_on
  fi
}

# ==============================================================================
# cmd_notify_test
#
# Sends a test desktop notification to verify that the notification
# system is working correctly.
#
# Globals:
#   None
# Arguments:
#   None
# Outputs:
#   Executes notify_user command.
# Returns:
#   0 on success.
# ==============================================================================
cmd_notify_test() {
  notify_user "This is a test notification."
  log "Notification sent."
}

# ==============================================================================
# _print_hw_internal_screen
#
# Helper function to print internal hardware screen status.
#
# Globals:
#   SCREEN_OUT_INT, PANEL_DRIVER_PATH, SYSFS_BACKLIGHT_POWER_ON
#   SYSFS_BACKLIGHT_POWER_OFF, SYSFS_FRAMEBUFFER_UNBLANK,
#   SYSFS_FRAMEBUFFER_BLANK
# Arguments:
#   $1 - fb_int: internal framebuffer path
# Outputs:
#   Writes status to stdout.
# Returns:
#   0 on success.
# ==============================================================================
_print_hw_internal_screen() {
  local dsi_stat bl_path bl_val fb_name fb_blank fb_mean \
        st_mean fb_state fb_int
  fb_int="$1"

  printf "\n[Internal Screen: %s]\n" "$SCREEN_OUT_INT"
  if [[ -d "$PANEL_DRIVER_PATH" ]]; then
    printf "  Panel Driver: Loaded (%s)\n" "$(basename "$PANEL_DRIVER_PATH")"
  else
    printf "  Panel Driver: Not Loaded\n"
  fi

  dsi_stat=$(find "$DRM_PATH" -maxdepth 1 -name "card*-${SCREEN_OUT_INT}" \
    2>/dev/null | head -n 1)
  if [[ -n "$dsi_stat" ]] && [[ -f "$dsi_stat/status" ]]; then
    printf "  DRM Status: %s\n" \
      "$(cat "$dsi_stat/status" 2>/dev/null || printf "%s\n" "error")"
  else
    printf "  DRM Status: Not Found\n"
  fi

  bl_path=$(_get_backlight_path)
  if [[ -n "$bl_path" ]]; then
    if [[ -f "$bl_path/bl_power" ]]; then
      bl_val=$(cat "$bl_path/bl_power" 2>/dev/null)
      bl_mean="Unknown"
      [[ "$bl_val" == "$SYSFS_BACKLIGHT_POWER_ON" ]] && bl_mean="ON"
      [[ "$bl_val" == "$SYSFS_BACKLIGHT_POWER_OFF" ]] && bl_mean="OFF"
      printf "  Backlight Power: %s (%s)\n" "$bl_val" "$bl_mean"
    fi
    if [[ -f "$bl_path/brightness" ]]; then
      printf "  Backlight Brightness: %s\n" \
        "$(cat "$bl_path/brightness" 2>/dev/null)"
    fi
  else
    printf "  Backlight: Not Found\n"
  fi

  if [[ -n "$fb_int" ]]; then
    fb_name=$(cat "$fb_int/name")
    fb_blank=$(cat "$fb_int/blank" 2>/dev/null)
    [[ -z "$fb_blank" ]] && fb_blank="N/A"
    fb_mean=""
    [[ "$fb_blank" == "$SYSFS_FRAMEBUFFER_UNBLANK" ]] && fb_mean=" (UNBLANK/ON)"
    [[ "$fb_blank" == "$SYSFS_FRAMEBUFFER_BLANK" ]] || \
      [[ "$fb_blank" == "4" ]] && fb_mean=" (BLANK/OFF)"
    printf "  Framebuffer Blank (%s): %s%s\n" "$fb_name" "$fb_blank" "$fb_mean"

    fb_state=$(cat "$fb_int/state" 2>/dev/null)
    [[ -z "$fb_state" ]] && fb_state="N/A"
    st_mean=""
    [[ "$fb_state" == "0" ]] && st_mean=" (Normal/Running)"
    [[ "$fb_state" == "1" ]] && st_mean=" (Suspended)"
    printf "  Framebuffer State (%s): %s%s\n" "$fb_name" "$fb_state" "$st_mean"
  fi
}

# ==============================================================================
# _print_hw_external_screen
#
# Helper function to print external hardware screen status.
#
# Globals:
#   SCREEN_OUT_EXT, SYSFS_FRAMEBUFFER_UNBLANK, SYSFS_FRAMEBUFFER_BLANK
# Arguments:
#   $1 - fb_ext: external framebuffer path
# Outputs:
#   Writes status to stdout.
# Returns:
#   0 on success.
# ==============================================================================
_print_hw_external_screen() {
  local hdmi_stat fb_name fb_blank fb_mean st_mean fb_state fb_ext
  fb_ext="$1"

  printf "\n[External Screen: %s]\n" "$SCREEN_OUT_EXT"
  hdmi_stat=$(find "$DRM_PATH" -maxdepth 1 -name "card*-${SCREEN_OUT_EXT}" \
    2>/dev/null | head -n 1)
  if [[ -n "$hdmi_stat" ]]; then
    local card_name card_base driver_path
    card_name=$(basename "$hdmi_stat")
    card_base=${card_name%%-*}
    if [[ -e "$DRM_PATH/$card_base/device/driver" ]]; then
      driver_path=$(readlink -f "$DRM_PATH/$card_base/device/driver" \
        2>/dev/null)
      printf "  Display Driver: Loaded (%s)\n" "$(basename "$driver_path")"
    else
      printf "  Display Driver: Not Loaded\n"
    fi

    if [[ -f "$hdmi_stat/status" ]]; then
      printf "  DRM Status: %s\n" \
      "$(cat "$hdmi_stat/status" 2>/dev/null || printf "%s\n" "error")"
    else
      printf "  DRM Status: Not Found\n"
    fi
  else
    printf "  DRM Status: Not Found\n"
  fi

  if [[ -n "$fb_ext" ]]; then
    fb_name=$(cat "$fb_ext/name")
    fb_blank=$(cat "$fb_ext/blank" 2>/dev/null)
    [[ -z "$fb_blank" ]] && fb_blank="N/A"
    fb_mean=""
    [[ "$fb_blank" == "$SYSFS_FRAMEBUFFER_UNBLANK" ]] && fb_mean=" (UNBLANK/ON)"
    [[ "$fb_blank" == "$SYSFS_FRAMEBUFFER_BLANK" ]] || \
      [[ "$fb_blank" == "4" ]] && fb_mean=" (BLANK/OFF)"
    printf "  Framebuffer Blank (%s): %s%s\n" "$fb_name" "$fb_blank" "$fb_mean"

    fb_state=$(cat "$fb_ext/state" 2>/dev/null)
    [[ -z "$fb_state" ]] && fb_state="N/A"
    st_mean=""
    [[ "$fb_state" == "0" ]] && st_mean=" (Normal/Running)"
    [[ "$fb_state" == "1" ]] && st_mean=" (Suspended)"
    printf "  Framebuffer State (%s): %s%s\n" "$fb_name" "$fb_state" "$st_mean"
  fi
}

# ==============================================================================
# cmd_hw_status
#
# Prints real-time hardware status of panels, DRM, and backlight.
#
# Globals:
#   DRM_PATH, PANEL_DRIVER_PATH, SCREEN_*, SYSFS_*, AUDIO_DEVICE_HDMI
# Arguments:
#   None
# Outputs:
#   Writes hardware parameters to stdout.
# Returns:
#   0 on success.
# ==============================================================================
cmd_hw_status() {
  printf "%s\n" "--- Hardware Status ---"
  local fb_path fb_name
  local fb_int=""
  local fb_ext=""

  for fb_path in "$SYSFS_ROOT/class/graphics"/fb*; do
    [[ -e "$fb_path" ]] || continue
    fb_name=$(cat "$fb_path/name" 2>/dev/null || printf "%s\n" "Unknown")
    if [[ "$fb_name" == *"dsi"* ]]; then
      fb_int="$fb_path"
    elif [[ "$fb_name" == *"vc4"* ]]; then
      fb_ext="$fb_path"
    fi
  done

  _print_hw_internal_screen "$fb_int"
  _print_hw_external_screen "$fb_ext"

  cmd_hdmi_audio_state
  printf "\n-----------------------\n"
}

# ==============================================================================
# cmd_status
#
# Prints the current USM service status, active display resolutions,
# and recent service log entries.
#
# Globals:
#   SVC_NAME
# Arguments:
#   None
# Outputs:
#   Writes status information to stdout.
# Returns:
#   0 on success.
# ==============================================================================
cmd_status() {
  printf "%s\n" "--- USM Status ---"
  local rc=0

  systemctl --user status "$SVC_NAME" \
    -n 10 -l --no-pager 2>/dev/null || rc=$?
  if [[ $rc -ne 0 ]]; then
    printf "(Service not found or failed to load)\n"
  fi

  printf "\nCurrent Resolutions:\n"
  rc=0
  wlr-randr 2>/dev/null | awk '
    /^[^ ]/ { out=$1 }
    /current/ { print out ": " $1 " " $2 }
  ' || rc=$?
  if [[ $rc -ne 0 ]]; then
    printf "(wlr-randr execution failed)\n"
  fi

  if pgrep -u "$(id -u)" -x "kanshi" >/dev/null 2>&1; then
    printf "\nKanshi: running (WARNING: conflicts with USM)\n"
  else
    printf "\nKanshi: stopped\n"
  fi

  printf "\nRecent Service Logs:\n"
  rc=0
  journalctl --user-unit="$SVC_NAME" \
    -n 20 --no-pager || rc=$?
  if [[ $rc -ne 0 ]]; then
    printf "No logs found.\n"
  fi
  printf "%s\n" "------------------"
}

# ==============================================================================
# reload_svc_if_active
#
# Checks if the USM service is active and reloads it if so.
#
# Globals:
#   SVC_NAME
# Arguments:
#   None
# Outputs:
#   Executes systemctl reload if service is active.
# Returns:
#   0 on success.
# ==============================================================================
reload_svc_if_active() {
  local ret=0
  systemctl --user is-active --quiet "$SVC_NAME" || ret=$?

  if [[ $ret -eq 0 ]]; then
    systemctl --user reload "$SVC_NAME"
  fi
}

# ==============================================================================
# cmd_monitor
#
# Starts the USM background monitor daemon. Listens simultaneously to
# two event sources via process substitution: dbus-monitor and udevadm.
#
# Globals:
#   CONF_FILE
# Arguments:
#   None
# Outputs:
#   Writes execution logs and listens to system events.
# Returns:
#   Does not return under normal execution.
# ==============================================================================
cmd_monitor() {
  trap 'reload_config' SIGHUP
  trap 'cleanup_on_exit' EXIT INT TERM

  log "Starting monitor daemon..."
  run_hook "$HOOK_USM_START"
  wait_for_compositor
  _stop_kanshi_if_running
  setup_runtime_dir
  printf '%s\n' "$$" > "$USM_RUN_DIR/usm_monitor.pid"
  rm -f "$USM_RUN_DIR/usm_suspending.lock"
  rm -f "$USM_RUN_DIR/manual_off.lock"
  if _is_hdmi_sysfs_off_active; then
    log "Stale hdmi_sysfs_off.lock at startup: restoring detect."
    _usm_hdmi_sysfs_detect_and_wait 15
    rm -f "$USM_RUN_DIR/hdmi_sysfs_off.lock"
  fi
  rm -f "$USM_RUN_DIR/manual_mode"
  rm -f "$USM_RUN_DIR/state_dirty"
  if [[ -f "$USM_RUN_DIR/idle_off.lock" ]]; then
    local stale_idle=""
    stale_idle=$(cat "$USM_RUN_DIR/idle_off.lock" 2>/dev/null || true)
    if _is_sysfs_idle_off_state "$stale_idle"; then
      log "Stale sysfs idle_off.lock ($stale_idle) at startup: detect."
      _usm_hdmi_sysfs_detect_and_wait 15
    elif [[ "$stale_idle" == "$MODE_EXT" || \
            "$stale_idle" == "$MODE_DUAL" ]]; then
      log "Stale idle_off.lock ($stale_idle) found at startup: waking HDMI."
      _usm_wake_hdmi_dpms || true
    fi
    rm -f "$USM_RUN_DIR/idle_off.lock"
  elif _usm_can_hdmi_sysfs_off && _usm_is_hdmi_sysfs_status_off; then
    _usm_hdmi_sysfs_detect_and_wait 5
  fi
  _sync_usm_swayidle_on_startup
  _with_display_lock update_display_by_hdmi_state || true
  _usm_sync_runtime_state || true

  init_hdmi_audio_default_async &

  FIFO_PATH="$USM_RUN_DIR/monitor_$$.fifo"
  rm -f "$FIFO_PATH" 2>/dev/null
  local fifo_err
  if ! fifo_err=$(mkfifo "$FIFO_PATH" 2>&1); then
    log "Error: Failed to create FIFO at $FIFO_PATH. Error: $fifo_err"
    if [[ "$USM_RUN_DIR" != "/tmp" ]]; then
      log "Warning: Attempting to create FIFO in /tmp as fallback."
      FIFO_PATH="/tmp/monitor_$$.fifo"
      rm -f "$FIFO_PATH" 2>/dev/null
      if ! fifo_err=$(mkfifo "$FIFO_PATH" 2>&1); then
        log "Error: Fallback FIFO failed. Error: $fifo_err"
        exit 1
      fi
    else
      exit 1
    fi
  fi

  local dbus_filter
  dbus_filter="type='signal',"
  dbus_filter+="interface='org.freedesktop.login1.Manager',"
  dbus_filter+="member='PrepareForSleep'"

  if command -v stdbuf >/dev/null 2>&1; then
    stdbuf -oL dbus-monitor --system "$dbus_filter" > "$FIFO_PATH" 2>/dev/null &
  else
    dbus-monitor --system "$dbus_filter" > "$FIFO_PATH" 2>/dev/null &
  fi
  DBUS_PID=$!

  if command -v stdbuf >/dev/null 2>&1; then
    stdbuf -oL udevadm monitor --subsystem=drm > "$FIFO_PATH" 2>/dev/null &
  else
    udevadm monitor --subsystem=drm > "$FIFO_PATH" 2>/dev/null &
  fi
  UDEV_PID=$!

  while read -r line; do
    if [[ "$line" == *"boolean true"* ]]; then
      handle_event_suspend
    elif [[ "$line" == *"boolean false"* ]]; then
      handle_event_resume
    elif [[ "$line" =~ UDEV.*change ]]; then
      handle_event_udev
    fi
  done < "$FIFO_PATH"

  log "Error: Monitor loop unexpectedly closed (EOF). Exiting..."
  exit 1
}

# ==============================================================================
# cmd_service
#
# Runs a systemctl action (start, stop, restart) on the USM service.
#
# Globals:
#   SVC_NAME
# Arguments:
#   $1 - action: The systemctl action to run (e.g. start, stop, restart).
# Outputs:
#   Writes execution logs to stdout/log file.
# Returns:
#   0 on success.
# ==============================================================================
cmd_service() {
  local action="$1"
  systemctl --user "$action" "$SVC_NAME"
  log "Service $action completed."
  if [[ "$action" == "restart" ]] \
     && [[ -f "$HOME/.config/systemd/user/$TRAY_SVC_NAME" ]]; then
    if systemctl --user restart "$TRAY_SVC_NAME" 2>/dev/null; then
      log "Tray service restart completed."
    else
      log "Warning: Failed to restart $TRAY_SVC_NAME."
    fi
  fi
}

# ==============================================================================
# cmd_read_conf
#
# Prints the contents of the current USM configuration file to stdout.
#
# Globals:
#   CONF_FILE
# Arguments:
#   None
# Outputs:
#   Writes file contents to stdout.
# Returns:
#   0 on success.
# ==============================================================================
cmd_read_conf() {
  cat "$CONF_FILE"
}


################################################################################
# 8. Main Entrypoint
################################################################################


# ==============================================================================
# cleanup_on_exit
#
# Cleans up resources when the monitor daemon is terminating. Removes the
# suspending lock file, kills all child processes, and restores swayidle.
#
# Globals:
#   USM_HDMI_DISABLE_SWAYIDLE
# Arguments:
#   None
# Outputs:
#   Writes execution logs to stdout/log file.
# Returns:
#   0 on success.
# ==============================================================================
cleanup_on_exit() {
  # Prevent duplicate execution during exit traps
  [[ -n "${_CLEANUP_DONE:-}" ]] && return
  _CLEANUP_DONE=1

  log "Monitor daemon terminating. Running cleanup..."
  run_hook "$HOOK_USM_STOP"
  [[ -z "${USM_RUN_DIR:-}" ]] || rm -f "$USM_RUN_DIR/usm_suspending.lock"
  [[ -z "${USM_RUN_DIR:-}" ]] || rm -f "$USM_RUN_DIR/usm_monitor.pid"
  [[ -z "${USM_RUN_DIR:-}" ]] || rm -f "$USM_RUN_DIR/runtime_state"
  if _is_hdmi_sysfs_off_active; then
    log "Service exiting during EXT hdmi_sysfs_off: restoring detect."
    _usm_hdmi_sysfs_detect_and_wait 0
    rm -f "$USM_RUN_DIR/hdmi_sysfs_off.lock"
  fi
  [[ -z "${USM_RUN_DIR:-}" ]] || rm -f "$USM_RUN_DIR/manual_mode"
  if [[ -n "${USM_RUN_DIR:-}" && -f "$USM_RUN_DIR/idle_off.lock" ]]; then
    local exit_idle=""
    exit_idle=$(cat "$USM_RUN_DIR/idle_off.lock" 2>/dev/null || true)
    if _is_sysfs_idle_off_state "$exit_idle"; then
      log "Service exiting during sysfs-off: restoring detect."
      _usm_hdmi_sysfs_detect_and_wait 0
      rm -f "$USM_RUN_DIR/idle_off.lock"
    fi
  fi

  [[ -z "${DBUS_PID:-}" ]] || kill "$DBUS_PID" 2>/dev/null || true
  [[ -z "${UDEV_PID:-}" ]] || kill "$UDEV_PID" 2>/dev/null || true
  [[ -z "${FIFO_PATH:-}" ]] || rm -f "$FIFO_PATH" 2>/dev/null || true

  if [[ "${USM_HDMI_IDLE_MODE:-$HDMI_IDLE_NO_SCREEN_OFF}" == \
        "$HDMI_IDLE_DISABLE" ]]; then
    local sys_state
    sys_state=$(systemctl is-system-running 2>/dev/null || true)
    local is_valid_state=false

    for state in "${VALID_SYSTEM_STATES[@]}"; do
      if [[ "$sys_state" == "$state" ]]; then
        is_valid_state=true
        break
      fi
    done

    if [[ "$is_valid_state" == "true" ]]; then
      log "Service exiting: restoring swayidle"
      cmd_start_swayidle || true
    else
      log "System state '$sys_state'. Skipping swayidle restore."
    fi
  fi
}
_cmd_manual_screen_ext() {
  cmd_screen_ext && _usm_set_manual_mode "$MODE_EXT"
}

_cmd_manual_screen_int() {
  auto_update_wayland_display
  if _is_hdmi_sysfs_off_active; then
    if ! usm_is_screen_on "$SCREEN_OUT_INT"; then
      exec_wlr_randr "$SCREEN_ENABLED_YES" "$SCREEN_ENABLED_SKIP" "" 1 \
        || return 1
    fi
    _usm_set_manual_mode "$MODE_INT"
    _usm_write_runtime_state "$MODE_INT"
    return 0
  fi
  local had_ext="false"
  if is_ext_connected || usm_is_screen_detected "$SCREEN_OUT_EXT"; then
    had_ext="true"
  fi
  cmd_screen_int || return "$?"
  if [[ "$had_ext" == "true" ]]; then
    _usm_set_manual_mode "$MODE_INT"
  else
    _usm_clear_manual_mode
  fi
}

_cmd_manual_screen_dual() {
  cmd_screen_dual && _usm_set_manual_mode "$MODE_DUAL"
}

main() {
  local conf_rc=0
  if [[ -f "$CONF_FILE" ]]; then
    # shellcheck disable=SC1090
    source "$CONF_FILE"
    usm_validate_config || conf_rc=$?
  else
    log "Error: Configuration file not found at $CONF_FILE"
    notify_user "Error: Configuration file not found."
    exit 1
  fi

  if [[ $conf_rc -eq 0 ]]; then
    set_log_file_var
  fi

  if (( $# == 0 )); then
    show_usage
    exit 1
  fi

  if [[ $conf_rc -ne 0 ]]; then
    case "$1" in
      read-conf|status|stop|hw_status|version|hdmi-audio-state|\
      log-enable|log-disable|swayidle-disable|screen-reset|notify-test)
        ;;
      *)
        exit 1
        ;;
    esac
  fi

  case "$1" in
    read-conf)   cmd_read_conf ;;
    monitor)     cmd_monitor ;;
    screen-ext)  _with_display_lock _cmd_manual_screen_ext ;;
    screen-int)  _with_display_lock _cmd_manual_screen_int ;;
    screen-dual) _with_display_lock _cmd_manual_screen_dual ;;
    screen-on)   cmd_screen_on ;;
    screen-off)  cmd_screen_off ;;
    screen-switch) cmd_screen_switch ;;
    idle-on)     cmd_idle_on ;;
    idle-off)    cmd_idle_off ;;
    screen-reset) cmd_screen_reset "${2:-}" ;;
    swayidle-enable) cmd_start_swayidle ;;
    swayidle-disable) cmd_stop_swayidle ;;
    status)      cmd_status ;;
    start)       cmd_service "start" ;;
    stop)        cmd_service "stop" ;;
    restart)     cmd_service "restart" ;;
    log-enable)  cmd_log_enable ;;
    log-disable) cmd_log_disable ;;
    hdmi-audio-on)    cmd_hdmi_audio_on ;;
    hdmi-audio-off)   cmd_hdmi_audio_off ;;
    hdmi-audio-state) cmd_hdmi_audio_state ;;
    notify-test) cmd_notify_test ;;
    hw_status)   cmd_hw_status ;;
    version)     printf "USM Version: %s\n" "$USM_VERSION" ;;
    *)
      log "Error: Unknown command '$1'"
      show_usage
      exit 1
      ;;
  esac
}

main "$@"
