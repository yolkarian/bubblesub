//! Search and replace (port of `bubblesub/cmd/search.py`).
//!
//! The Python module is a Qt dialog around four helper functions; the helpers
//! are the part the GUI dialog needs, so they live here as pure, tested
//! functions:
//!
//! * [`SearchMode`] + [`SearchModeHandler`] — which event field is searched
//!   and which widget shows it (`TEXT`, `NOTE`, `ACTOR`, `STYLE`);
//! * [`createSearchRegex`] — `_create_search_regex(text, case_sensitive,
//!   use_regexes)`;
//! * [`find`] — `_search(...)`: positions the selection on the next match and
//!   returns the match span (byte offsets in the searched text);
//! * [`replaceAll`] — `_replace_all(...)`: replaces in every event, returns
//!   the number of replacements;
//! * [`count`] — `_count(...)`;
//! * [`replaceInText`] — `_replace_selection(...)` (the widget part is the
//!   dialog's job, the string surgery is here);
//! * [`narrowMatch`] — `_narrow_match(...)`, the "continue inside the current
//!   line" rule of the search direction.
//!
//! The dialog the commands open must call these with the edited event's text
//! and the current widget selection; [`SearchState`] carries the widget
//! selection and the searched subject text so the helpers never touch Qt.
//!
//! The patterns are PCRE2 ones ([`search_regex.Regex`]), and every offset here
//! is a byte offset into the subject, which is what PCRE2 reports.

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const fmt = @import("fmt");

const cfg = @import("cfg");
const cmd = @import("root.zig");
const search_regex = @import("search_regex.zig");

/// `MAX_HISTORY_ENTRIES`.
pub const MAX_HISTORY_ENTRIES: usize = 25;

/// Search mode in the subtitles grid (`class SearchMode(enum.IntEnum)`).
pub const SearchMode = enum(u8) {
    text = 1,
    note = 2,
    actor = 3,
    style = 4,

    /// `SearchMode(value)` from the config (`mode: 1`).
    pub fn fromInt(value: i64) ?SearchMode {
        return switch (value) {
            1 => .text,
            2 => .note,
            3 => .actor,
            4 => .style,
            else => null,
        };
    }

    /// `int(self._mode)`.
    pub fn toInt(self: SearchMode) i64 {
        return @backingInt(self);
    }
};

/// The widget that displays one search mode (`get_subject_widget_name`).
pub fn subjectWidgetName(mode: SearchMode) api.TargetWidget {
    return switch (mode) {
        .text => .text_editor,
        .note => .note_editor,
        .actor => .actor_editor,
        .style => .style_editor,
    };
}

/// The searched field of an event (`get_subject_text`), with the
/// `\N`→newline translation of the text and note modes.
///
/// The result is owned by `gpa`.
pub fn subjectText(gpa: Allocator, mode: SearchMode, event: *const fmt.ass.Event) Allocator.Error![]u8 {
    return switch (mode) {
        .text => replaceAllOf(gpa, event.text, "\\N", "\n"),
        .note => replaceAllOf(gpa, event.note, "\\N", "\n"),
        .actor => gpa.dupe(u8, event.actor),
        .style => gpa.dupe(u8, event.style_name),
    };
}

/// `text.replace(from, to)`; the result is owned by `gpa`.
fn replaceAllOf(gpa: Allocator, text: []const u8, from: []const u8, to: []const u8) Allocator.Error![]u8 {
    return std.mem.replaceOwned(u8, gpa, text, from, to);
}

/// `set_subject_text`: writes the (possibly replaced) subject back. The text
/// and note setters translate newlines back to `\\N` themselves
/// (`Event.setNormalized`).
pub fn setSubjectText(mode: SearchMode, event: *fmt.ass.Event, value: []const u8) Allocator.Error!void {
    switch (mode) {
        .text => try event.setText(value),
        .note => try event.setNote(value),
        .actor => try event.setActor(value),
        .style => try event.setStyleName(value),
    }
}

