#include "usm_tray_core.h"
#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

static void copy_str(char *dst, size_t sz, const char *src) {
  snprintf(dst, sz, "%s", src);
}

static char *trim_ws(char *s) {
  while (*s && isspace((unsigned char)*s)) s++;
  size_t len = strlen(s);
  while (len > 0 && isspace((unsigned char)s[len - 1])) s[--len] = '\0';
  return s;
}

int usm_parse_kv_line(char *line, char **out_k, char **out_v) {
  char *p = trim_ws(line);
  if (*p == '\0' || *p == '#') return 0;
  char *eq = strchr(p, '=');
  if (!eq) return 0;
  *eq = '\0';
  char *k = trim_ws(p);
  char *v = trim_ws(eq + 1);
  size_t vl = strlen(v);
  if (vl >= 2 && ((v[0] == '"' && v[vl - 1] == '"')
      || (v[0] == '\'' && v[vl - 1] == '\''))) {
    v[vl - 1] = '\0';
    v++;
  } else {
    char *hash = strchr(v, '#');
    if (hash) {
      *hash = '\0';
      v = trim_ws(v);
    }
  }
  if (*k == '\0') return 0;
  *out_k = k;
  *out_v = v;
  return 1;
}

static int parse_pos_int(const char *s, int *out) {
  if (!s || *s == '\0') return 0;
  char *end = NULL;
  long v = strtol(s, &end, 10);
  if (*end != '\0' || v <= 0 || v > 10000000) return 0;
  *out = (int)v;
  return 1;
}

void usm_init_strings(UsmUiStrings *u, const char *locale) {
  if (locale && strncmp(locale, "zh_TW", 5) == 0) {
    copy_str(u->out_label, sizeof(u->out_label), "目前輸出");
    copy_str(u->hdmi_label, sizeof(u->hdmi_label), "HDMI");
    copy_str(u->mode_int, sizeof(u->mode_int), "僅內建螢幕");
    copy_str(u->mode_ext, sizeof(u->mode_ext), "僅外接螢幕");
    copy_str(u->mode_dual, sizeof(u->mode_dual), "雙螢幕");
    copy_str(u->state_off, sizeof(u->state_off), "已關閉");
    copy_str(u->state_stopped, sizeof(u->state_stopped), "USM 已停止");
    copy_str(u->hdmi_conn, sizeof(u->hdmi_conn), "已連線");
    copy_str(u->hdmi_disc, sizeof(u->hdmi_disc), "未連線");
  } else {
    copy_str(u->out_label, sizeof(u->out_label), "Output");
    copy_str(u->hdmi_label, sizeof(u->hdmi_label), "HDMI");
    copy_str(u->mode_int, sizeof(u->mode_int), "Internal Only");
    copy_str(u->mode_ext, sizeof(u->mode_ext), "External Only");
    copy_str(u->mode_dual, sizeof(u->mode_dual), "Dual Screen");
    copy_str(u->state_off, sizeof(u->state_off), "Off");
    copy_str(u->state_stopped, sizeof(u->state_stopped), "USM Stopped");
    copy_str(u->hdmi_conn, sizeof(u->hdmi_conn), "Connected");
    copy_str(u->hdmi_disc, sizeof(u->hdmi_disc), "Disconnected");
  }
}

void usm_load_runtime(UsmTrayState *st, const char *pid_path,
                      const char *rt_path) {
  st->display_state[0] = '\0';
  st->hdmi_connected = 0;
  st->daemon_alive = 0;

  FILE *fp = fopen(pid_path, "r");
  if (fp) {
    char buf[64];
    if (fgets(buf, sizeof(buf), fp)) {
      int pid = 0;
      if (parse_pos_int(trim_ws(buf), &pid)) {
        char proc[64];
        struct stat sbuf;
        snprintf(proc, sizeof(proc), "/proc/%d", pid);
        if (stat(proc, &sbuf) == 0 && S_ISDIR(sbuf.st_mode))
          st->daemon_alive = 1;
      }
    }
    fclose(fp);
  }

  if (!st->daemon_alive) return;
  fp = fopen(rt_path, "r");
  if (!fp) return;
  char line[256];
  while (fgets(line, sizeof(line), fp)) {
    char *k = NULL, *v = NULL;
    if (!usm_parse_kv_line(line, &k, &v)) continue;
    if (strcmp(k, "DISPLAY_STATE") == 0) {
      if (strcmp(v, "int") == 0 || strcmp(v, "ext") == 0
          || strcmp(v, "dual") == 0 || strcmp(v, "off") == 0) {
        copy_str(st->display_state, sizeof(st->display_state), v);
      }
    } else if (strcmp(k, "HDMI_CONNECTED") == 0) {
      st->hdmi_connected = (strcmp(v, "true") == 0) ? 1 : 0;
    }
  }
  fclose(fp);
}

const char *usm_output_label(const UsmTrayState *st) {
  if (!st->daemon_alive || st->display_state[0] == '\0')
    return st->ui.state_stopped;
  if (strcmp(st->display_state, "int") == 0) return st->ui.mode_int;
  if (strcmp(st->display_state, "ext") == 0) return st->ui.mode_ext;
  if (strcmp(st->display_state, "dual") == 0) return st->ui.mode_dual;
  if (strcmp(st->display_state, "off") == 0) return st->ui.state_off;
  return st->ui.state_stopped;
}

const char *usm_pick_icon(const UsmTrayState *st) {
  if (!st->daemon_alive || st->display_state[0] == '\0')
    return "computer-fail-symbolic";
  if (strcmp(st->display_state, "dual") == 0)
    return "video-joined-displays-symbolic";
  if (strcmp(st->display_state, "int") == 0
      || strcmp(st->display_state, "ext") == 0)
    return "video-single-display-symbolic";
  return "computer-fail-symbolic";
}
