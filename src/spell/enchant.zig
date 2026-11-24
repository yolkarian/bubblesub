//! Port of `spell_check/enchant.py`: the pyenchant based spell checker.
//!
//! python-enchant wraps libenchant-2; the port talks to the C library directly
//! through the translated `c_enchant` module.
//!
//! ```text
//! EnchantSpellChecker(language)      -> EnchantSpellChecker.init(…)
//! ```
//!
//! `enchant.Dict(language)` raises `DictNotFoundError` when the language has no
//! installed dictionary; here `enchant_broker_request_dict` returning `NULL`
//! becomes [`common.Error.DictNotFound`] (the message is recorded in the
//! optional [`common.Diagnostic`]).
//!
//! Unlike python-enchant — which keeps one module-wide `enchant.Broker` — each
//! checker owns its broker. Brokers are cheap and this keeps the object
//! self-contained; dictionaries, session words and the personal word list
//! behave the same either way.

const std = @import("std");
const Allocator = std.mem.Allocator;

const c = @import("c_enchant");

const common = @import("common.zig");

/// `enchant.errors.DictNotFoundError` → `common.Error.DictNotFound`.
/// `OutOfMemory` is the Zig-only addition every allocating constructor has.
pub const Error = common.Error || Allocator.Error;

/// Longest word copied to the stack before falling back to the raw slice.
const max_stacked_word = 4096;

/// Spell checker backed by libenchant (`enchant.Dict`).
pub const EnchantSpellChecker = struct {
    const Self = @This();

    gpa: Allocator,
    /// Owned broker (`enchant.Dict`'s module-level broker in Python).
    broker: *c.EnchantBroker,
    /// Brokered dictionary (`enchant.Dict._this`).
    dict: *c.EnchantDict,
    /// Language tag the checker was requested for (`BaseSpellChecker.language`).
    language: []u8,

    /// Requests a dictionary for `language`, like `enchant.Dict(language)`.
    ///
    /// `pwl` optionally replaces the personal word list file [`add`] writes to
    /// (`enchant.request_pwl_dict`: the dictionary carries nothing but the
    /// words of that file). Production passes `null` to use enchant's default
    /// (`$XDG_CONFIG_HOME/enchant/<lang>.dic`).
    pub fn init(
        gpa: Allocator,
        language: []const u8,
        pwl: ?[]const u8,
        diag: ?*common.Diagnostic,
    ) Error!Self {
        const language_owned = try gpa.dupe(u8, language);
        errdefer gpa.free(language_owned);

        const language_z = try gpa.dupeSentinel(u8, language, 0);
        defer gpa.free(language_z);

        const broker = c.enchant_broker_init() orelse {
            if (diag) |d| d.set(error.SpellCheckerNotFound, language);
            return error.SpellCheckerNotFound;
        };
        errdefer c.enchant_broker_free(broker);

        const dict = blk: {
            if (pwl) |path| {
                const pwl_z = try gpa.dupeSentinel(u8, path, 0);
                defer gpa.free(pwl_z);
                break :blk c.enchant_broker_request_pwl_dict(broker, pwl_z.ptr);
            }
            break :blk c.enchant_broker_request_dict(broker, language_z.ptr);
        } orelse {
            if (diag) |d| d.set(error.DictNotFound, language);
            return error.DictNotFound;
        };

        return .{
            .gpa = gpa,
            .broker = broker,
            .dict = dict,
            .language = language_owned,
        };
    }

    pub fn deinit(self: *Self) void {
        c.enchant_broker_free_dict(self.broker, self.dict);
        c.enchant_broker_free(self.broker);
        self.gpa.free(self.language);
        self.* = undefined;
    }

    /// The type-erased checker used by the rest of the program.
    pub fn checker(self: *Self) common.BaseSpellChecker {
        return .{ .ctx = self, .vtable = &vtable, .language = self.language };
    }

    /// `enchant.Dict.add`: adds the word to the personal dictionary.
    pub fn add(self: *Self, word: []const u8) void {
        var stacked: [max_stacked_word]u8 = undefined;
        c.enchant_dict_add(self.dict, wordPtr(word, &stacked), @intCast(word.len));
    }

    /// `enchant.Dict.add_to_session`: adds the word to this session only.
    pub fn addToSession(self: *Self, word: []const u8) void {
        var stacked: [max_stacked_word]u8 = undefined;
        c.enchant_dict_add_to_session(self.dict, wordPtr(word, &stacked), @intCast(word.len));
    }

    /// `enchant.Dict.check`: 0 means "spelt correctly" (negative values are
    /// errors and count as misspelt, like python-enchant's `== 0`).
    pub fn check(self: *Self, word: []const u8) bool {
        var stacked: [max_stacked_word]u8 = undefined;
        return c.enchant_dict_check(self.dict, wordPtr(word, &stacked), @intCast(word.len)) == 0;
    }

    /// `enchant.Dict.suggest`: the list is owned by `gpa`.
    pub fn suggest(self: *Self, gpa: Allocator, word: []const u8) Allocator.Error!common.Suggestions {
        var stacked: [max_stacked_word]u8 = undefined;
        var count: usize = 0;
        const raw = c.enchant_dict_suggest(self.dict, wordPtr(word, &stacked), @intCast(word.len), &count);
        if (raw == null) return &.{};

        var list: std.ArrayList([]u8) = .empty;
        errdefer {
            for (list.items) |item| gpa.free(item);
            list.deinit(gpa);
        }
        var i: usize = 0;
        while (i < count and raw[i] != null) : (i += 1) {
            try list.append(gpa, try gpa.dupe(u8, std.mem.span(raw[i])));
        }
        c.enchant_dict_free_string_list(self.dict, raw);
        return list.toOwnedSlice(gpa);
    }

    const vtable: common.BaseSpellChecker.VTable = .{
        .add = vtableAdd,
        .addToSession = vtableAddToSession,
        .check = vtableCheck,
        .suggest = vtableSuggest,
    };

    fn vtableAdd(ctx: *anyopaque, word: []const u8) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.add(word);
    }

    fn vtableAddToSession(ctx: *anyopaque, word: []const u8) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.addToSession(word);
    }

    fn vtableCheck(ctx: *anyopaque, word: []const u8) bool {
        const self: *Self = @ptrCast(@alignCast(ctx));
        return self.check(word);
    }

    fn vtableSuggest(ctx: *anyopaque, gpa: Allocator, word: []const u8) Allocator.Error!common.Suggestions {
        const self: *Self = @ptrCast(@alignCast(ctx));
        return self.suggest(gpa, word);
    }

    /// A NUL terminated copy of `word` (enchant providers receive a length,
    /// but some of them still `strlen`). Words longer than the stack buffer
    /// are passed as-is.
    fn wordPtr(word: []const u8, stacked: *[max_stacked_word]u8) [*:0]const u8 {
        if (word.len >= stacked.len) return @ptrCast(word.ptr);
        @memcpy(stacked[0..word.len], word);
        stacked[word.len] = 0;
        return stacked[0..word.len :0].ptr;
    }
};

