/*
 * C test plugin for the bubblesub plugin ABI.
 *
 * Built by the `test-plugin` build step against
 * `src/plugin/bubblesub_plugin.h` (not against the Zig declarations), so it
 * proves the header and `src/plugin/abi.zig` describe the same ABI: it fills
 * in every struct and calls every function pointer, and its commands assert
 * the results. It also pins the struct sizes with static asserts, which is
 * where a field added on one side only shows up first.
 *
 * Commands:
 *
 *   c-test-upper   -t/--target (default `all`)  uppercases the text of the
 *                                               target lines, in one undo
 *                                               step
 *   c-test-report  [--fail] [--cancel] [--unavailable] [--silent]
 *                                               logs a report of the whole
 *                                               host API and exercises the
 *                                               error paths
 *   c-test-stress  <count>                      inserts <count> events,
 *                                               removes them again and logs
 *                                               every accessor
 */

#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "bubblesub_plugin.h"

/* The same numbers `src/plugin/abi.zig` asserts in its layout test. The
 * header only describes the structs, so the checks below compare the sizes a C
 * compiler computes with the sizes the Zig compiler computes. */
_Static_assert(sizeof(bs_event) == 80, "bs_event layout drifted");
_Static_assert(sizeof(bs_arg) == 96, "bs_arg layout drifted");
_Static_assert(sizeof(bs_command) == 88, "bs_command layout drifted");
_Static_assert(sizeof(bs_host) == 240, "bs_host layout drifted");
_Static_assert(sizeof(bs_registrar) == 24, "bs_registrar layout drifted");
_Static_assert(sizeof(bs_group) == 4, "bs_group layout drifted");
_Static_assert(sizeof(bs_log_level) == 4, "bs_log_level is an enum");
_Static_assert(sizeof(bs_run_result) == 4, "bs_run_result is an enum");
_Static_assert(sizeof(bs_arg_action) == 4, "bs_arg_action is an enum");

/* `offsetof` checks pin the field order the Zig side expects. */
_Static_assert(offsetof(bs_event, style_name) == 16, "bs_event.style_name");
_Static_assert(offsetof(bs_event, layer) == 56, "bs_event.layer");
_Static_assert(offsetof(bs_event, is_comment) == 72, "bs_event.is_comment");
_Static_assert(offsetof(bs_command, run) == 80, "bs_command.run");
_Static_assert(offsetof(bs_host, event_count) == 32, "bs_host.event_count");
_Static_assert(offsetof(bs_host, fail) == 224, "bs_host.fail");
_Static_assert(offsetof(bs_host, set_result) == 232, "bs_host.set_result");
_Static_assert(offsetof(bs_registrar, add_menu_item) == 16, "bs_registrar.add_menu_item");

/* The ABI version this file was written against. */
static const uint32_t test_abi_version = BUBBLESUB_PLUGIN_ABI_VERSION;

/* Whether the C plugin saw its own unload hook; logged by the next load so a
 * test can observe that the hook ran (the process keeps the library loaded). */
static int unload_count = 0;

/* ------------------------------------------------------------------------- */

static void log_text(const bs_host *host, bs_log_level level, const char *text) {
    host->log(host->ctx, (int)level, text);
}

static int fail_with(const bs_host *host, void *cmd_ctx, const char *message) {
    host->fail(cmd_ctx, message);
    return (int)BS_RUN_ERROR;
}

/* `c-test-upper`: uppercases the text of every target line. */
static int c_test_upper_run(const bs_host *host, void *cmd_ctx) {
    const char *target = host->arg_str(cmd_ctx, "target");
    if (target == NULL) target = "all";

    const size_t count = host->event_count(host->ctx);
    size_t *indexes = (size_t *)malloc(sizeof(size_t) * (count ? count : 1));
    if (indexes == NULL) return fail_with(host, cmd_ctx, "out of memory");

    const ptrdiff_t resolved = host->eval_subtitles(cmd_ctx, target, indexes, count);
    if (resolved < 0) {
        free(indexes);
        return fail_with(host, cmd_ctx, "invalid subtitle selection");
    }
    const size_t selected = (size_t)resolved;
    if (selected == 0) {
        free(indexes);
        return fail_with(host, cmd_ctx, "nothing to update");
    }

    size_t changed = 0;
    for (size_t i = 0; i < selected; i++) {
        bs_event event;
        if (host->event_get(host->ctx, indexes[i], &event) != 0) continue;

        /* Copy before any other host call: `event.text` is only valid until
         * then. */
        char text[1024];
        size_t n = 0;
        for (; event.text[n] != '\0' && n + 1 < sizeof(text); n++) {
            const char c = event.text[n];
            text[n] = (c >= 'a' && c <= 'z') ? (char)(c - 'a' + 'A') : c;
        }
        text[n] = '\0';

        if (strcmp(text, event.text) == 0) continue;
        if (host->event_set_text(host->ctx, indexes[i], text) != 0) continue;
        indexes[changed++] = indexes[i];
    }

    if (changed == 0) {
        free(indexes);
        return fail_with(host, cmd_ctx, "nothing to change");
    }

    host->undo_push(host->ctx);
    host->selection_set(host->ctx, indexes, changed);
    free(indexes);

    log_text(host, BS_LOG_INFO, "c-test-upper: changed the text of the target lines");
    return (int)BS_RUN_OK;
}

