/*
 * bubblesub plugin ABI, version 2.
 *
 * A plugin is a shared library (Linux: `*.so`, macOS: `*.dylib`) placed in
 * `$XDG_CONFIG_HOME/bubblesub/scripts/`. bubblesub scans that directory on
 * startup and whenever the `reload-cmds` command runs (the "Reload plugins"
 * menu entry), loads every file whose name ends in the platform's suffix in
 * sorted order and keeps it loaded until the next rescan.
 *
 * A plugin exports two or three symbols:
 *
 *   int      bubblesub_plugin_init(const bs_host *host, const bs_registrar *reg);  -- required
 *   void     bubblesub_plugin_unload(const bs_host *host);        -- optional
 *   uint32_t bubblesub_plugin_abi_version(void);                  -- optional
 *
 * When `bubblesub_plugin_abi_version` is exported, the host checks it
 * *before* calling anything else into the plugin and skips plugins built for
 * a version it does not support. Version 2 only appended `set_result` to
 * `bs_host`, so the host still loads version 1 plugins (their view of
 * `bs_host` is a prefix of the real one). Plugins that do not export the
 * symbol are expected to check `host->abi_version` themselves; a plugin that
 * calls `set_result` needs `host->abi_version >= 2`.
 *
 * `bubblesub_plugin_init` receives the host API and a registrar; it registers
 * its commands and menu items and returns 0 on success. A non-zero return (or
 * a missing symbol, or a mismatching ABI version) makes bubblesub log
 *
 *     problem loading module <file name>:
 *     <reason>
 *
 * and continue without the plugin; a broken plugin never aborts startup.
 * `bubblesub_plugin_unload` (optional) runs before the library is unloaded on
 * reload/exit, like the `on_unload` hook of the Python plugin system.
 *
 * Lifetime rules:
 *
 *  - everything passed to `add_command` / `add_menu_item` is copied by the
 *    host during the call; the plugin may free or reuse its own memory
 *    afterwards (string literals are of course fine to keep);
 *  - `bs_event` strings returned by `event_get` and the `const char *`
 *    returned by `default_style_name` / `arg_str` are owned by the host and
 *    stay valid only until the *next* host call: copy them at once;
 *  - a `void *cmd_ctx` is only valid inside the `run` / `is_enabled` call it
 *    was passed to;
 *  - `const bs_host *host` stays valid until the unload hook returns.
 *
 * This header is kept in sync with `src/plugin/abi.zig` (the Zig side); the C
 * test plugin compiled in the `test-plugin` build step verifies that both
 * describe the same memory layout.
 */

#ifndef BUBBLESUB_PLUGIN_H
#define BUBBLESUB_PLUGIN_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Version of this ABI. A plugin returns its build-time value from
 * `bubblesub_plugin_abi_version`; the host refuses versions it does not
 * support (it supports 1 and 2). */
#define BUBBLESUB_PLUGIN_ABI_VERSION 2u

/* ------------------------------------------------------------------------- */
/* Types shared between the host and plugins                                 */
/* ------------------------------------------------------------------------- */

/* Log levels, matching `bubblesub/api/log.py` (`basic.log_levels`). */
typedef enum bs_log_level {
    BS_LOG_ERROR = 0,
    BS_LOG_WARNING = 1,
    BS_LOG_INFO = 2,
    BS_LOG_DEBUG = 3,
    BS_LOG_CMD_ECHO = 4
} bs_log_level;

/* Return value of a command's `run` callback. */
typedef enum bs_run_result {
    BS_RUN_OK = 0,          /* success */
    BS_RUN_ERROR = 1,       /* CommandError; message from `fail` (optional) */
    BS_RUN_CANCELED = 2,    /* CommandCanceled; logged as "canceled" */
    BS_RUN_UNAVAILABLE = 3  /* CommandUnavailable; message from `fail` */
} bs_run_result;

/* What an argument does with its value (mirrors `api.ArgAction`). */
typedef enum bs_arg_action {
    BS_ARG_STORE = 0,
    BS_ARG_STORE_TRUE = 1,
    BS_ARG_STORE_FALSE = 2,
    BS_ARG_STORE_CONST = 3
} bs_arg_action;

