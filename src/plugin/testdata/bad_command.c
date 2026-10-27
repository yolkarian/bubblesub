/*
 * Test plugin registering an invalid command (no names): `add_command` must
 * refuse it and the plugin's `init` reports the failure. Built by the
 * `test-plugin` build step.
 */

#include <stdint.h>

#include "bubblesub_plugin.h"

static const bs_command no_names = {
    .names = NULL,
    .name_count = 0,
    .help_text = "invalid",
    .help_text_extra = NULL,
    .silent = 0,
    .args = NULL,
    .arg_count = 0,
    .groups = NULL,
    .group_count = 0,
    .is_enabled = NULL,
    .run = NULL,
};

int bubblesub_plugin_init(const bs_host *host, const bs_registrar *reg) {
    if (reg->add_command(reg->ctx, &no_names) != -1) {
        host->log(host->ctx, (int)BS_LOG_ERROR,
                  "bad-command plugin: an invalid command was accepted");
        return 1;
    }
    return 0;
}

uint32_t bubblesub_plugin_abi_version(void) { return BUBBLESUB_PLUGIN_ABI_VERSION; }
