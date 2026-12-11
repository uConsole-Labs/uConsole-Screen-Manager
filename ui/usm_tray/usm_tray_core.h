#ifndef USM_TRAY_CORE_H
#define USM_TRAY_CORE_H

#include <stddef.h>

typedef struct {
  char out_label[32];
  char hdmi_label[32];
  char mode_int[32];
  char mode_ext[32];
  char mode_dual[32];
  char state_off[32];
  char state_stopped[32];
  char hdmi_conn[32];
  char hdmi_disc[32];
} UsmUiStrings;

typedef struct {
  char display_state[16];
  int hdmi_connected;
  int daemon_alive;
  UsmUiStrings ui;
} UsmTrayState;

int usm_parse_kv_line(char *line, char **out_k, char **out_v);
void usm_init_strings(UsmUiStrings *u, const char *locale);
void usm_load_runtime(UsmTrayState *st, const char *pid_path,
                      const char *rt_path);
const char *usm_output_label(const UsmTrayState *st);
const char *usm_pick_icon(const UsmTrayState *st);

#endif