/* One optional `-t`/`--target` flag; `flags` is an array of two strings. */
static const char *c_test_upper_flags[] = { "-t", "--target" };

static const bs_arg c_test_upper_args_with_flag[] = {
    {
        .dest = "target",
        .flags = c_test_upper_flags,
        .flag_count = 2,
        .action = BS_ARG_STORE,
        .const_value = NULL,
        .default_value = "all",
        .required = 0,
        .optional_positional = 0,
        .choices = NULL,
        .choice_count = 0,
        .metavar = NULL,
        .help = "subtitles to process",
        .group = -1,
    },
};

static const char *c_test_upper_names[] = { "c-test-upper" };

static const bs_command c_test_upper = {
    .names = c_test_upper_names,
    .name_count = 1,
    .help_text = "Uppercases the text of given subtitles (C test plugin).",
    .help_text_extra = "Exercises arguments, events, selection, undo and logging.",
    .silent = 0,
    .args = c_test_upper_args_with_flag,
    .arg_count = 1,
    .groups = NULL,
    .group_count = 0,
    .is_enabled = NULL,
    .run = c_test_upper_run,
};

/* `c-test-report`: uses every host accessor once and logs the results. */
static int c_test_report_run(const bs_host *host, void *cmd_ctx) {
    const int want_fail = host->arg_flag(cmd_ctx, "fail");
    const int want_cancel = host->arg_flag(cmd_ctx, "cancel");
    const int want_unavailable = host->arg_flag(cmd_ctx, "unavailable");
    const int want_reload = host->arg_flag(cmd_ctx, "reload");

    const size_t events = host->event_count(host->ctx);
    const size_t selected = host->selection_count(host->ctx);
    size_t selection[16];
    const size_t copied = host->selection_get(host->ctx, selection, 16);
    const int64_t pts = host->current_pts(host->ctx);
    const char *style = host->default_style_name(host->ctx);

    int64_t audio_start = -1;
    int64_t audio_end = -1;
    const int has_audio = host->audio_selection(host->ctx, &audio_start, &audio_end);

    char report[512];
    snprintf(report, sizeof(report),
             "c-test-report: events=%zu selected=%zu copied=%zu pts=%lld style=%s audio=%s",
             events, selected, copied, (long long)pts, style,
             has_audio == 0 ? "yes" : "no");
    log_text(host, BS_LOG_INFO, report);

    if (has_audio == 0) {
        snprintf(report, sizeof(report), "c-test-report: audio %lld..%lld",
                 (long long)audio_start, (long long)audio_end);
        log_text(host, BS_LOG_DEBUG, report);
    }

    /* Read-only event access, including the string fields and the numeric
     * ones. */
    if (events > 0) {
        bs_event event;
        if (host->event_get(host->ctx, 0, &event) == 0) {
            snprintf(report, sizeof(report),
                     "c-test-report: #0 %lld..%lld layer=%d margins=%d/%d/%d comment=%d text=%s note=%s actor=%s style=%s effect=%s",
                     (long long)event.start, (long long)event.end, (int)event.layer,
                     (int)event.margin_left, (int)event.margin_right,
                     (int)event.margin_vertical, (int)event.is_comment,
                     event.text, event.note, event.actor, event.style_name,
                     event.effect);
            log_text(host, BS_LOG_DEBUG, report);
        } else {
            log_text(host, BS_LOG_ERROR, "c-test-report: cannot read event #0");
        }
        /* Out of range access must be refused. */
        if (host->event_get(host->ctx, events, &event) == 0) {
            log_text(host, BS_LOG_ERROR, "c-test-report: out of range event_get succeeded");
        }
        if (host->event_set_text(host->ctx, events, "x") == 0) {
            log_text(host, BS_LOG_ERROR, "c-test-report: out of range event_set_text succeeded");
        }
    }

    /* PTS evaluation, absolute and relative. */
    int64_t evaluated = 0;
    if (host->eval_pts(cmd_ctx, "500ms", 0, 0, &evaluated) == 0) {
        snprintf(report, sizeof(report), "c-test-report: 500ms = %lld", (long long)evaluated);
        log_text(host, BS_LOG_DEBUG, report);
    } else {
        log_text(host, BS_LOG_ERROR, "c-test-report: cannot evaluate 500ms");
    }
    if (host->eval_pts(cmd_ctx, "+1s", 1, 1000, &evaluated) == 0) {
        snprintf(report, sizeof(report), "c-test-report: 1000++1s = %lld", (long long)evaluated);
        log_text(host, BS_LOG_DEBUG, report);
    } else {
        log_text(host, BS_LOG_ERROR, "c-test-report: cannot evaluate +1s");
    }
    if (host->eval_pts(cmd_ctx, "garbage", 0, 0, &evaluated) == 0) {
        log_text(host, BS_LOG_ERROR, "c-test-report: invalid PTS accepted");
    }

    /* Running another command through the host, like a plugin calling
     * `api.cmd.run_cmdline`. */
    if (host->run_cmdline(host->ctx, "noop") != 0) {
        log_text(host, BS_LOG_ERROR, "c-test-report: noop failed");
    }
    if (host->run_cmdline(host->ctx, "this-command-does-not-exist") == 0) {
        log_text(host, BS_LOG_ERROR, "c-test-report: unknown command accepted");
    }

    /* `reload-cmds` from inside a plugin command: the host must not unload
     * the library whose code is running. The reload itself happens after this
     * command returns (the host defers it), so the command keeps working and
     * logs its result below. */
    if (want_reload) {
        if (host->run_cmdline(host->ctx, "reload-cmds") != 0) {
            return fail_with(host, cmd_ctx, "c-test-report: reload-cmds failed");
        }
        /* Still inside the plugin: touching the host proves the code was not
         * unloaded under us. */
        if (host->event_count(host->ctx) != events) {
            return fail_with(host, cmd_ctx, "c-test-report: the reload changed the events");
        }
        log_text(host, BS_LOG_INFO, "c-test-report: reload-cmds requested");
    }

    /* Logging at every level, one with a newline to exercise the splitter. */
    log_text(host, BS_LOG_DEBUG, "c-test-report: debug line");
    log_text(host, BS_LOG_WARNING, "c-test-report: warning line");
    host->log(host->ctx, (int)BS_LOG_CMD_ECHO, "c-test-report: echo line\nsecond line");

    /* An unknown level must be logged as an error by the host, not crash. */
    host->log(host->ctx, 99, "c-test-report: bogus level");

    /* Version 2: the structured result bubblesub-cli prints; something that
     * is not a JSON object is refused. */
    if (host->abi_version >= 2) {
        char result[96];
        snprintf(result, sizeof result, "{\"events\": %zu, \"selected\": %zu}", events, selected);
        if (host->set_result(cmd_ctx, result) != 0) {
            log_text(host, BS_LOG_ERROR, "c-test-report: set_result refused an object");
        }
        if (host->set_result(cmd_ctx, "[1, 2]") != -1) {
            log_text(host, BS_LOG_ERROR, "c-test-report: set_result accepted an array");
        }
    }

    if (want_fail) return fail_with(host, cmd_ctx, "c-test-report: asked to fail");
    if (want_cancel) return (int)BS_RUN_CANCELED;
    if (want_unavailable) {
        host->fail(cmd_ctx, "c-test-report: asked to be unavailable");
        return (int)BS_RUN_UNAVAILABLE;
    }
    return (int)BS_RUN_OK;
}

