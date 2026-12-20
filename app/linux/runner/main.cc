#include <glib.h>
#include <stdlib.h>

#include "my_application.h"

// Flutter's Wayland renderer deadlocks with the NVIDIA proprietary driver
// (issue #2): the first frame draws, then the GTK main thread and the raster
// thread wait on each other for good, so the window never finishes opening.
// XWayland uses Flutter's plain OpenGL renderer and is not affected, so on a
// Wayland session with the NVIDIA driver loaded, start on X11 instead.
// GDK_BACKEND set by the user wins; KMESSAGE_WAYLAND=1 forces Wayland.
static void avoid_nvidia_wayland_deadlock() {
  if (g_getenv("GDK_BACKEND") != nullptr) return;
  if (g_strcmp0(g_getenv("KMESSAGE_WAYLAND"), "1") == 0) return;
  if (g_getenv("WAYLAND_DISPLAY") == nullptr) return;
  if (g_getenv("DISPLAY") == nullptr) return;  // no XWayland to fall back to
  if (!g_file_test("/proc/driver/nvidia/version", G_FILE_TEST_EXISTS)) return;
  g_message("NVIDIA driver on Wayland: using XWayland (set KMESSAGE_WAYLAND=1 "
            "to force Wayland)");
  g_setenv("GDK_BACKEND", "x11", TRUE);
}

int main(int argc, char** argv) {
  avoid_nvidia_wayland_deadlock();
  g_autoptr(MyApplication) app = my_application_new();
  return g_application_run(G_APPLICATION(app), argc, argv);
}
