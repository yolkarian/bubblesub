//! `option-get` / `option-set`: the options of `config.yaml` (`cfg.opt`)
//! for scripts. A value is parsed as the type the option already has, so a
//! script cannot turn a number into a string by accident; options that hold
//! lists or maps take JSON.

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const cfg = @import("cfg");

const Value = cfg.yaml.Value;

/// `option-get [PATH]`.
pub const option_get: api.Command = .{
    .names = &.{"option-get"},
    .category = .app,
    .kind = .query,
    .help_text = "Shows the value of an option, or of all of them.",
    .args = &.{
        .{ .dest = "path", .metavar = "path", .optional_positional = true, .help = "dotted option name, such as subs.default_duration (default: every option)" },
    },
    .examples = &.{
        .{ .cmdline = "option-get subs.default_duration", .help = "the duration of new lines in milliseconds" },
    },
    .run = runGet,
};

fn runGet(ctx: *api.Context) anyerror!void {
    const path = ctx.str("path") orelse "";
    const value: *Value = if (path.len == 0) &ctx.api.cfg.opt.storage else ctx.api.cfg.opt.lookup(path) orelse
        return ctx.fail("there is no option {s}", .{path});
    const js = try ctx.out();
    try js.objectField("path");
    try js.write(path);
    try js.objectField("value");
    try writeValue(js, value.*);
}

fn writeValue(js: *std.json.Stringify, value: Value) std.Io.Writer.Error!void {
    switch (value) {
        .null => try js.write(null),
        .boolean => |b| try js.write(b),
        .integer => |i| try js.write(i),
        .float => |f| try js.write(f),
        .string, .binary => |s| try js.write(s),
        .list => |list| {
            try js.beginArray();
            for (list.items) |item| try writeValue(js, item);
            try js.endArray();
        },
        .map => |map| {
            try js.beginObject();
            var it = map.iterator();
            while (it.next()) |entry| {
                try js.objectField(entry.key_ptr.*);
                try writeValue(js, entry.value_ptr.*);
            }
            try js.endObject();
        },
    }
}

/// `option-set PATH VALUE`.
pub const option_set: api.Command = .{
    .names = &.{"option-set"},
    .category = .app,
    .kind = .state,
    .help_text = "Changes an option for this session.",
    .help_text_extra = "The value is read as the type the option has: yes/no for switches, numbers, text, " ++
        "or JSON for lists and maps. The GUI writes its options back to config.yaml when it closes; a " ++
        "headless session never writes the configuration.",
    .args = &.{
        .{ .dest = "path", .metavar = "path", .help = "dotted option name, such as subs.default_duration" },
        .{ .dest = "value", .metavar = "value", .help = "the new value" },
    },
    .examples = &.{
        .{ .cmdline = "option-set subs.default_duration 1500", .help = "new lines last 1.5 seconds" },
    },
    .run = runSet,
};

fn runSet(ctx: *api.Context) anyerror!void {
    const path = ctx.str("path") orelse "";
    const text = ctx.str("value") orelse "";
    const opt = &ctx.api.cfg.opt;
    const current = opt.lookup(path) orelse return ctx.fail("there is no option {s}; option-get lists them", .{path});
    var value = parseAs(ctx.api.gpa, current.*, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidValue => return ctx.fail("{s} takes {s}, not '{s}'", .{ path, describe(current.*), text }),
    };
    errdefer value.deinit(ctx.api.gpa);
    try opt.put(path, value);
}

fn describe(value: Value) []const u8 {
    return switch (value) {
        .boolean => "yes or no",
        .integer => "a whole number",
        .float => "a number",
        .string, .binary, .null => "text",
        .list => "a JSON array",
        .map => "a JSON object",
    };
}

const ParseError = error{ InvalidValue, OutOfMemory };

/// `text` read as the kind of `like`; owned by `gpa`.
fn parseAs(gpa: Allocator, like: Value, text: []const u8) ParseError!Value {
    switch (like) {
        .boolean => {
            const yes = [_][]const u8{ "yes", "true", "on", "1" };
            const no = [_][]const u8{ "no", "false", "off", "0" };
            for (yes) |word| if (std.ascii.eqlIgnoreCase(text, word)) return .{ .boolean = true };
            for (no) |word| if (std.ascii.eqlIgnoreCase(text, word)) return .{ .boolean = false };
            return error.InvalidValue;
        },
        .integer => return .{ .integer = std.fmt.parseInt(i64, text, 10) catch return error.InvalidValue },
        .float => return .{ .float = std.fmt.parseFloat(f64, text) catch return error.InvalidValue },
        .string, .binary, .null => return cfg.yaml.initString(gpa, text),
        .list, .map => {
            var arena_state = std.heap.ArenaAllocator.init(gpa);
            defer arena_state.deinit();
            const json = std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), text, .{}) catch
                return error.InvalidValue;
            if ((like == .list) != (json == .array)) return error.InvalidValue;
            return fromJson(gpa, json);
        },
    }
}

fn fromJson(gpa: Allocator, json: std.json.Value) ParseError!Value {
    return switch (json) {
        .null => .null,
        .bool => |b| .{ .boolean = b },
        .integer => |i| .{ .integer = i },
        .float => |f| .{ .float = f },
        .number_string, .string => |s| try cfg.yaml.initString(gpa, s),
        .array => |array| blk: {
            var owner: Value = .{ .list = .empty };
            errdefer owner.deinit(gpa);
            const list = &owner.list;
            for (array.items) |item| {
                var element = try fromJson(gpa, item);
                errdefer element.deinit(gpa);
                try list.append(gpa, element);
            }
            break :blk owner;
        },
        .object => |object| blk: {
            var owner: Value = .{ .map = .empty };
            errdefer owner.deinit(gpa);
            const map = &owner.map;
            var it = object.iterator();
            while (it.next()) |entry| {
                const key = try gpa.dupe(u8, entry.key_ptr.*);
                errdefer gpa.free(key);
                var element = try fromJson(gpa, entry.value_ptr.*);
                errdefer element.deinit(gpa);
                try map.put(gpa, key, element);
            }
            break :blk owner;
        },
    };
}

/// Every command of the module.
pub const commands = [_]*const api.Command{ &option_get, &option_set };

test parseAs {
    const gpa = std.testing.allocator;
    try std.testing.expectEqual(Value{ .boolean = false }, try parseAs(gpa, .{ .boolean = true }, "No"));
    try std.testing.expectEqual(Value{ .integer = 1500 }, try parseAs(gpa, .{ .integer = 0 }, "1500"));
    try std.testing.expectError(error.InvalidValue, parseAs(gpa, .{ .integer = 0 }, "1.5s"));
    var list = try parseAs(gpa, .{ .list = .empty }, "[\"error\",\"info\"]");
    defer list.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 2), list.list.items.len);
    try std.testing.expectError(error.InvalidValue, parseAs(gpa, .{ .list = .empty }, "{}"));
}
