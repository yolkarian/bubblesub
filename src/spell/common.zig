//! Shared definitions of the spell checker classes (port of
//! `spell_check/common.py`).
//!
//! Python raises `SpellCheckerError` subclasses carrying user-facing messages;
//! Zig errors carry none, so [`Error`] is the plain error set and
//! [`messageFor`] / [`Diagnostic`] reproduce `str(exception)`.
//!
//! The abstract `BaseSpellChecker` becomes the [`BaseSpellChecker`] interface:
//! a context pointer plus a vtable, exactly like `api/gui.zig`'s `Impl`.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Errors of the spell checking module (Python's `SpellCheckerError` tree).
pub const Error = error{
    /// `SpellCheckerNotFound`: no spell checker library is available.
    SpellCheckerNotFound,
    /// `DictNotFound`: the dictionary for the requested language is missing.
    DictNotFound,
};

/// `str(SpellCheckerNotFound())`.
pub const spell_checker_not_found_message =
    "no spell checker module installed (either install pyenchant or pyspellchecker)";

/// `str(DictNotFound("en"))`, with the language filled in.
pub const dict_not_found_format = "dictionary {s} not installed";

/// The Python message of `err` for the given language, written into `buffer`
/// (the module's errors are short, so a fixed buffer avoids allocation).
pub fn messageFor(err: Error, language: []const u8, buffer: []u8) []const u8 {
    var w = std.Io.Writer.fixed(buffer);
    switch (err) {
        error.SpellCheckerNotFound => w.writeAll(spell_checker_not_found_message) catch {},
        error.DictNotFound => w.print(dict_not_found_format, .{language}) catch {},
    }
    return w.buffered();
}

/// Diagnostic buffer carrying the message of the last [`Error`], following
/// the project-wide error reporting convention.
pub const Diagnostic = struct {
    buffer: [256]u8 = undefined,
    /// The message (`""` until filled in); points into `buffer`.
    text: []const u8 = "",

    /// Stores the Python message of `err` for `language`.
    pub fn set(self: *Diagnostic, err: Error, language: []const u8) void {
        var w = std.Io.Writer.fixed(&self.buffer);
        switch (err) {
            error.SpellCheckerNotFound => w.writeAll(spell_checker_not_found_message) catch {},
            error.DictNotFound => w.print(dict_not_found_format, .{language}) catch {},
        }
        self.text = w.buffered();
    }

    pub fn clear(self: *Diagnostic) void {
        self.text = "";
    }
};

/// Owned list of suggestions returned by [`BaseSpellChecker.suggest`].
pub const Suggestions = []const []u8;

/// Frees the list returned by [`BaseSpellChecker.suggest`].
pub fn freeSuggestions(gpa: Allocator, suggestions: Suggestions) void {
    for (suggestions) |suggestion| gpa.free(suggestion);
    gpa.free(suggestions);
}

/// Interface of a spell checker (Python's `BaseSpellChecker`).
///
/// Implementations embed this value; `ctx` points at the concrete checker.
pub const BaseSpellChecker = struct {
    ctx: *anyopaque,
    vtable: *const VTable,
    /// Language the checker was created for (Python's `self.language`).
    language: []const u8,

    pub const VTable = struct {
        /// Adds a word to the global (personal) dictionary.
        add: *const fn (ctx: *anyopaque, word: []const u8) void,
        /// Adds a word to the current session only.
        addToSession: *const fn (ctx: *anyopaque, word: []const u8) void,
        /// Whether the word is spelt correctly.
        check: *const fn (ctx: *anyopaque, word: []const u8) bool,
        /// Closest candidates; the caller frees them with [`freeSuggestions`].
        suggest: *const fn (ctx: *anyopaque, gpa: Allocator, word: []const u8) Allocator.Error!Suggestions,
    };

    /// `add(word)`.
    pub fn add(self: BaseSpellChecker, word: []const u8) void {
        self.vtable.add(self.ctx, word);
    }

    /// `add_to_session(word)` — the GUI's "ignore all" action.
    pub fn addToSession(self: BaseSpellChecker, word: []const u8) void {
        self.vtable.addToSession(self.ctx, word);
    }

    /// `check(word)`.
    pub fn check(self: BaseSpellChecker, word: []const u8) bool {
        return self.vtable.check(self.ctx, word);
    }

    /// `suggest(word)`; `gpa` owns the returned list.
    pub fn suggest(self: BaseSpellChecker, gpa: Allocator, word: []const u8) Allocator.Error!Suggestions {
        return self.vtable.suggest(self.ctx, gpa, word);
    }
};

const testing = std.testing;

test "error messages match python" {
    var buffer: [128]u8 = undefined;
    try testing.expectEqualStrings(
        "no spell checker module installed (either install pyenchant or pyspellchecker)",
        messageFor(error.SpellCheckerNotFound, "en", &buffer),
    );
    try testing.expectEqualStrings(
        "dictionary en not installed",
        messageFor(error.DictNotFound, "en", &buffer),
    );
    try testing.expectEqualStrings(
        "dictionary en_US not installed",
        messageFor(error.DictNotFound, "en_US", &buffer),
    );

    var diag: Diagnostic = .{};
    diag.set(error.DictNotFound, "pl_PL");
    try testing.expectEqualStrings("dictionary pl_PL not installed", diag.text);
    diag.clear();
    try testing.expectEqualStrings("", diag.text);
}
