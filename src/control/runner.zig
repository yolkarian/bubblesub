//! Runs CLI requests against the API — one command, or a batch — under the
//! CLI's policies, and writes the JSON response envelope:
//!
//! ```json
//! {"ok":true,"command":"sub-set","rev":43,"result":{…},"changes":{…},"log":[…]}
//! {"ok":false,"command":"sub-shift","rev":42,"error":{"code":"needs_input",
//!  "message":"…","hint":"…","usage":"…"}}
//! ```
//!
//! Policies: prompts are never shown (a command that needed one reports
//! `needs_input`), unsaved changes are kept unless `--unsaved` says
//! otherwise, `--if-rev` refuses to work on a document that changed, and
//! `--dry-run` rolls everything back. `changes` is computed by comparing the
//! serialized document before and after (see `diff.zig`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const api = @import("api");
const cmd = @import("cmd");
const protocol = @import("protocol");

const diff = @import("diff.zig");
const json = cmd.common.json;

pub const Error = Allocator.Error || Io.Writer.Error;

/// Per-request options (the CLI's global flags).
pub const Options = struct {
    /// Refuse to run unless the document is at this revision.
    if_rev: ?u64 = null,
    /// Run, report, then restore the document and the selection.
    dry_run: bool = false,
    /// Include the before/after content of changed events.
    diff: bool = false,
    unsaved: api.gui.UnsavedPolicy = .fail,
    /// Let the command open dialogs for the person at the GUI.
    interactive: bool = false,
    /// Select the changed events afterwards (the GUI scrolls to them).
    reveal: bool = false,
    /// Leave `changes` and `log` out of the response.
    quiet: bool = false,
    time_format: api.TimeFormat = .ms,
    /// The caller's working directory: relative path arguments are resolved
    /// against it, not against the session's.
    cwd: ?[]const u8 = null,
};

/// One command of a batch: an argv, or a console command line (which may
/// hold several commands separated by `;`).
pub const BatchItem = union(enum) {
    argv: []const []const u8,
    cmdline: []const u8,
};

/// A failed request, as written under `error`.
pub const Failure = struct {
    code: protocol.ErrorCode,
    message: []const u8,
    hint: []const u8 = "",
    usage: []const u8 = "",
};

