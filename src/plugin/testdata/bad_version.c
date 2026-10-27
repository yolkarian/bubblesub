/*
 * Test plugin built against a foreign ABI version: the host must refuse to
 * call into it and skip it, reporting the mismatch. Built by the `test-plugin`
 * build step.
 */

#include <stdint.h>

#include "bubblesub_plugin.h"

/* Deliberately not BUBBLESUB_PLUGIN_ABI_VERSION. */
#define FOREIGN_VERSION 99u

int bubblesub_plugin_init(const bs_host *host, const bs_registrar *reg) {
    /* Reaching this function means the host failed to check the version. */
    (void)reg;
    host->log(host->ctx, (int)BS_LOG_ERROR,
              "bad-version plugin: init must never be called");
    return 1;
}

uint32_t bubblesub_plugin_abi_version(void) { return FOREIGN_VERSION; }
