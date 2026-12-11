#include "usm_tray_core.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int g_pass = 0;
static int g_fail = 0;

static void check_eq_int(int exp, int got, const char *msg) {
  if (exp == got) {
    g_pass++;
    printf("  PASS: %s\n", msg);
  } else {
    g_fail++;
    fprintf(stderr, "FAIL: %s (expected=%d got=%d)\n", msg, exp, got);
  }
}

static void check_eq_str(const char *exp, const char *got, const char *msg) {
  if (strcmp(exp, got) == 0) {
    g_pass++;
    printf("  PASS: %s\n", msg);
  } else {
    g_fail++;
    fprintf(stderr, "FAIL: %s (expected='%s' got='%s')\n", msg, exp, got);
  }
}

static void write_text(const char *path, const char *content) {
  FILE *fp = fopen(path, "w");
  if (!fp) {
    fprintf(stderr, "FATAL: cannot write %s\n", path);
    exit(1);
  }
  fputs(content, fp);
  fclose(fp);
}

static void test_kv_parser(void) {
  char b1[] = "  DISPLAY_STATE = \"dual\"  \r\n";
  char b2[] = "HDMI_CONNECTED=true # comment\n";
  char b3[] = "  # pure comment\n";
  char b4[] = "NO_EQUALS\n";
  char *k = NULL, *v = NULL;

  check_eq_int(1, usm_parse_kv_line(b1, &k, &v), "T-USM-C-01 quoted kv");
  check_eq_str("DISPLAY_STATE", k, "T-USM-C-01 key");
  check_eq_str("dual", v, "T-USM-C-01 unquoted val");
  check_eq_int(1, usm_parse_kv_line(b2, &k, &v), "T-USM-C-01 inline");
  check_eq_str("true", v, "T-USM-C-01 stripped inline");
  check_eq_int(0, usm_parse_kv_line(b3, &k, &v), "T-USM-C-01 skip comment");
  check_eq_int(0, usm_parse_kv_line(b4, &k, &v), "T-USM-C-01 skip no-eq");
}

static void test_runtime_and_icons(const char *dir) {
  UsmTrayState st;
  char p_pid[256], p_rt[256], pid_s[32];
  snprintf(p_pid, sizeof(p_pid), "%s/usm_monitor.pid", dir);
  snprintf(p_rt, sizeof(p_rt), "%s/runtime_state", dir);

  write_text(p_pid, "");
  write_text(p_rt, "DISPLAY_STATE=ext\nHDMI_CONNECTED=true\n");
  usm_load_runtime(&st, p_pid, p_rt);
  check_eq_int(0, st.daemon_alive, "T-USM-C-02 empty pid -> dead");
  check_eq_str("computer-fail-symbolic", usm_pick_icon(&st),
               "T-USM-C-03 stopped icon");

  snprintf(pid_s, sizeof(pid_s), "%d\n", (int)getpid());
  write_text(p_pid, pid_s);

  write_text(p_rt, "DISPLAY_STATE=int\nHDMI_CONNECTED=false\n");
  usm_load_runtime(&st, p_pid, p_rt);
  check_eq_int(1, st.daemon_alive, "T-USM-C-02 live pid");
  check_eq_str("int", st.display_state, "T-USM-C-02 state int");
  check_eq_int(0, st.hdmi_connected, "T-USM-C-02 hdmi false");
  check_eq_str("video-single-display-symbolic", usm_pick_icon(&st),
               "T-USM-C-03 int single icon");

  write_text(p_rt, "DISPLAY_STATE=ext\nHDMI_CONNECTED=true\n");
  usm_load_runtime(&st, p_pid, p_rt);
  check_eq_str("ext", st.display_state, "T-USM-C-02 state ext");
  check_eq_int(1, st.hdmi_connected, "T-USM-C-02 hdmi true");
  check_eq_str("video-single-display-symbolic", usm_pick_icon(&st),
               "T-USM-C-03 ext single icon");

  write_text(p_rt, "DISPLAY_STATE=dual\nHDMI_CONNECTED=true\n");
  usm_load_runtime(&st, p_pid, p_rt);
  check_eq_str("dual", st.display_state, "T-USM-C-02 state dual");
  check_eq_str("video-joined-displays-symbolic", usm_pick_icon(&st),
               "T-USM-C-03 dual icon");

  write_text(p_rt, "DISPLAY_STATE=off\nHDMI_CONNECTED=false\n");
  usm_load_runtime(&st, p_pid, p_rt);
  check_eq_str("computer-fail-symbolic", usm_pick_icon(&st),
               "T-USM-C-03 off icon");

  write_text(p_rt, "DISPLAY_STATE=bogus\nHDMI_CONNECTED=nope\n");
  usm_load_runtime(&st, p_pid, p_rt);
  check_eq_str("", st.display_state, "T-USM-C-04 invalid state rejected");
  check_eq_str("computer-fail-symbolic", usm_pick_icon(&st),
               "T-USM-C-04 invalid fallback icon");
}

static void test_locale_strings(void) {
  UsmUiStrings u;
  usm_init_strings(&u, "zh_TW.UTF-8");
  check_eq_str("僅內建螢幕", u.mode_int, "T-USM-C-05 zh_TW int");
  check_eq_str("雙螢幕", u.mode_dual, "T-USM-C-05 zh_TW dual");
  check_eq_str("已連線", u.hdmi_conn, "T-USM-C-05 zh_TW hdmi conn");

  usm_init_strings(&u, "en_US.UTF-8");
  check_eq_str("Internal Only", u.mode_int, "T-USM-C-05 en int");
  check_eq_str("Dual Screen", u.mode_dual, "T-USM-C-05 en dual");
  check_eq_str("Connected", u.hdmi_conn, "T-USM-C-05 en hdmi conn");
}

int main(int argc, char **argv) {
  if (argc < 2) {
    fprintf(stderr, "Usage: %s <sandbox_dir>\n", argv[0]);
    return 2;
  }
  test_kv_parser();
  test_runtime_and_icons(argv[1]);
  test_locale_strings();
  printf("C unit tests: %d passed, %d failed\n", g_pass, g_fail);
  return g_fail == 0 ? 0 : 1;
}