/* One ASS event, as seen by a plugin. */
typedef struct bs_event {
    int64_t start;             /* PTS in milliseconds */
    int64_t end;               /* PTS in milliseconds */
    const char *style_name;    /* never NULL; "" when unset */
    const char *actor;         /* never NULL */
    const char *text;          /* never NULL; newlines are "\N" */
    const char *note;          /* never NULL; newlines are "\N" */
    const char *effect;        /* never NULL */
    int32_t layer;
    int32_t margin_left;
    int32_t margin_right;
    int32_t margin_vertical;
    int32_t is_comment;        /* 0 or 1 */
} bs_event;

/* Declarative counterpart of one `parser.add_argument(...)` call in the
 * Python plugin system (mirrors `api.ArgSpec`). Optional strings may be NULL,
 * meaning "" (help, metavar, const_value) or Python None (default_value).
 * Positional arguments have `flag_count == 0`. */
typedef struct bs_arg {
    const char *dest;
    const char *const *flags;
    size_t flag_count;
    int action;                  /* one of bs_arg_action */
    const char *const_value;     /* BS_ARG_STORE_CONST value, or NULL */
    const char *default_value;   /* argparse default, or NULL */
    int required;                /* optional arguments only */
    int optional_positional;     /* nargs="?" for positionals */
    const char *const *choices;
    size_t choice_count;
    const char *metavar;         /* NULL = dest / DEST */
    const char *help;            /* NULL = "" */
    int group;                   /* index into bs_command.groups, -1 = none */
} bs_arg;

/* A mutually exclusive argument group (`bs_arg.group` indexes these). */
typedef struct bs_group {
    int required;
} bs_group;

struct bs_host;

/* One command. The host copies every array and string. */
typedef struct bs_command {
    const char *const *names;      /* at least one; names[0] is primary */
    size_t name_count;
    const char *help_text;         /* NULL = "" */
    const char *help_text_extra;   /* NULL = "" */
    int silent;                    /* 0/1 */
    const bs_arg *args;
    size_t arg_count;
    const bs_group *groups;        /* optional */
    size_t group_count;
    /* NULL = always enabled; non-zero = enabled (command context: cmd_ctx). */
    int (*is_enabled)(const struct bs_host *host, void *cmd_ctx);
    /* Required. Return value: see bs_run_result. */
    int (*run)(const struct bs_host *host, void *cmd_ctx);
} bs_command;

/* The host API. `ctx` is opaque to plugins: pass it as the first argument of
 * every function pointer below (except the ones taking `cmd_ctx`). */