pub const Runner = struct {
    api: *api.Api,
    /// A person sits at a GUI, so `--interactive` can work.
    gui_session: bool,

    /// Runs one command given as argv; returns the response envelope.
    pub fn run(self: *Runner, arena: Allocator, argv: []const []const u8, opts: Options) Error![]const u8 {
        const a = self.api;
        const out = try Out.create(arena);
        const name: []const u8 = if (argv.len > 0) argv[0] else "";

        if (try self.precheck(arena, opts)) |failure| {
            try writeFailure(&out.js, name, a.subs.revision, failure);
            return out.text();
        }

        var parse_failure: api.ParseFailure = .{};
        var invocation = a.cmd.parseArgv(arena, argv, &parse_failure) catch |err| {
            const failure = try parseFailureOf(err, parse_failure);
            try writeFailure(&out.js, name, a.subs.revision, failure);
            return out.text();
        };
        defer a.cmd.freeInvocation(&invocation);
        try normalizeArgs(&invocation, opts);
        const command = invocation.command;
        if (opts.dry_run and !dryRunnable(command)) {
            try writeFailure(&out.js, command.names[0], a.subs.revision, try dryRunFailure(arena, command));
            return out.text();
        }

        const rev_before = a.subs.revision;
        const before: ?Snapshot = if (command.kind != .query or opts.dry_run)
            try Snapshot.take(arena, a)
        else
            null;

        if (opts.dry_run) a.undo.suppressPushes();
        const step = self.runOne(arena, &invocation, opts);
        if (opts.dry_run) a.undo.resumePushes();

        var report: ?Report = null;
        if (before) |snapshot| {
            report = try Report.compare(arena, a, snapshot, rev_before);
            if (opts.dry_run) try snapshot.restore(a, rev_before);
        }

        const failure = try classify(arena, a, command, step);
        var revealed: []const usize = &.{};
        if (failure == null and opts.reveal and !opts.dry_run) {
            if (report) |r| revealed = try reveal(arena, a, r.doc);
        }

        const js = &out.js;
        try js.beginObject();
        try js.objectField("ok");
        try js.write(failure == null);
        try js.objectField("command");
        try js.write(command.names[0]);
        try js.objectField("rev");
        try js.write(a.subs.revision);
        if (opts.dry_run) {
            try js.objectField("dry_run");
            try js.write(true);
        }
        if (failure) |f| try writeError(js, f);
        if (failure == null) {
            if (step.outcome.result) |result| {
                try js.objectField("result");
                try writeRaw(js, result);
            }
        }
        if (!opts.quiet) {
            if (report) |r| try r.write(arena, js, a, opts);
            try writeLog(js, step.log);
        }
        if (revealed.len > 0) {
            try js.objectField("revealed");
            try json.writeIndexes(js, revealed);
        }
        try js.endObject();
        return out.text();
    }

    /// Runs several commands as one undo step. Everything is parsed first,
    /// so a typo cannot leave half the batch applied; with `atomic`, a failing
    /// command rolls the whole batch back.
    pub fn batch(self: *Runner, arena: Allocator, items: []const BatchItem, atomic: bool, opts: Options) Error![]const u8 {
        const a = self.api;
        const out = try Out.create(arena);
        const js = &out.js;

        if (try self.precheck(arena, opts)) |failure| {
            try writeFailure(js, "batch", a.subs.revision, failure);
            return out.text();
        }

        var argv_invocations: std.ArrayList(*api.Invocation) = .empty;
        var line_invocations: std.ArrayList([]api.Invocation) = .empty;
        defer {
            for (argv_invocations.items) |invocation| a.cmd.freeInvocation(invocation);
            for (line_invocations.items) |list| a.cmd.freeInvocations(list);
        }
        var ordered: std.ArrayList(*api.Invocation) = .empty;
        for (items, 0..) |item, item_index| {
            switch (item) {
                .argv => |argv| {
                    var parse_failure: api.ParseFailure = .{};
                    const invocation = try arena.create(api.Invocation);
                    invocation.* = a.cmd.parseArgv(arena, argv, &parse_failure) catch |err| {
                        try writeBatchParseFailure(js, a, item_index, try parseFailureOf(err, parse_failure));
                        return out.text();
                    };
                    try argv_invocations.append(arena, invocation);
                    try ordered.append(arena, invocation);
                },
                .cmdline => |line| {
                    const list = a.cmd.parseCmdline(line) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.CommandNotFound, error.BadInvocation => {
                            const failure: Failure = .{
                                .code = if (err == error.CommandNotFound) .unknown_command else .usage,
                                .message = try arena.dupe(u8, a.cmd.lastMessage()),
                            };
                            try writeBatchParseFailure(js, a, item_index, failure);
                            return out.text();
                        },
                    };
                    try line_invocations.append(arena, list);
                    for (list) |*invocation| try ordered.append(arena, invocation);
                },
            }
        }

        for (ordered.items, 0..) |invocation, index| {
            try normalizeArgs(invocation, opts);
            if (opts.dry_run and !dryRunnable(invocation.command)) {
                try writeBatchParseFailure(js, a, index, try dryRunFailure(arena, invocation.command));
                return out.text();
            }
        }

        const rev_before = a.subs.revision;
        const before = try Snapshot.take(arena, a);

        var steps: std.ArrayList(Step) = .empty;
        var failed_index: ?usize = null;
        var failure: ?Failure = null;
        a.undo.suppressPushes();
        for (ordered.items, 0..) |invocation, index| {
            const step = self.runOne(arena, invocation, opts);
            try steps.append(arena, step);
            if (try classify(arena, a, invocation.command, step)) |f| {
                failed_index = index;
                failure = f;
                break;
            }
        }
        a.undo.resumePushes();

        const report = try Report.compare(arena, a, before, rev_before);
        const rolled_back = opts.dry_run or (failure != null and atomic);
        if (rolled_back) {
            try before.restore(a, rev_before);
        } else if (!report.doc.isEmpty()) {
            _ = a.undo.push();
        }

        try js.beginObject();
        try js.objectField("ok");
        try js.write(failure == null);
        try js.objectField("command");
        try js.write("batch");
        try js.objectField("rev");
        try js.write(a.subs.revision);
        if (opts.dry_run) {
            try js.objectField("dry_run");
            try js.write(true);
        }
        if (failure) |f| {
            try writeError(js, f);
            try js.objectField("failed_index");
            try js.write(failed_index.? + 1);
            try js.objectField("rolled_back");
            try js.write(rolled_back);
        }
        try js.objectField("results");
        try js.beginArray();
        for (steps.items, 0..) |step, index| {
            const invocation = ordered.items[index];
            try js.beginObject();
            try js.objectField("command");
            try js.write(invocation.command.names[0]);
            try js.objectField("ok");
            try js.write(failed_index == null or index != failed_index.?);
            if (step.outcome.result) |result| {
                if (step.outcome.status == .ok) {
                    try js.objectField("result");
                    try writeRaw(js, result);
                }
            }
            if (!opts.quiet) try writeLog(js, step.log);
            try js.endObject();
        }
        try js.endArray();
        if (!opts.quiet and (!rolled_back or opts.dry_run)) try report.write(arena, js, a, opts);
        try js.endObject();
        return out.text();
    }

    fn precheck(self: *Runner, arena: Allocator, opts: Options) Allocator.Error!?Failure {
        if (opts.interactive and !self.gui_session) return .{
            .code = .usage,
            .message = "--interactive needs a GUI session: there is nobody to answer dialogs here",
        };
        if (opts.if_rev) |expected| {
            const current = self.api.subs.revision;
            if (expected != current) return .{
                .code = .conflict,
                .message = try std.fmt.allocPrint(arena, "the document is at rev {d}, not {d}", .{ current, expected }),
                .hint = "someone else changed it: read it again and retry with the new --if-rev",
            };
        }
        return null;
    }

    /// Runs one invocation with the CLI's prompt and unsaved policies and the
    /// log collector installed.
    fn runOne(self: *Runner, arena: Allocator, invocation: *api.Invocation, opts: Options) Step {
        const a = self.api;
        const gui = &a.gui;
        const saved_policy = gui.policy;
        const saved_unsaved = gui.unsaved;
        gui.policy = if (opts.interactive) .interactive else .non_interactive;
        gui.unsaved = if (opts.interactive and opts.unsaved == .fail) .ask else opts.unsaved;
        gui.suppressed = null;
        defer {
            gui.policy = saved_policy;
            gui.unsaved = saved_unsaved;
        }

        var collector: api.log.Capture = .{ .arena = arena };
        const saved_capture = a.log.capture;
        a.log.capture = &collector;
        defer a.log.capture = saved_capture;

        const outcome = a.cmd.runInvocationOutcome(invocation, .{
            .arena = arena,
            .origin = .cli,
            .time_format = opts.time_format,
        });
        const suppressed = gui.suppressed;
        gui.suppressed = null;
        return .{ .outcome = outcome, .suppressed = suppressed, .log = collector.entries.items };
    }
};

