#include "usm_tray_core.h"
#include <fcntl.h>
#include <glib-unix.h>
#include <gtk/gtk.h>
#include <libayatana-appindicator/app-indicator.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

static AppIndicator *g_ind = NULL;
static int g_lock_fd = -1;
static guint g_refresh_id = 0;
static int g_busy = 0;
static GPid g_child_pid = 0;
static guint g_busy_timer = 0;
static GFileMonitor *g_mon_run = NULL;
static GFileMonitor *g_mon_parent = NULL;
static char g_run_dir[256];
static char g_cli_path[256];
static UsmTrayState g_st;

static void schedule_refresh(void);

static const char *detect_locale(void) {
  const char *loc = getenv("LC_ALL");
  if (!loc || !*loc) loc = getenv("LC_MESSAGES");
  if (!loc || !*loc) loc = getenv("LANG");
  return loc ? loc : "en";
}

static gboolean on_child_timeout(gpointer data) {
  (void)data;
  g_busy_timer = 0;
  if (g_busy && g_child_pid > 0) {
    fprintf(stderr, "usm-tray: usm-cli timed out (15s); sending SIGTERM\n");
    kill((pid_t)g_child_pid, SIGTERM);
  }
  g_busy = 0;
  return G_SOURCE_REMOVE;
}

static void on_child_exit(GPid pid, gint status, gpointer data) {
  (void)data;
  if (g_busy_timer != 0) {
    g_source_remove(g_busy_timer);
    g_busy_timer = 0;
  }
  g_busy = 0;
  g_child_pid = 0;
  if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) {
    fprintf(stderr, "usm-tray: usm-cli exited with status %d\n",
            WIFEXITED(status) ? WEXITSTATUS(status) : -1);
  }
  g_spawn_close_pid(pid);
}

static void on_screen_select(GtkMenuItem *item, gpointer data) {
  (void)item;
  if (g_busy) return;
  const char *cmd = (const char *)data;
  if (g_st.daemon_alive && ((strcmp(cmd, "screen-int") == 0
      && strcmp(g_st.display_state, "int") == 0)
      || (strcmp(cmd, "screen-ext") == 0
          && strcmp(g_st.display_state, "ext") == 0)
      || (strcmp(cmd, "screen-dual") == 0
          && strcmp(g_st.display_state, "dual") == 0))) return;
  if (g_st.daemon_alive && !g_st.hdmi_connected
      && (strcmp(cmd, "screen-ext") == 0
          || strcmp(cmd, "screen-dual") == 0)) return;
  char *argv[] = { g_cli_path, (char *)data, NULL };
  GPid pid = 0;
  GError *err = NULL;
  if (!g_spawn_async(NULL, argv, NULL, G_SPAWN_DO_NOT_REAP_CHILD,
                     NULL, NULL, &pid, &err)) {
    fprintf(stderr, "usm-tray: spawn failed: %s\n",
            err ? err->message : "unknown");
    if (err) g_error_free(err);
    return;
  }
  g_busy = 1;
  g_child_pid = pid;
  g_busy_timer = g_timeout_add_seconds(15, on_child_timeout, NULL);
  g_child_watch_add(pid, on_child_exit, NULL);
}

static void add_info(GtkWidget *menu, const char *text) {
  GtkWidget *it = gtk_menu_item_new_with_label(text);
  gtk_menu_shell_append(GTK_MENU_SHELL(menu), it);
}

static void rebuild_ui(void) {
  char pid_path[300], rt_path[300];
  snprintf(pid_path, sizeof(pid_path), "%s/usm_monitor.pid", g_run_dir);
  snprintf(rt_path, sizeof(rt_path), "%s/runtime_state", g_run_dir);

  usm_init_strings(&g_st.ui, detect_locale());
  usm_load_runtime(&g_st, pid_path, rt_path);

  app_indicator_set_icon_full(g_ind, usm_pick_icon(&g_st), "USM");

  GtkWidget *menu = gtk_menu_new();
  char buf[192];

  snprintf(buf, sizeof(buf), "%s: %s",
           g_st.ui.out_label, usm_output_label(&g_st));
  add_info(menu, buf);

  snprintf(buf, sizeof(buf), "%s: %s", g_st.ui.hdmi_label,
           g_st.hdmi_connected ? g_st.ui.hdmi_conn : g_st.ui.hdmi_disc);
  add_info(menu, buf);

  gtk_menu_shell_append(GTK_MENU_SHELL(menu), gtk_separator_menu_item_new());

  const char *cmds[3] = { "screen-int", "screen-ext", "screen-dual" };
  const char *keys[3] = { "int", "ext", "dual" };
  const char *lbls[3] = {
    g_st.ui.mode_int, g_st.ui.mode_ext, g_st.ui.mode_dual
  };
  for (int i = 0; i < 3; i++) {
    int active = (g_st.daemon_alive
                  && strcmp(g_st.display_state, keys[i]) == 0);
    snprintf(buf, sizeof(buf), "%s%s", active ? "● " : "  ", lbls[i]);
    GtkWidget *it = gtk_menu_item_new_with_label(buf);
    g_signal_connect(it, "activate", G_CALLBACK(on_screen_select),
                     (gpointer)cmds[i]);
    gtk_menu_shell_append(GTK_MENU_SHELL(menu), it);
  }

  gtk_widget_show_all(menu);
  app_indicator_set_menu(g_ind, GTK_MENU(menu));
}