typedef struct bs_host {
    uint32_t abi_version;
    void *ctx;

    /* Logging (`text` is split into lines like `api.log`). */
    void (*log)(void *ctx, int level, const char *text);

    /* Parses and runs a command line immediately; 0 on success, -1 on a parse
     * error or failed command. */
    int (*run_cmdline)(void *ctx, const char *text);

    /* Events. Indexes are 0-based; setter/getter return 0 on success, -1 when
     * the index is out of range. */
    size_t (*event_count)(void *ctx);
    int (*event_get)(void *ctx, size_t index, bs_event *out);
    int (*event_set_text)(void *ctx, size_t index, const char *text);
    int (*event_set_note)(void *ctx, size_t index, const char *text);
    int (*event_set_actor)(void *ctx, size_t index, const char *text);
    int (*event_set_style)(void *ctx, size_t index, const char *text);
    int (*event_set_effect)(void *ctx, size_t index, const char *text);
    int (*event_set_times)(void *ctx, size_t index, int64_t start, int64_t end);
    int (*event_set_layer)(void *ctx, size_t index, int32_t layer);
    int (*event_set_margins)(void *ctx, size_t index, int32_t left,
                            int32_t right, int32_t vertical);
    int (*event_set_comment)(void *ctx, size_t index, int is_comment);
    /* Inserts a copy of `event` at `index` (clamped to the event count). */
    int (*event_insert)(void *ctx, size_t index, const bs_event *event);
    /* Removes `count` events starting at `index`. */
    int (*event_remove)(void *ctx, size_t index, size_t count);

    /* Selection of subtitles. `selection_get` writes at most `cap` indexes
     * and returns the total number of selected indexes (a value greater than
     * `cap` means the list was truncated). */
    size_t (*selection_count)(void *ctx);
    size_t (*selection_get)(void *ctx, size_t *buf, size_t cap);
    int (*selection_set)(void *ctx, const size_t *indexes, size_t count);

    /* Undo. Returns 1 when a new state was recorded, 0 when nothing changed. */
    int (*undo_push)(void *ctx);

    /* Program state queries. */
    int64_t (*current_pts)(void *ctx);
    /* Returns 0 when the audio view has a selection, -1 otherwise; `start`
     * and `end` are always written when non-NULL. */
    int (*audio_selection)(void *ctx, int64_t *start, int64_t *end);
    /* Name of the file's default style; never NULL. */
    const char *(*default_style_name)(void *ctx);

    /* Command context callbacks: `cmd_ctx` comes from a command's
     * `run` / `is_enabled`. */

    /* Resolves a subtitle selection expression ("selected", "all", "1,2",
     * "2..4", "first", ...) - the Python `SubtitlesSelection`. Writes at most
     * `cap` indexes and returns their total number (a value greater than
     * `cap` means truncation), or -1 when the expression is invalid (an
     * unknown target, a dismissed dialog, ...). */
    ptrdiff_t (*eval_subtitles)(void *cmd_ctx, const char *expr, size_t *buf,
                                size_t cap);
    /* Evaluates a PTS expression ("cf", "+500ms", "a.s", ...) - the Python
     * `Pts`. `has_origin` selects whether unary expressions are relative to
     * `origin`. Returns 0 on success and writes the PTS to `out`, -1 on a
     * syntax error or a dismissed dialog. */
    int (*eval_pts)(void *cmd_ctx, const char *expr, int has_origin,
                    int64_t origin, int64_t *out);
    /* String argument value, or NULL when the argument was not given (or is
     * not a string). */
    const char *(*arg_str)(void *cmd_ctx, const char *dest);
    /* Flag argument value: non-zero when set. */
    int (*arg_flag)(void *cmd_ctx, const char *dest);
    /* Records the message used by BS_RUN_ERROR / BS_RUN_UNAVAILABLE. */
    void (*fail)(void *cmd_ctx, const char *message);
    /* Version 2. Sets the structured result of the command: `json` is a JSON
     * object whose fields become the `result` that bubblesub-cli prints
     * (fields of a second call are appended). Returns 0 on success, -1 when
     * `json` is not a JSON object, -2 on out of memory. */
    int (*set_result)(void *cmd_ctx, const char *json);
} bs_host;

/* Registration API handed to `bubblesub_plugin_init`. */
typedef struct bs_registrar {
    void *ctx;
    /* Registers every name of the command. Returns 0 on success, -1 when the
     * description is invalid (no names, empty dest, bad group index, ...),
     * -2 on out of memory. */
    int (*add_command)(void *ctx, const bs_command *command);
    /* Adds an entry to the "Plugins" menu. `path` is "/"-separated: the last
     * segment is the item's label and `cmdline` the command line it runs,
     * the preceding segments are submenus (created on demand). A segment
     * consisting of "-" is a separator. For example
     *
     *     add_menu_item(ctx, "&Speech recognition/&Japanese", "sr ja");
     *
     * puts "Japanese" under a "Speech recognition" submenu. Returns 0 on
     * success, -1 for an invalid path, -2 on out of memory. */
    int (*add_menu_item)(void *ctx, const char *path, const char *cmdline);
} bs_registrar;

/* ------------------------------------------------------------------------- */
/* Symbols a plugin must (and may) export                                    */
/* ------------------------------------------------------------------------- */

/* Required. Returns the ABI version the plugin was compiled against
 * (BUBBLESUB_PLUGIN_ABI_VERSION). */
uint32_t bubblesub_plugin_abi_version(void);

/* Required. Registers the plugin's commands and menu items; returns 0 on
 * success. A non-zero return discards everything registered so far. */
int bubblesub_plugin_init(const bs_host *host, const bs_registrar *reg);

/* Optional. Called before the library is unloaded (`on_unload`). */
void bubblesub_plugin_unload(const bs_host *host);

#ifdef __cplusplus
}
#endif

#endif /* BUBBLESUB_PLUGIN_H */
