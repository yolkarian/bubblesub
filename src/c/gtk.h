#include <gtk/gtk.h>
#include <epoxy/gl.h>
/* setlocale and the LC_* categories, whose values differ between glibc and
   Darwin (std.c.LC has glibc's). */
#include <locale.h>
/* GDK's macOS backend uses CGL; libepoxy ships no EGL/GLX headers there. */
#if !defined(__APPLE__)
#include <epoxy/egl.h>
#include <epoxy/glx.h>
#endif