static const char *c_test_report_names[] = { "c-test-report" };

static const char *c_test_report_flags[] = { "--fail" };
static const char *c_test_report_cancel_flags[] = { "--cancel" };
static const char *c_test_report_unavailable_flags[] = { "--unavailable" };
static const char *c_test_report_reload_flags[] = { "--reload" };

static const bs_arg c_test_report_args[] = {
    {
        .dest = "fail",
        .flags = c_test_report_flags,
        .flag_count = 1,
        .action = BS_ARG_STORE_TRUE,
        .const_value = NULL,
        .default_value = NULL,
        .required = 0,
        .optional_positional = 0,
        .choices = NULL,
        .choice_count = 0,
        .metavar = NULL,
        .help = "return BS_RUN_ERROR",
        .group = -1,
    },
    {
        .dest = "cancel",
        .flags = c_test_report_cancel_flags,
        .flag_count = 1,
        .action = BS_ARG_STORE_TRUE,
        .const_value = NULL,
        .default_value = NULL,
        .required = 0,
        .optional_positional = 0,
        .choices = NULL,
        .choice_count = 0,
        .metavar = NULL,
        .help = "return BS_RUN_CANCELED",
        .group = -1,
    },
    {
        .dest = "unavailable",
        .flags = c_test_report_unavailable_flags,
        .flag_count = 1,
        .action = BS_ARG_STORE_TRUE,
        .const_value = NULL,
        .default_value = NULL,
        .required = 0,
        .optional_positional = 0,
        .choices = NULL,
        .choice_count = 0,
        .metavar = NULL,
        .help = "return BS_RUN_UNAVAILABLE",
        .group = -1,
    },
    {
        .dest = "reload",
        .flags = c_test_report_reload_flags,
        .flag_count = 1,
        .action = BS_ARG_STORE_TRUE,
        .const_value = NULL,
        .default_value = NULL,
        .required = 0,
        .optional_positional = 0,
        .choices = NULL,
        .choice_count = 0,
        .metavar = NULL,
        .help = "run reload-cmds from inside the command",
        .group = -1,
    },
};