/// `_create_search_regex(text, case_sensitive, use_regexes)`:
/// `re.compile(text if use_regexes else re.escape(text), flags)`.
///
/// `re.escape` is not reproduced: with `use_regexes` off the text becomes the
/// pattern verbatim through `PCRE2_LITERAL`, which is what escaping would
/// achieve; with it on, the text is the pattern. `case_sensitive` is the only
/// flag (`re.I` otherwise).
pub fn createSearchRegex(
    text: []const u8,
    case_sensitive: bool,
    use_regexes: bool,
    diag: ?*search_regex.Diagnostic,
) search_regex.Error!search_regex.Regex {
    return search_regex.Regex.init(text, .{
        .caseless = !case_sensitive,
        .literal = !use_regexes,
    }, diag);
}

/// The selection of the editor widget showing the subject
/// (`get_selection_from_widget`), in bytes.
pub const WidgetSelection = struct {
    start: usize,
    end: usize,
};

/// `_replace_selection(handler, new_text)`: spliced text of the subject.
/// Returns the new subject text, owned by `gpa`.
pub fn replaceInText(
    gpa: Allocator,
    subject: []const u8,
    selection: WidgetSelection,
    new_text: []const u8,
) Allocator.Error![]u8 {
    const start = @min(selection.start, subject.len);
    const end = @min(@max(selection.end, start), subject.len);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, subject[0..start]);
    try out.appendSlice(gpa, new_text);
    try out.appendSlice(gpa, subject[end..]);
    return out.toOwnedSlice(gpa);
}

/// One match, as byte offsets into the subject text (`re.Match.span()`).
pub const FoundMatch = search_regex.Span;

/// `_narrow_match`: picks the match to select within one event.
///
/// * for the event under the cursor, the search continues from the current
///   widget selection (nothing when the selection is empty and the direction
///   is backward); otherwise
/// * the first match forward, the last one backward.
pub fn narrowMatch(
    matches: []const FoundMatch,
    is_selected_event: bool,
    selection: WidgetSelection,
    reverse: bool,
) ?FoundMatch {
    if (matches.len == 0) return null;
    if (!is_selected_event) return if (reverse) matches[matches.len - 1] else matches[0];

    if (selection.end == selection.start) {
        return if (reverse) null else matches[0];
    }
    if (reverse) {
        var i = matches.len;
        while (i > 0) {
            i -= 1;
            if (matches[i].start < selection.start) return matches[i];
        }
        return null;
    }
    for (matches) |match| {
        if (match.end > selection.end) return match;
    }
    return null;
}

/// Result of [`find`]: the event to select and the match within it.
pub const SearchResult = struct {
    index: usize,
    match: FoundMatch,
};

/// `_search(...)`: walks the events from the current selection (forward or
/// backward, wrapping around), stopping at the first one with a match the
/// [`narrowMatch`] rule accepts.
///
/// On success the caller sets the selection to `index` and highlights
/// `match` in the editor widget. The events' subjects are read with
/// [`subjectText`].
pub fn find(
    a: *api.Api,
    mode: SearchMode,
    regex: *search_regex.Regex,
    reverse: bool,
    selection: WidgetSelection,
    gpa: Allocator,
) !?SearchResult {
    const events = a.subs.events();
    const num_lines = events.len();
    if (num_lines == 0) return null;

    const selected_idx: ?usize = if (a.subs.hasSelection())
        a.subs.selectedIndexes()[0]
    else
        null;

    const arena = gpa;

    var step: usize = 0;
    while (step < num_lines) : (step += 1) {
        const idx = if (selected_idx) |base| blk: {
            const offset: usize = @intCast(@as(isize, @intCast(step)) *
                (if (reverse) @as(isize, -1) else 1));
            const raw = @as(isize, @intCast(base)) + @as(isize, @intCast(offset));
            const modulo = @mod(raw, @as(isize, @intCast(num_lines)));
            break :blk @as(usize, @intCast(modulo));
        } else if (reverse)
            num_lines - 1 - step
        else
            step;

        const event = events.get(idx);
        const subject = try subjectText(arena, mode, event);
        defer arena.free(subject);

        const matches = try regex.findAll(arena, subject);
        defer arena.free(matches);
        if (matches.len == 0) continue;

        const chosen = narrowMatch(
            matches,
            selected_idx != null and selected_idx.? == idx,
            selection,
            reverse,
        ) orelse continue;

        return .{ .index = idx, .match = chosen };
    }
    return null;
}