const testing = std.testing;

/// Whether the container has the hunspell `en_US` dictionary the tests use.
fn hasEnglishDictionary(gpa: Allocator) bool {
    var diag: common.Diagnostic = .{};
    var checker = EnchantSpellChecker.init(gpa, "en_US", null, &diag) catch return false;
    checker.deinit();
    return true;
}

test "enchant checker spells english words" {
    if (!hasEnglishDictionary(testing.allocator)) return error.SkipZigTest;

    var checker = try EnchantSpellChecker.init(testing.allocator, "en_US", null, null);
    defer checker.deinit();
    try testing.expectEqualStrings("en_US", checker.language);

    try testing.expect(checker.check("hello"));
    try testing.expect(checker.check("world"));
    try testing.expect(checker.check("subtitle"));
    try testing.expect(!checker.check("helo"));
    try testing.expect(!checker.check("zzqqxx"));
    try testing.expect(!checker.check("subtitlez"));
}

test "enchant checker suggests corrections" {
    if (!hasEnglishDictionary(testing.allocator)) return error.SkipZigTest;

    var checker = try EnchantSpellChecker.init(testing.allocator, "en_US", null, null);
    defer checker.deinit();

    const suggestions = try checker.suggest(testing.allocator, "helo");
    defer common.freeSuggestions(testing.allocator, suggestions);
    try testing.expect(suggestions.len > 0);
    var found_hello = false;
    for (suggestions) |suggestion| {
        if (std.mem.eql(u8, suggestion, "hello")) found_hello = true;
    }
    try testing.expect(found_hello);

    // `enchant_dict_suggest` answers for correctly spelt words too (the
    // hunspell provider returns near neighbours), which is what
    // python-enchant's `Dict.suggest` forwards unchanged.
    const again = try checker.suggest(testing.allocator, "hello");
    defer common.freeSuggestions(testing.allocator, again);
    try testing.expect(again.len > 0);
}

test "enchant checker session words are forgotten, added words persist" {
    if (!hasEnglishDictionary(testing.allocator)) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &buffer);
    const dir = try testing.allocator.dupe(u8, buffer[0..len]);
    defer testing.allocator.free(dir);
    const pwl_path = try std.fs.path.join(testing.allocator, &.{ dir, "en_US.dic" });
    defer testing.allocator.free(pwl_path);

    {
        var checker = try EnchantSpellChecker.init(testing.allocator, "en_US", pwl_path, null);
        defer checker.deinit();

        try testing.expect(!checker.check("bubblesubby"));

        // `add_to_session` is forgotten when the session ends.
        checker.addToSession("bubblesubby");
        try testing.expect(checker.check("bubblesubby"));

        // `add` writes the personal word list.
        try testing.expect(!checker.check("subzig"));
        checker.add("subzig");
        try testing.expect(checker.check("subzig"));
    }

    // The persisted word list is picked up by a fresh session.
    {
        var checker = try EnchantSpellChecker.init(testing.allocator, "en_US", pwl_path, null);
        defer checker.deinit();
        try testing.expect(checker.check("subzig"));
        try testing.expect(!checker.check("bubblesubby"));
    }
}

test "unknown dictionary reports dict-not-found with the python message" {
    var diag: common.Diagnostic = .{};
    try testing.expectError(
        error.DictNotFound,
        EnchantSpellChecker.init(testing.allocator, "xx_ZZ", null, &diag),
    );
    try testing.expectEqualStrings("dictionary xx_ZZ not installed", diag.text);
}

test "checker interface forwards to the implementation" {
    if (!hasEnglishDictionary(testing.allocator)) return error.SkipZigTest;

    var impl = try EnchantSpellChecker.init(testing.allocator, "en_US", null, null);
    defer impl.deinit();
    const checker = impl.checker();
    try testing.expectEqualStrings("en_US", checker.language);
    try testing.expect(checker.check("hello"));
    try testing.expect(!checker.check("helo"));

    const suggestions = try checker.suggest(testing.allocator, "helo");
    defer common.freeSuggestions(testing.allocator, suggestions);
    try testing.expect(suggestions.len > 0);
}
