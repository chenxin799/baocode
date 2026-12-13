#include <sys/resource.h>

#include <stdlib.h>
#include <string.h>
#include <strings.h>

#include "my_application.h"

// The descriptors the app may hold at once, raised from the session's soft
// limit (often 1024) towards its hard one: a process started past it fails,
// and Dart leaves the child it forked then waiting forever with a copy of
// every descriptor open (see macos/Runner/AppDelegate.swift).
static void raise_open_file_limit() {
  struct rlimit limit;
  if (getrlimit(RLIMIT_NOFILE, &limit) != 0) return;
  rlim_t wanted = 10240;
  if (limit.rlim_max != RLIM_INFINITY && limit.rlim_max < wanted) {
    wanted = limit.rlim_max;
  }
  if (limit.rlim_cur != RLIM_INFINITY && limit.rlim_cur < wanted) {
    limit.rlim_cur = wanted;
    setrlimit(RLIMIT_NOFILE, &limit);
  }
}

// In headless mode (see is_headless_mode in my_application.cc) the window
// is never shown and Mesa's llvmpipe software rasterizer runs under Xvfb,
// where it sizes its thread pool to the CPU count and eats the cores at
// startup. Cap it at one thread unless the user already chose -- before
// g_application_run, hence before any GTK/Mesa initialization -- and only
// headless, so the desktop path is unchanged.
static void limit_llvmpipe_threads_headless() {
  const char* headless = getenv("BAOCODE_HEADLESS");
  if (headless == nullptr) return;
  if (strcmp(headless, "1") != 0 && strcasecmp(headless, "true") != 0) return;
  if (getenv("LP_NUM_THREADS") != nullptr) return;
  setenv("LP_NUM_THREADS", "1", 0);
}

int main(int argc, char** argv) {
  limit_llvmpipe_threads_headless();
  raise_open_file_limit();
  g_autoptr(MyApplication) app = my_application_new();
  return g_application_run(G_APPLICATION(app), argc, argv);
}