/// `_replace_all(...)`: replaces every match in every event, returns how many
/// replacements were made and leaves the selection untouched.
pub fn replaceAll(
    a: *api.Api,
    mode: SearchMode,
    regex: *search_regex.Regex,
    new_text: []const u8,
    gpa: Allocator,
) !usize {
    var capture = a.undo.capture();
    var replaced_count: usize = 0;

    for (a.subs.events().slice()) |event| {
        const subject = try subjectText(gpa, mode, event);
        defer gpa.free(subject);

        const hits = regex.countMatches(subject);
        if (hits == 0) continue;

        var diag: search_regex.Diagnostic = .{};
        const replaced = try regex.sub(gpa, subject, new_text, &diag);
        defer gpa.free(replaced);

        if (!std.mem.eql(u8, subject, replaced)) {
            try setSubjectText(mode, event, replaced);
            replaced_count += hits;
        }
    }

    if (replaced_count > 0) try a.subs.setSelectedIndexes(&.{});
    _ = capture.end();
    return replaced_count;
}

/// `_count(...)`: number of matches over every event.
pub fn count(
    a: *api.Api,
    mode: SearchMode,
    regex: *search_regex.Regex,
    gpa: Allocator,
) !usize {
    var total: usize = 0;
    for (a.subs.events().slice()) |event| {
        const subject = try subjectText(gpa, mode, event);
        defer gpa.free(subject);
        total += regex.countMatches(subject);
    }
    return total;
}

/// The search options (`self._opt`, i.e. `cfg.opt["search"]`).
pub const Options = struct {
    /// `history[0]` is the most recent search.
    history: []const []const u8 = &.{},
    case_sensitive: bool = false,
    use_regexes: bool = false,
    mode: SearchMode = .text,

    /// Reads `cfg.opt["search"]`.
    pub fn load(a: *api.Api, gpa: Allocator) !Options {
        const opt = &a.cfg.opt;
        const raw_mode = opt.getInt("search.mode");
        var list: std.ArrayList([]const u8) = .empty;
        defer list.deinit(gpa);
        if (opt.lookup("search.history")) |value| {
            switch (value.*) {
                .list => |items| for (items.items) |item| switch (item) {
                    .string => |text| try list.append(gpa, text),
                    else => {},
                },
                else => {},
            }
        }
        return .{
            .history = try list.toOwnedSlice(gpa),
            .case_sensitive = opt.getBool("search.case_sensitive"),
            .use_regexes = opt.getBool("search.use_regexes"),
            .mode = SearchMode.fromInt(raw_mode) orelse .text,
        };
    }

    pub fn free(self: Options, gpa: Allocator) void {
        gpa.free(self.history);
    }

    /// The most recent search text (`history[0]`), if any.
    pub fn lastText(self: Options) ?[]const u8 {
        if (self.history.len == 0) return null;
        return self.history[0];
    }
};

// ---------------------------------------------------------------------------
// Commands
// ---------------------------------------------------------------------------

fn runSearch(ctx: *api.Context) anyerror!void {
    try ctx.api.gui.showSearch(false);
}

fn runSearchAndReplace(ctx: *api.Context) anyerror!void {
    try ctx.api.gui.showSearch(true);
}

fn searchRepeatEnabled(ctx: *api.Context) bool {
    // `len(self.api.cfg.opt["search"]["history"]) > 0`, without allocating.
    const value = ctx.api.cfg.opt.lookup("search.history") orelse return false;
    return switch (value.*) {
        .list => |items| items.items.len > 0,
        else => false,
    };
}

