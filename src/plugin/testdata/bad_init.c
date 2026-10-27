/*
 * Test plugin whose `init` fails after registering a command: the host must
 * discard everything it registered, log the failure and unload the library.
 * Built by the `test-plugin` build step.
 */

#include <stdint.h>

#include "bubblesub_plugin.h"

static int noop_run(const bs_host *host, void *cmd_ctx) {
    (void)host;
    (void)cmd_ctx;
    return (int)BS_RUN_OK;
}

static const char *names[] = { "bad-init-command" };
static const bs_command command = {
    .names = names,
    .name_count = 1,
    .help_text = "must never be registered",
    .help_text_extra = NULL,
    .silent = 0,
    .args = NULL,
    .arg_count = 0,
    .groups = NULL,
    .group_count = 0,
    .is_enabled = NULL,
    .run = noop_run,
};

int bubblesub_plugin_init(const bs_host *host, const bs_registrar *reg) {
    (void)host;
    /* Registers fine, but the registration must be rolled back. */
    if (reg->add_command(reg->ctx, &command) != 0) return 1;
    if (reg->add_menu_item(reg->ctx, "&Broken/&Entry", "bad-init-command") != 0) return 1;
    return 7;
}

uint32_t bubblesub_plugin_abi_version(void) { return BUBBLESUB_PLUGIN_ABI_VERSION; }
