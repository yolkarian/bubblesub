/*
 * Test plugin exporting no `bubblesub_plugin_init`: the host must report the
 * missing symbol and skip the library. Built by the `test-plugin` build step.
 */

#include <stdint.h>

int some_unrelated_symbol(void) { return 0; }
