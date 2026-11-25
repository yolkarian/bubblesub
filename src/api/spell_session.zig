//! The spell checker of the spell commands (`spell-list`, `spell-add`,
//! `spell-ignore`): one per session, so the words ignored with
//! `spell-ignore` stay ignored by later checks, like within one run of the
//! spell check dialog.

const std = @import("std");
const Allocator = std.mem.Allocator;

const spell = @import("spell");

pub const SpellSession = struct {
    gpa: Allocator,
    language: ?[]u8 = null,
    checker: ?*spell.EnchantSpellChecker = null,

    pub fn deinit(self: *SpellSession) void {
        self.reset();
    }

    /// The checker for `language`, created on first use and again when the
    /// language changes (which forgets the ignored words).
    pub fn get(self: *SpellSession, language: []const u8, diag: *spell.Diagnostic) spell.Error!*spell.EnchantSpellChecker {
        if (self.checker) |checker| {
            if (std.mem.eql(u8, self.language.?, language)) return checker;
        }
        self.reset();
        const checker = try spell.createSpellChecker(self.gpa, language, diag);
        errdefer {
            checker.deinit();
            self.gpa.destroy(checker);
        }
        self.language = try self.gpa.dupe(u8, language);
        self.checker = checker;
        return checker;
    }

    fn reset(self: *SpellSession) void {
        if (self.checker) |checker| {
            checker.deinit();
            self.gpa.destroy(checker);
        }
        if (self.language) |language| self.gpa.free(language);
        self.checker = null;
        self.language = null;
    }
};