static const bs_command c_test_report = {
    .names = c_test_report_names,
    .name_count = 1,
    .help_text = "Exercises every host API call (C test plugin).",
    .help_text_extra = "",
    .silent = 0,
    .args = c_test_report_args,
    .arg_count = 4,
    .groups = NULL,
    .group_count = 0,
    .is_enabled = NULL,
    .run = c_test_report_run,
};

/* `c-test-stress <count>`: inserts and removes events, setter coverage. */
static int c_test_stress_run(const bs_host *host, void *cmd_ctx) {
    const char *count_text = host->arg_str(cmd_ctx, "count");
    int limit = count_text != NULL ? atoi(count_text) : 3;
    if (limit < 0) limit = 0;
    if (limit > 64) limit = 64;

    const size_t base = host->event_count(host->ctx);

    for (int i = 0; i < limit; i++) {
        bs_event event;
        memset(&event, 0, sizeof(event));
        event.start = 1000 * (i + 1);
        event.end = 1000 * (i + 2);
        event.style_name = host->default_style_name(host->ctx);
        event.actor = "c-test";
        event.text = "inserted";
        event.note = "note";
        event.effect = "";
        event.layer = i;
        event.margin_left = 1;
        event.margin_right = 2;
        event.margin_vertical = 3;
        event.is_comment = i % 2;

        if (host->event_insert(host->ctx, base + (size_t)i, &event) != 0) {
            return fail_with(host, cmd_ctx, "cannot insert an event");
        }
    }

    if (host->event_count(host->ctx) != base + (size_t)limit) {
        return fail_with(host, cmd_ctx, "the event count did not grow");
    }

    /* Setters of the freshly inserted events. */
    for (int i = 0; i < limit; i++) {
        const size_t index = base + (size_t)i;
        if (host->event_set_times(host->ctx, index, 2000 + i, 3000 + i) != 0) return fail_with(host, cmd_ctx, "set_times");
        if (host->event_set_layer(host->ctx, index, 7) != 0) return fail_with(host, cmd_ctx, "set_layer");
        if (host->event_set_margins(host->ctx, index, 4, 5, 6) != 0) return fail_with(host, cmd_ctx, "set_margins");
        if (host->event_set_comment(host->ctx, index, 1) != 0) return fail_with(host, cmd_ctx, "set_comment");
        if (host->event_set_actor(host->ctx, index, "actor") != 0) return fail_with(host, cmd_ctx, "set_actor");
        if (host->event_set_effect(host->ctx, index, "effect") != 0) return fail_with(host, cmd_ctx, "set_effect");
        if (host->event_set_note(host->ctx, index, "new note") != 0) return fail_with(host, cmd_ctx, "set_note");
        if (host->event_set_text(host->ctx, index, "new text\nsecond line") != 0) return fail_with(host, cmd_ctx, "set_text");
    }

    bs_event check;
    if (limit > 0 && host->event_get(host->ctx, base, &check) == 0) {
        if (check.layer != 7 || check.margin_left != 4 || check.margin_right != 5 ||
            check.margin_vertical != 6 || check.is_comment != 1 ||
            strcmp(check.actor, "actor") != 0 || strcmp(check.effect, "effect") != 0 ||
            strcmp(check.note, "new note") != 0 ||
            strcmp(check.text, "new text\\Nsecond line") != 0 ||
            check.start != 2000 || check.end != 3000) {
            char report[256];
            snprintf(report, sizeof(report),
                     "c-test-stress: unexpected event: %lld..%lld layer=%d %s/%s/%s/%s",
                     (long long)check.start, (long long)check.end, (int)check.layer,
                     check.text, check.note, check.actor, check.effect);
            log_text(host, BS_LOG_ERROR, report);
            return fail_with(host, cmd_ctx, "the setters did not take effect");
        }
    }

    /* Selection round trip. */
    size_t picked[2];
    picked[0] = base;
    picked[1] = base + (size_t)(limit > 1 ? 1 : 0);
    if (host->selection_set(host->ctx, picked, limit > 1 ? 2 : 1) != 0) {
        return fail_with(host, cmd_ctx, "cannot set the selection");
    }
    if (host->selection_count(host->ctx) != (size_t)(limit > 1 ? 2 : 1)) {
        return fail_with(host, cmd_ctx, "the selection was not stored");
    }

    host->event_remove(host->ctx, base, (size_t)limit);
    if (host->event_count(host->ctx) != base) {
        return fail_with(host, cmd_ctx, "the event count did not shrink");
    }

    log_text(host, BS_LOG_INFO, "c-test-stress: done");
    return (int)BS_RUN_OK;
}

