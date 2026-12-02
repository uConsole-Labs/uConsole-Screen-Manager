#!/bin/bash
# Verify 4s async delayed switch notifications and jitter suppression.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib/sandbox.sh
source "$SCRIPT_DIR/../lib/sandbox.sh"
# shellcheck source=tests/lib/assert.sh
source "$SCRIPT_DIR/../lib/assert.sh"

trap sandbox_cleanup EXIT

# 1. Non-blocking return (<1500ms) and 4s delayed arrival on screen-ext.
sandbox_init "hw_generic_1080p.env"
t0=$(date +%s%3N)
out=$(bash "$USM_CLI" screen-ext 2>&1)
t1=$(date +%s%3N)
elapsed=$(( t1 - t0 ))
assert_eq "true" "$( (( elapsed < 1500 )) && echo true || echo false )" \
  "screen-ext returned without blocking (${elapsed}ms < 1500ms)"
assert_eq "true" "$( [[ -n "$out" ]] && echo true || echo false )" \
  "screen-ext produced CLI output"
assert_file_not_contains "$USM_MOCK_LOG" "notify-send" \
  "No notification emitted immediately after screen-ext"
sleep 4.5
assert_file_contains "$USM_MOCK_LOG" "External Screen Enabled" \
  "External Screen Enabled notification arrived after 4s delay"
ext_cnt=$(grep -c "External Screen Enabled" "$USM_MOCK_LOG" || true)
assert_eq "1" "$ext_cnt" "Exactly one External Screen Enabled emitted"
sandbox_cleanup

# 2. Rapid plug -> immediate unplug suppresses stale External notification.
sandbox_init "hw_generic_1080p.env"
bash "$USM_CLI" screen-ext >/dev/null
sleep 0.3
bash "$USM_CLI" screen-int >/dev/null
sleep 4.5
assert_file_not_contains "$USM_MOCK_LOG" "External Screen Enabled" \
  "Stale External notification cancelled after rapid unplug"
int_cnt=$(grep -c "Internal Screen Enabled" "$USM_MOCK_LOG" || true)
assert_eq "1" "$int_cnt" "Only Internal Screen Enabled emitted"
sandbox_cleanup

# 3. ABA jitter (plug -> unplug -> plug) deduplicates to one External toast.
sandbox_init "hw_generic_1080p.env"
bash "$USM_CLI" screen-ext >/dev/null
sleep 0.2
bash "$USM_CLI" screen-int >/dev/null
sleep 0.2
bash "$USM_CLI" screen-ext >/dev/null
sleep 4.5
aba_cnt=$(grep -c "External Screen Enabled" "$USM_MOCK_LOG" || true)
assert_eq "1" "$aba_cnt" "ABA jitter emitted exactly one External toast"
assert_file_not_contains "$USM_MOCK_LOG" "Internal Screen Enabled" \
  "Superseded Internal notification cancelled during ABA jitter"
sandbox_cleanup

# 4. False DRM signal (status=connected, EDID=0) triggers no switch or toast.
sandbox_init "hw_dsi_only.env"
sandbox_set_drm "HDMI-A-1" "connected" 0
cat > "$USM_MOCK_STATE_DIR/udev.events" <<'EOF'
SLEEP:0.2
UDEV  [1.0] change   /devices/drm/card2 (drm)
EOF
printf "SLEEP:0.4\n" > "$USM_MOCK_STATE_DIR/dbus.events"
bash "$USM_CLI" monitor >/dev/null 2>&1 || true
log_file=$(find "$USM_LOG_DIR" -name "usm_log_*.log" | head -n 1)
assert_file_contains "$log_file" \
  "DRM change event: state unchanged \(disconnected\)\. Ignored\." \
  "False EDID=0 DRM signal ignored as disconnected"
assert_file_not_contains "$USM_MOCK_LOG" "wlr-randr --output" \
  "False EDID=0 signal performed no wlr-randr switch"
assert_file_not_contains "$USM_MOCK_LOG" "notify-send" \
  "False EDID=0 signal emitted zero notifications"
sandbox_cleanup

# 5. idle-off within 4s cancels delayed toast and flock is not held.
sandbox_init "hw_generic_1080p.env"
bash "$USM_CLI" screen-on >/dev/null
lock_ok="false"
if flock -n "$USM_RUN_DIR_OVERRIDE/usm_display.lock" true; then
  lock_ok="true"
fi
assert_eq "true" "$lock_ok" \
  "usm_display.lock released immediately after screen-on"
bash "$USM_CLI" idle-off >/dev/null
sleep 4.5
assert_file_not_contains "$USM_MOCK_LOG" "External Screen Enabled" \
  "idle-off within 4s cancelled delayed External notification"
sandbox_cleanup

assert_summary "test_notify_jitter"