/// `SearchRepeat.run`: like the Python command it reports a failed repeat in a
/// message box (`show_notice`). Without a GUI (a headless session) the same
/// search runs over the lines and moves the selection.
fn searchRepeatRun(ctx: *api.Context) anyerror!void {
    const found = ctx.api.gui.searchRepeat(ctx.flag("reverse")) catch |err| switch (err) {
        error.GuiUnavailable => return searchRepeatWithoutGui(ctx),
        else => return err,
    };
    if (found) return;

    if (ctx.api.gui.hasImpl()) {
        _ = ctx.api.gui.messageBox("Search", "No occurences found.", &.{.ok}, .ok);
    } else {
        ctx.api.log.info("no occurences found.", .{});
    }
}

/// `search-repeat` of a session without a window: the last search of the
/// search options (text, case, regex and field), from the selected line on;
/// the result is the line found and the match in it.
fn searchRepeatWithoutGui(ctx: *api.Context) anyerror!void {
    const options = try Options.load(ctx.api, ctx.arena);
    const text = options.lastText() orelse return ctx.unavailable("there is no search to repeat", .{});
    var diag: search_regex.Diagnostic = .{};
    var regex = createSearchRegex(text, options.case_sensitive, options.use_regexes, &diag) catch |err| switch (err) {
        error.BadPattern => return ctx.fail("bad pattern: {s}", .{diag.text}),
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer regex.deinit();
    const result = try find(ctx.api, options.mode, &regex, ctx.flag("reverse"), .{ .start = 0, .end = 0 }, ctx.arena) orelse {
        ctx.api.log.info("no occurences found.", .{});
        return ctx.unavailable("no occurences found", .{});
    };
    try ctx.api.subs.setSelectedIndexes(&.{result.index});
    const subject = try subjectText(ctx.arena, options.mode, ctx.api.subs.events().get(result.index));
    const js = try ctx.out();
    try js.objectField("index");
    try js.write(result.index + 1);
    try js.objectField("match");
    try js.write(subject[result.match.start..result.match.end]);
}

pub const search: api.Command = .{
    .names = &.{"search"},
    .category = .search,
    .kind = .interactive,
    .help_text = "Opens up the search dialog.",
    .run = runSearch,
};

pub const search_and_replace: api.Command = .{
    .names = &.{"search-and-replace"},
    .category = .search,
    .kind = .interactive,
    .help_text = "Opens up the search and replace dialog.",
    .run = runSearchAndReplace,
};

pub const search_repeat: api.Command = .{
    .names = &.{ "search-repeat", "search-again" },
    .category = .search,
    .kind = .state,
    .help_text = "Repeats last search operation.",
    .args = &.{
        .{
            .dest = "reverse",
            .flags = &.{"--above"},
            .action = .store_true,
            .group = 0,
            .help = "search forward",
        },
        .{
            .dest = "reverse",
            .flags = &.{"--below"},
            .action = .store_false,
            .group = 0,
            .help = "search backward",
        },
    },
    .groups = &.{.{ .required = true }},
    .isEnabled = searchRepeatEnabled,
    .run = searchRepeatRun,
};

pub const commands = [_]*const api.Command{ &search, &search_and_replace, &search_repeat };

const testing = std.testing;
const cmd_test_util = @import("common/test_util.zig");

/// `_create_search_regex` for the tests: the pattern with `re.I` off.
fn compileForTest(pattern: []const u8) !search_regex.Regex {
    return search_regex.Regex.init(pattern, .{}, null);
}

test "a text search is a literal pattern" {
    // `re.escape` is `PCRE2_LITERAL`: no backslash, dot or bracket of the
    // typed text is special, and the case flag still applies.
    var literal = try createSearchRegex("a.b (x) \\d", false, false, null);
    defer literal.deinit();
    const spans = try literal.findAll(testing.allocator, "xxA.B (X) \\d yy");
    defer testing.allocator.free(spans);
    try testing.expectEqual(@as(usize, 1), spans.len);
    try testing.expectEqual(@as(usize, 2), spans[0].start);
    try testing.expectEqual(@as(usize, 12), spans[0].end);

    // As a regex the same text also matches `axb`.
    var regex = try createSearchRegex("a.b", true, true, null);
    defer regex.deinit();
    const regex_spans = try regex.findAll(testing.allocator, "axb a.b");
    defer testing.allocator.free(regex_spans);
    try testing.expectEqual(@as(usize, 2), regex_spans.len);
    try testing.expectEqual(@as(usize, 0), regex_spans[0].start);
    try testing.expectEqual(@as(usize, 4), regex_spans[1].start);
}

test "narrow match prefers the next match after the selection" {
    const matches = [_]FoundMatch{
        .{ .start = 0, .end = 2 },
        .{ .start = 5, .end = 7 },
    };
    // Not the selected line: the first match forward, the last one backward.
    try testing.expectEqual(@as(usize, 0), narrowMatch(&matches, false, .{ .start = 0, .end = 0 }, false).?.start);
    try testing.expectEqual(@as(usize, 5), narrowMatch(&matches, false, .{ .start = 0, .end = 0 }, true).?.start);

    // Selected line with an empty selection: the first match forward, none
    // backward.
    try testing.expectEqual(@as(usize, 0), narrowMatch(&matches, true, .{ .start = 3, .end = 3 }, false).?.start);
    try testing.expectEqual(@as(?FoundMatch, null), narrowMatch(&matches, true, .{ .start = 3, .end = 3 }, true));

    // Selected line: continue after the selection.
    try testing.expectEqual(@as(usize, 5), narrowMatch(&matches, true, .{ .start = 1, .end = 2 }, false).?.start);
    try testing.expectEqual(@as(?FoundMatch, null), narrowMatch(&matches, true, .{ .start = 7, .end = 8 }, false));
    try testing.expectEqual(@as(usize, 5), narrowMatch(&matches, true, .{ .start = 6, .end = 7 }, true).?.start);
    try testing.expectEqual(@as(?FoundMatch, null), narrowMatch(&matches, true, .{ .start = 0, .end = 2 }, true));
}

test "replaceInText splices the selection" {
    const replaced = try replaceInText(testing.allocator, "hello world", .{ .start = 6, .end = 11 }, "there");
    defer testing.allocator.free(replaced);
    try testing.expectEqualStrings("hello there", replaced);

    const appended = try replaceInText(testing.allocator, "abc", .{ .start = 3, .end = 3 }, "d");
    defer testing.allocator.free(appended);
    try testing.expectEqualStrings("abcd", appended);
}

test "find walks the events in both directions" {
    var f: cmd_test_util.Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.fillEvents(&.{
        .{ 0, 100 },
        .{ 100, 200 },
        .{ 200, 300 },
    });
    const events = f.api.subs.events();
    try events.get(0).setText("alpha");
    try events.get(1).setText("beta alpha");
    try events.get(2).setText("gamma");

    var regex = try compileForTest("alpha");
    defer regex.deinit();

    // No selection: the first match forward, the last one backward.
    const forward = (try find(&f.api, .text, &regex, false, .{ .start = 0, .end = 0 }, testing.allocator)).?;
    try testing.expectEqual(@as(usize, 0), forward.index);
    try testing.expectEqual(@as(usize, 0), forward.match.start);
    try testing.expectEqual(@as(usize, 5), forward.match.end);

    const backward = (try find(&f.api, .text, &regex, true, .{ .start = 0, .end = 0 }, testing.allocator)).?;
    try testing.expectEqual(@as(usize, 1), backward.index);
    try testing.expectEqual(@as(usize, 5), backward.match.start);

    // With the first event selected, forward search goes to the next one.
    try f.api.subs.setSelectedIndexes(&.{0});
    const next = (try find(&f.api, .text, &regex, false, .{ .start = 0, .end = 5 }, testing.allocator)).?;
    try testing.expectEqual(@as(usize, 1), next.index);
    try testing.expectEqual(@as(usize, 5), next.match.start);
}

test "find searches notes, actors and styles" {
    var f: cmd_test_util.Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.fillEvents(&.{.{ 0, 100 }});
    const event = f.api.subs.events().get(0);
    try event.setNote("a note");
    try event.setActor("actor");
    try event.setStyleName("Default");

    var note_regex = try compileForTest("note");
    defer note_regex.deinit();
    try testing.expectEqual(
        @as(usize, 0),
        (try find(&f.api, .note, &note_regex, false, .{ .start = 0, .end = 0 }, testing.allocator)).?.index,
    );

    var actor_regex = try compileForTest("act");
    defer actor_regex.deinit();
    try testing.expect((try find(&f.api, .actor, &actor_regex, false, .{ .start = 0, .end = 0 }, testing.allocator)) != null);

    var style_regex = try compileForTest("Def");
    defer style_regex.deinit();
    try testing.expect((try find(&f.api, .style, &style_regex, false, .{ .start = 0, .end = 0 }, testing.allocator)) != null);
}

test "replace all and count" {
    var f: cmd_test_util.Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.fillEvents(&.{ .{ 0, 100 }, .{ 100, 200 } });
    const events = f.api.subs.events();
    try events.get(0).setText("two apples");
    try events.get(1).setText("apple pie");

    var regex = try compileForTest("apple");
    defer regex.deinit();

    try testing.expectEqual(@as(usize, 2), try count(&f.api, .text, &regex, testing.allocator));
    try testing.expectEqual(@as(usize, 2), try replaceAll(&f.api, .text, &regex, "pear", testing.allocator));
    try testing.expectEqualStrings("two pears", events.get(0).text);
    try testing.expectEqualStrings("pear pie", events.get(1).text);
    // The replacement is recorded as an unsaved change.
    try testing.expect(f.api.undo.needsSave());
    // Nothing matches any more.
    try testing.expectEqual(@as(usize, 0), try count(&f.api, .text, &regex, testing.allocator));
}

test "search history drives search-repeat availability" {
    var f: cmd_test_util.Fixture = undefined;
    try f.init();
    defer f.deinit();

    const options = try Options.load(&f.api, testing.allocator);
    defer options.free(testing.allocator);
    try testing.expectEqual(@as(usize, 0), options.history.len);
    try testing.expectEqual(SearchMode.text, options.mode);
    try testing.expect(!options.case_sensitive);
    try testing.expect(!options.use_regexes);
}

test "search-repeat shows the notice in a message box" {
    var f: cmd_test_util.Fixture = undefined;
    try f.init();
    defer f.deinit();

    // The command is only enabled when a search ran before.
    var history: cfg.yaml.Value = .{ .list = .empty };
    try history.list.append(testing.allocator, try cfg.yaml.initString(testing.allocator, "foo"));
    try f.api.cfg.opt.put("search.history", history);
    try cmd.registerCore(&f.api);

    // Nothing found: the user gets the Python `show_notice` text.
    f.gui.search_repeat_found = false;
    try testing.expect(try f.api.cmd.runCmdlineSync("search-repeat --below"));
    try testing.expectEqual(@as(usize, 1), f.gui.notices.items.len);
    try testing.expectEqualStrings("Search", f.gui.notices.items[0].title);
    try testing.expectEqualStrings("No occurences found.", f.gui.notices.items[0].text);

    // A successful repeat stays silent.
    f.gui.search_repeat_found = true;
    try testing.expect(try f.api.cmd.runCmdlineSync("search-repeat --below"));
    try testing.expectEqual(@as(usize, 1), f.gui.notices.items.len);
}

test "search commands are declared like the Python ones" {
    try testing.expectEqual(@as(usize, 3), commands.len);
    try testing.expectEqualStrings("search", search.names[0]);
    try testing.expectEqualStrings("search-and-replace", search_and_replace.names[0]);
    try testing.expectEqualStrings("search-repeat", search_repeat.names[0]);
    try testing.expectEqualStrings("search-again", search_repeat.names[1]);
}