static const char *c_test_stress_names[] = { "c-test-stress" };
static const bs_arg c_test_stress_args[] = {
    {
        .dest = "count",
        .flags = NULL,
        .flag_count = 0,
        .action = BS_ARG_STORE,
        .const_value = NULL,
        .default_value = "3",
        .required = 0,
        .optional_positional = 1,
        .choices = NULL,
        .choice_count = 0,
        .metavar = "count",
        .help = "how many events to insert",
        .group = -1,
    },
};

static const bs_command c_test_stress = {
    .names = c_test_stress_names,
    .name_count = 1,
    .help_text = "Inserts and removes events (C test plugin).",
    .help_text_extra = "",
    .silent = 1,
    .args = c_test_stress_args,
    .arg_count = 1,
    .groups = NULL,
    .group_count = 0,
    .is_enabled = NULL,
    .run = c_test_stress_run,
};

/* ------------------------------------------------------------------------- */

int bubblesub_plugin_init(const bs_host *host, const bs_registrar *reg) {
    if (host->abi_version != BUBBLESUB_PLUGIN_ABI_VERSION) {
        host->log(host->ctx, (int)BS_LOG_ERROR, "c-test: ABI version mismatch");
        return 1;
    }

    if (reg->add_command(reg->ctx, &c_test_upper) != 0) return 2;
    if (reg->add_command(reg->ctx, &c_test_report) != 0) return 3;
    if (reg->add_command(reg->ctx, &c_test_stress) != 0) return 4;

    if (reg->add_menu_item(reg->ctx, "&C tests/&Report", "c-test-report") != 0) return 5;
    if (reg->add_menu_item(reg->ctx, "&C tests/&Uppercase all", "c-test-upper") != 0) return 6;

    /* An invalid path must be refused, not crash. */
    if (reg->add_menu_item(reg->ctx, "", "c-test-report") == 0) {
        host->log(host->ctx, (int)BS_LOG_ERROR, "c-test: empty menu path accepted");
        return 7;
    }

    /* The ABI has no formatted logging; a reload is visible through the log
     * line of `bubblesub_plugin_unload` itself. */
    if (unload_count > 0) {
        host->log(host->ctx, (int)BS_LOG_DEBUG, "c-test: loaded again after an unload");
    }
    return 0;
}

void bubblesub_plugin_unload(const bs_host *host) {
    unload_count += 1;
    host->log(host->ctx, (int)BS_LOG_DEBUG, "c-test plugin unloaded");
}

uint32_t bubblesub_plugin_abi_version(void) { return test_abi_version; }
