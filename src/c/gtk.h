#include <gtk/gtk.h>
#include <epoxy/gl.h>
/* GDK's macOS backend uses CGL; libepoxy ships no EGL/GLX headers there. */
#if !defined(__APPLE__)
#include <epoxy/egl.h>
#include <epoxy/glx.h>
#endif