static gboolean do_refresh(gpointer data) {
  (void)data;
  g_refresh_id = 0;
  rebuild_ui();
  return G_SOURCE_REMOVE;
}

static void schedule_refresh(void) {
  if (g_refresh_id != 0) return;
  g_refresh_id = g_timeout_add(100, do_refresh, NULL);
}

static gboolean is_target_file(GFile *f) {
  if (!f) return FALSE;
  char *bn = g_file_get_basename(f);
  if (!bn) return FALSE;
  gboolean hit = (strcmp(bn, "runtime_state") == 0
                  || strcmp(bn, "usm_monitor.pid") == 0);
  g_free(bn);
  return hit;
}

static void on_dir_changed(GFileMonitor *mon, GFile *f, GFile *other,
                           GFileMonitorEvent ev, gpointer data) {
  (void)mon;
  (void)data;
  if (ev != G_FILE_MONITOR_EVENT_CREATED
      && ev != G_FILE_MONITOR_EVENT_CHANGED
      && ev != G_FILE_MONITOR_EVENT_CHANGES_DONE_HINT
      && ev != G_FILE_MONITOR_EVENT_DELETED
      && ev != G_FILE_MONITOR_EVENT_RENAMED
      && ev != G_FILE_MONITOR_EVENT_MOVED_IN) {
    return;
  }
  if (is_target_file(f) || is_target_file(other)) {
    schedule_refresh();
  }
}

static GFileMonitor *watch_dir(const char *path) {
  struct stat st;
  if (stat(path, &st) != 0 || !S_ISDIR(st.st_mode)) return NULL;
  GFile *gf = g_file_new_for_path(path);
  GFileMonitor *m = g_file_monitor_directory(
      gf, G_FILE_MONITOR_NONE, NULL, NULL);
  g_object_unref(gf);
  if (m) g_signal_connect(m, "changed", G_CALLBACK(on_dir_changed), NULL);
  return m;
}

static void on_parent_changed(GFileMonitor *mon, GFile *f, GFile *other,
                              GFileMonitorEvent ev, gpointer data) {
  (void)other;
  (void)data;
  if (ev != G_FILE_MONITOR_EVENT_CREATED || !f) return;
  char *bn = g_file_get_basename(f);
  gboolean hit = (bn && strcmp(bn, "usm") == 0);
  g_free(bn);
  if (!hit) return;
  if (!g_mon_run) {
    g_mon_run = watch_dir(g_run_dir);
    if (g_mon_run && mon == g_mon_parent) {
      g_clear_object(&g_mon_parent);
    }
  }
  schedule_refresh();
}

static void setup_monitors(const char *parent_dir) {
  g_mon_run = watch_dir(g_run_dir);
  if (!g_mon_run) {
    GFile *gf = g_file_new_for_path(parent_dir);
    g_mon_parent = g_file_monitor_directory(
        gf, G_FILE_MONITOR_NONE, NULL, NULL);
    g_object_unref(gf);
    if (g_mon_parent) {
      g_signal_connect(g_mon_parent, "changed",
                       G_CALLBACK(on_parent_changed), NULL);
    }
  }
}

static gboolean acquire_single_instance(const char *rdir) {
  char lpath[300];
  snprintf(lpath, sizeof(lpath), "%s/usm-tray-%u.lock",
           rdir, (unsigned)getuid());
  g_lock_fd = open(lpath, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0600);
  if (g_lock_fd < 0) return FALSE;
  if (flock(g_lock_fd, LOCK_EX | LOCK_NB) != 0) {
    close(g_lock_fd);
    g_lock_fd = -1;
    return FALSE;
  }
  return TRUE;
}

static gboolean on_term_signal(gpointer data) {
  (void)data;
  gtk_main_quit();
  return G_SOURCE_REMOVE;
}

int main(int argc, char **argv) {
  const char *rdir = getenv("XDG_RUNTIME_DIR");
  if (!rdir || !*rdir) rdir = "/tmp";
  const char *home = getenv("HOME");
  if (!home || !*home) return 1;

  snprintf(g_run_dir, sizeof(g_run_dir), "%s/usm", rdir);
  snprintf(g_cli_path, sizeof(g_cli_path), "%s/.local/bin/usm-cli.sh", home);

  if (!acquire_single_instance(rdir)) return 0;
  gtk_init(&argc, &argv);

  g_unix_signal_add(SIGTERM, on_term_signal, NULL);
  g_unix_signal_add(SIGINT, on_term_signal, NULL);

  G_GNUC_BEGIN_IGNORE_DEPRECATIONS
  g_ind = app_indicator_new(
      "usm-tray", "computer-fail-symbolic", APP_INDICATOR_CATEGORY_HARDWARE);
  G_GNUC_END_IGNORE_DEPRECATIONS
  app_indicator_set_status(g_ind, APP_INDICATOR_STATUS_ACTIVE);

  rebuild_ui();
  setup_monitors(rdir);
  gtk_main();

  g_clear_object(&g_mon_run);
  g_clear_object(&g_mon_parent);
  g_clear_object(&g_ind);
  if (g_lock_fd >= 0) close(g_lock_fd);
  return 0;
}