const Step = struct {
    outcome: api.Outcome,
    suppressed: ?api.gui.Suppressed,
    log: []const api.LogEntry,
};

/// The document and the selection before a request.
const Snapshot = struct {
    text: []const u8,
    selection: []const usize,

    fn take(arena: Allocator, a: *api.Api) Allocator.Error!Snapshot {
        return .{
            .text = try a.subs.assToOwnedString(arena),
            .selection = try arena.dupe(usize, a.subs.selectedIndexes()),
        };
    }

    /// Puts the document, the selection and the revision back.
    fn restore(self: Snapshot, a: *api.Api, revision: u64) Allocator.Error!void {
        const current = try a.subs.assToOwnedString(a.gpa);
        defer a.gpa.free(current);
        if (!std.mem.eql(u8, current, self.text)) {
            a.subs.restoreFromString(self.text) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // The text came out of the same serializer a moment ago, so
                // this cannot really happen; say so if it ever does.
                else => a.log.err("cannot restore the document: {s}", .{@errorName(err)}),
            };
        }
        try a.subs.setSelectedIndexes(self.selection);
        a.subs.revision = revision;
    }
};

/// What a request changed. The state after the request is kept, because a
/// dry run has already put the document back when the report is written.
const Report = struct {
    doc: diff.Changes,
    before: Snapshot,
    after: Snapshot,
    selection_changed: bool,
    rev_before: u64,

    fn compare(arena: Allocator, a: *api.Api, before: Snapshot, rev_before: u64) Allocator.Error!Report {
        const after = try Snapshot.take(arena, a);
        return .{
            .doc = try diff.compute(arena, before.text, after.text),
            .before = before,
            .after = after,
            .selection_changed = !std.mem.eql(usize, before.selection, after.selection),
            .rev_before = rev_before,
        };
    }

    /// Writes `changes` with the parts that changed (and `diff` with
    /// `--diff`); nothing when nothing changed.
    fn write(self: Report, arena: Allocator, js: *std.json.Stringify, a: *api.Api, opts: Options) Error!void {
        const changes = self.doc;
        if (changes.isEmpty() and !self.selection_changed) return;
        try js.objectField("changes");
        try js.beginObject();
        try js.objectField("rev_before");
        try js.write(self.rev_before);
        if (changes.eventsChanged()) {
            try js.objectField("events");
            try js.beginObject();
            try js.objectField("inserted");
            try js.write(changes.events_inserted);
            try js.objectField("modified");
            try js.write(changes.events_modified);
            try js.objectField("removed");
            try js.write(changes.events_removed);
            try js.endObject();
        }
        if (changes.styles_added.len + changes.styles_removed.len + changes.styles_modified.len > 0) {
            try js.objectField("styles");
            try js.beginObject();
            try js.objectField("added");
            try js.write(changes.styles_added);
            try js.objectField("removed");
            try js.write(changes.styles_removed);
            try js.objectField("modified");
            try js.write(changes.styles_modified);
            try js.endObject();
        }
        if (changes.info.len > 0) {
            try js.objectField("info");
            try js.write(changes.info);
        }
        if (self.selection_changed) {
            try js.objectField("selection");
            try json.writeIndexes(js, self.after.selection);
        }
        try js.endObject();

        if (opts.diff and changes.eventsChanged()) try self.writeDiff(arena, js, a, opts);
    }

    /// `diff`: the changed events before and after.
    fn writeDiff(self: Report, arena: Allocator, js: *std.json.Stringify, a: *api.Api, opts: Options) Error!void {
        const changes = self.doc;
        const old = a.subs.parseSnapshot(arena, self.before.text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        const new = a.subs.parseSnapshot(arena, self.after.text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        const events = new.events;
        const fields = json.default_event_fields;

        try js.objectField("diff");
        try js.beginArray();
        for (changes.events_modified, changes.events_modified_before) |after_index, before_index| {
            try js.beginObject();
            try js.objectField("index");
            try js.write(after_index);
            if (before_index - 1 < old.events.len()) {
                try js.objectField("before");
                try json.writeEvent(arena, js, opts.time_format, old.events.get(before_index - 1), before_index - 1, fields);
            }
            if (after_index - 1 < events.len()) {
                try js.objectField("after");
                try json.writeEvent(arena, js, opts.time_format, events.get(after_index - 1), after_index - 1, fields);
            }
            try js.endObject();
        }
        for (changes.events_inserted) |after_index| {
            if (after_index - 1 >= events.len()) continue;
            try js.beginObject();
            try js.objectField("index");
            try js.write(after_index);
            try js.objectField("after");
            try json.writeEvent(arena, js, opts.time_format, events.get(after_index - 1), after_index - 1, fields);
            try js.endObject();
        }
        for (changes.events_removed) |before_index| {
            if (before_index - 1 >= old.events.len()) continue;
            try js.beginObject();
            try js.objectField("removed_index");
            try js.write(before_index);
            try js.objectField("before");
            try json.writeEvent(arena, js, opts.time_format, old.events.get(before_index - 1), before_index - 1, fields);
            try js.endObject();
        }
        try js.endArray();
    }
};

/// Selects the inserted and modified events (`--reveal`); returns their
/// 0-based indexes.
fn reveal(arena: Allocator, a: *api.Api, changes: diff.Changes) Allocator.Error![]const usize {
    var indexes: std.ArrayList(usize) = .empty;
    for (changes.events_inserted) |index| try indexes.append(arena, index - 1);
    for (changes.events_modified) |index| try indexes.append(arena, index - 1);
    if (indexes.items.len == 0) return &.{};
    std.mem.sort(usize, indexes.items, {}, std.sort.asc(usize));
    try a.subs.setSelectedIndexes(indexes.items);
    return indexes.items;
}

/// Turns the outcome of a run into the `error` of the response, if any.
fn classify(arena: Allocator, a: *api.Api, command: *const api.Command, step: Step) Allocator.Error!?Failure {
    const name = command.names[0];
    if (step.suppressed) |suppressed| return switch (suppressed) {
        .prompt => |prompt| try promptFailure(arena, name, prompt),
        .dialog => |dialog| dialogFailure(dialog),
        .unsaved_changes => .{
            .code = .unsaved_changes,
            .message = try std.fmt.allocPrint(arena, "{s} would lose the unsaved changes", .{name}),
            .hint = "save first, or pass --unsaved save (keep them) or --unsaved discard (lose them)",
        },
    };
    const outcome = step.outcome;
    return switch (outcome.status) {
        .ok => null,
        .disabled => .{
            .code = .unavailable,
            .message = outcome.message,
            .hint = disabledHint(a, command),
        },
        .unavailable => .{ .code = .unavailable, .message = outcome.message, .hint = disabledHint(a, command) },
        .canceled => .{ .code = .canceled, .message = outcome.message },
        .command_error => .{ .code = .command_error, .message = outcome.message },
        .failed => .{
            .code = .internal,
            .message = try std.fmt.allocPrint(arena, "{s} failed: {s}", .{ name, outcome.error_name }),
        },
    };
}

/// Why a command that targets the selection by default could not run.
/// Why a command is disabled, when the reason is one the caller can fix.
fn disabledHint(a: *api.Api, command: *const api.Command) []const u8 {
    switch (command.category) {
        .audio_view => if (!a.gui.isWidgetVisible(.spectrogram))
            return "the spectrogram is hidden: show-widget spectrogram --mode show",
        .video_view => if (!a.gui.isWidgetVisible(.video_container))
            return "the video is hidden: show-widget video-container --mode show",
        .playback => if (!a.playback.isReady())
            return "no media is ready: load-video -p FILE --audio, then bubblesub-cli wait media-ready",
        else => {},
    }
    if (a.subs.hasSelection()) return "";
    for (command.args) |arg| {
        const default = arg.default orelse continue;
        if (arg.resolvedType() == .selection and std.mem.eql(u8, default, "selected")) {
            return "nothing is selected: pass the lines explicitly, e.g. -t 3 or -t 2..5";
        }
    }
    return "";
}

fn promptFailure(arena: Allocator, name: []const u8, prompt: api.gui.Prompt) Allocator.Error!Failure {
    const Text = struct { what: []const u8, hint: []const u8 };
    const text: Text = switch (prompt) {
        .open_file => .{ .what = "a file to open", .hint = "pass -p PATH" },
        .save_file => if (std.mem.eql(u8, name, "save"))
            .{ .what = "a file to save to", .hint = "the document was never saved: use save-as -p PATH" }
        else
            .{ .what = "a file to save to", .hint = "pass -p PATH" },
        .save_unnamed => .{
            .what = "a file to save the unsaved changes to",
            .hint = "the document was never saved: save-as -p PATH first, or pass --unsaved discard",
        },
        .time => .{ .what = "a time", .hint = "give the time explicitly instead of ask (e.g. 1:23.450, +500ms, s3.e); for sub-select use nearest=TIME" },
        .number => .{ .what = "a line number", .hint = "give the line number instead of ask-number" },
        .shift => .{ .what = "the amount to shift by", .hint = "pass --by=TIME (relative) or --to=TIME (absolute)" },
        .move_position => .{ .what = "the line to move to", .hint = "pass --to-line N" },
    };
    return .{
        .code = .needs_input,
        .message = try std.fmt.allocPrint(arena, "{s} needs {s}, which the GUI would ask for", .{ name, text.what }),
        .hint = text.hint,
    };
}

fn dialogFailure(dialog: api.gui.Dialog) Failure {
    return switch (dialog) {
        .file_properties => .{
            .code = .interactive_only,
            .message = "the file properties dialog needs a person",
            .hint = "use info-list, info-set, info-unset and info-set-resolution",
        },
        .styles_manager => .{
            .code = .interactive_only,
            .message = "the styles manager needs a person",
            .hint = "use style-list, style-add, style-set, style-rename, style-clone, style-delete and style-move",
        },
        .spell_check => .{
            .code = .interactive_only,
            .message = "the spell check dialog needs a person",
            .hint = "use spell-list, spell-add and spell-ignore",
        },
        .search => .{
            .code = .interactive_only,
            .message = "the search dialog needs a person",
            .hint = "use sub-find",
        },
        .search_and_replace => .{
            .code = .interactive_only,
            .message = "the search and replace dialog needs a person",
            .hint = "use sub-find and sub-replace",
        },
    };
}

/// What `--dry-run` can take back: edits of the document, selection changes
/// and reads. Saving, loading media or playing act outside the document, and
/// undo/redo move the undo history, which the snapshot does not cover.
fn dryRunnable(command: *const api.Command) bool {
    if (command.category == .undo) return false;
    return command.kind == .edit or command.kind == .query or command.category == .select;
}

fn dryRunFailure(arena: Allocator, command: *const api.Command) Allocator.Error!Failure {
    return .{
        .code = .usage,
        .message = try std.fmt.allocPrint(
            arena,
            "--dry-run cannot take back {s} (a {s} command); it covers document edits only",
            .{ command.names[0], command.kind.name() },
        ),
    };
}

/// Reads CLI arguments the way the caller meant them:
///
/// * the CLI prints times as integer milliseconds, so it reads them back the
///   same way: a bare integer given for a time argument means milliseconds
///   (`1500` → `1500ms`, `+40` → `+40ms`); the editor's grammar wants the
///   unit;
/// * a relative path is relative to the caller's working directory (`cwd`),
///   not to the session's.
fn normalizeArgs(invocation: *api.Invocation, opts: Options) Allocator.Error!void {
    const parsed = &invocation.args;
    for (invocation.command.args) |*spec| {
        const text = parsed.str(spec.dest) orelse continue;
        const replacement = switch (spec.resolvedType()) {
            .time => if (isBareInteger(text)) try std.fmt.allocPrint(parsed.gpa, "{s}ms", .{text}) else continue,
            .path => blk: {
                const cwd = opts.cwd orelse continue;
                if (text.len == 0 or std.fs.path.isAbsolute(text)) continue;
                break :blk try std.fs.path.join(parsed.gpa, &.{ cwd, text });
            },
            else => continue,
        };
        errdefer parsed.gpa.free(replacement);
        try parsed.set(spec.dest, .{ .string = replacement });
    }
}

fn isBareInteger(text: []const u8) bool {
    const digits = if (text.len > 0 and (text[0] == '+' or text[0] == '-')) text[1..] else text;
    if (digits.len == 0) return false;
    for (digits) |ch| if (!std.ascii.isDigit(ch)) return false;
    return true;
}

test normalizeArgs {
    const command: api.Command = .{
        .names = &.{"t"},
        .help_text = "T.",
        .args = &.{
            .{ .dest = "path", .value_type = .path, .flags = &.{"-p"}, .help = "p" },
            .{ .dest = "start", .value_type = .time, .flags = &.{"-s"}, .help = "s" },
            .{ .dest = "text", .flags = &.{"--text"}, .help = "t" },
        },
        .run = undefined,
    };
    const gpa = std.testing.allocator;
    var invocation: api.Invocation = .{ .command = &command, .args = .{ .gpa = gpa }, .invocation = &.{} };
    defer invocation.args.deinit();
    try invocation.args.set("path", .{ .string = try gpa.dupe(u8, "out/x.ass") });
    try invocation.args.set("start", .{ .string = try gpa.dupe(u8, "-40") });
    try invocation.args.set("text", .{ .string = try gpa.dupe(u8, "1500") });
    try normalizeArgs(&invocation, .{ .cwd = "/srv/subs" });
    try std.testing.expectEqualStrings("/srv/subs/out/x.ass", invocation.args.str("path").?);
    try std.testing.expectEqualStrings("-40ms", invocation.args.str("start").?);
    // Only typed arguments are touched.
    try std.testing.expectEqualStrings("1500", invocation.args.str("text").?);
}

test isBareInteger {
    try std.testing.expect(isBareInteger("1500"));
    try std.testing.expect(isBareInteger("-40"));
    try std.testing.expect(!isBareInteger("1500ms"));
    try std.testing.expect(!isBareInteger("+"));
    try std.testing.expect(!isBareInteger("1:02.000"));
}

fn parseFailureOf(err: api.cmd.ParseError, failure: api.ParseFailure) Allocator.Error!Failure {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.CommandNotFound => .{
            .code = .unknown_command,
            .message = failure.message,
            .hint = "list the commands with: bubblesub-cli help",
        },
        error.BadInvocation => .{
            .code = .usage,
            .message = failure.message,
            .usage = failure.usage,
        },
    };
}

/// A JSON writer on an arena buffer.
const Out = struct {
    aw: Io.Writer.Allocating,
    js: std.json.Stringify,

    fn create(arena: Allocator) Allocator.Error!*Out {
        const self = try arena.create(Out);
        self.* = .{ .aw = .init(arena), .js = undefined };
        self.js = .{ .writer = &self.aw.writer };
        return self;
    }

    fn text(self: *Out) []const u8 {
        return self.aw.written();
    }
};

fn writeError(js: *std.json.Stringify, failure: Failure) Io.Writer.Error!void {
    try js.objectField("error");
    try js.beginObject();
    try js.objectField("code");
    try js.write(failure.code.name());
    try js.objectField("message");
    try js.write(failure.message);
    if (failure.hint.len > 0) {
        try js.objectField("hint");
        try js.write(failure.hint);
    }
    if (failure.usage.len > 0) {
        try js.objectField("usage");
        try js.write(std.mem.trimEnd(u8, failure.usage, "\n"));
    }
    try js.endObject();
}

/// A complete failure envelope (nothing ran).
pub fn writeFailure(js: *std.json.Stringify, name: []const u8, rev: u64, failure: Failure) Io.Writer.Error!void {
    try js.beginObject();
    try js.objectField("ok");
    try js.write(false);
    try js.objectField("command");
    try js.write(name);
    try js.objectField("rev");
    try js.write(rev);
    try writeError(js, failure);
    try js.endObject();
}

fn writeBatchParseFailure(js: *std.json.Stringify, a: *api.Api, item_index: usize, failure: Failure) Io.Writer.Error!void {
    try js.beginObject();
    try js.objectField("ok");
    try js.write(false);
    try js.objectField("command");
    try js.write("batch");
    try js.objectField("rev");
    try js.write(a.subs.revision);
    try writeError(js, failure);
    try js.objectField("failed_index");
    try js.write(item_index + 1);
    try js.objectField("rolled_back");
    try js.write(false);
    try js.endObject();
}

fn writeLog(js: *std.json.Stringify, entries: []const api.LogEntry) Io.Writer.Error!void {
    if (entries.len == 0) return;
    try js.objectField("log");
    try js.beginArray();
    for (entries) |entry| {
        try js.beginObject();
        try js.objectField("level");
        try js.write(entry.level.name());
        try js.objectField("text");
        try js.write(entry.text);
        try js.endObject();
    }
    try js.endArray();
}

/// Writes already serialized JSON as the next value.
fn writeRaw(js: *std.json.Stringify, raw: []const u8) Io.Writer.Error!void {
    try js.beginWriteRaw();
    try js.writer.writeAll(raw);
    js.endWriteRaw();
}
