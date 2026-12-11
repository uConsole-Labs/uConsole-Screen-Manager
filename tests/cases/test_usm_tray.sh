#!/bin/bash
# Unit & integration tests for ui/usm_tray and runtime_state IPC.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
# shellcheck source=tests/lib/sandbox.sh
source "$SCRIPT_DIR/../lib/sandbox.sh"
# shellcheck source=tests/lib/assert.sh
source "$SCRIPT_DIR/../lib/assert.sh"

trap sandbox_cleanup EXIT

# 1. Required files exist (T-USM-TRY-01)
for f in \
  "$REPO_ROOT/ui/usm_tray/usm_tray_core.h" \
  "$REPO_ROOT/ui/usm_tray/usm_tray_core.c" \
  "$REPO_ROOT/ui/usm_tray/usm_tray.c" \
  "$REPO_ROOT/ui/usm_tray/test_usm_tray.c" \
  "$REPO_ROOT/ui/usm_tray/Makefile" \
  "$REPO_ROOT/systemd/usm-tray.service"
do
  assert_file_exists "$f" "T-USM-TRY-01 required file exists: $(basename "$f")"
done

# 2. Installer & uninstaller symmetry (T-USM-TRY-02)
assert_file_contains "$REPO_ROOT/install.sh" "install_tray_ui" \
  "T-USM-TRY-02 install.sh integrates install_tray_ui"
assert_file_contains "$REPO_ROOT/install.sh" "usm-tray.service" \
  "T-USM-TRY-02 install.sh manages usm-tray.service"
assert_file_contains "$REPO_ROOT/install.sh" "pkill -x usm-tray" \
  "T-USM-TRY-02 uninstaller stops usm-tray cleanly"

# 3. C core unit tests & conditional GTK3 binary build (T-USM-C-01..06)
sandbox_init "hw_generic_1080p.env"
if command -v gcc >/dev/null 2>&1; then
  cbin="$SANDBOX_DIR/test_usm_tray"
  gcc -O2 -Wall -Wextra \
    -I"$REPO_ROOT/ui/usm_tray" \
    "$REPO_ROOT/ui/usm_tray/usm_tray_core.c" \
    "$REPO_ROOT/ui/usm_tray/test_usm_tray.c" \
    -o "$cbin"
  c_rc=0
  "$cbin" "$SANDBOX_DIR" || c_rc=$?
  assert_eq "0" "$c_rc" "T-USM-C-01..05 usm_tray_core C unit tests pass"

  if command -v make >/dev/null 2>&1 \
     && command -v pkg-config >/dev/null 2>&1 \
     && pkg-config --exists ayatana-appindicator3-0.1 gtk+-3.0; then
    b_rc=0
    make -C "$REPO_ROOT/ui/usm_tray" \
      OUT="$SANDBOX_DIR/usm-tray-check" >/dev/null || b_rc=$?
    assert_eq "0" "$b_rc" "T-USM-C-06 usm-tray GTK3 binary builds cleanly"
    assert_file_exists "$SANDBOX_DIR/usm-tray-check" \
      "T-USM-C-06 usm-tray-check binary produced in sandbox"
  fi
fi

# 4. usm-cli.sh writes atomic runtime_state on switch (T-USM-TRY-03)
bash "$USM_CLI" screen-ext >/dev/null
assert_file_contains "$USM_RUN_DIR_OVERRIDE/runtime_state" \
  "^DISPLAY_STATE=ext$" "T-USM-TRY-03 screen-ext writes DISPLAY_STATE=ext"
assert_file_contains "$USM_RUN_DIR_OVERRIDE/runtime_state" \
  "^HDMI_CONNECTED=true$" "T-USM-TRY-03 screen-ext writes HDMI_CONNECTED=true"

bash "$USM_CLI" screen-dual >/dev/null
assert_file_contains "$USM_RUN_DIR_OVERRIDE/runtime_state" \
  "^DISPLAY_STATE=dual$" "T-USM-TRY-03 screen-dual writes DISPLAY_STATE=dual"

bash "$USM_CLI" screen-int >/dev/null
assert_file_contains "$USM_RUN_DIR_OVERRIDE/runtime_state" \
  "^DISPLAY_STATE=int$" "T-USM-TRY-03 screen-int writes DISPLAY_STATE=int"

sandbox_cleanup
assert_summary "test_usm_tray"
