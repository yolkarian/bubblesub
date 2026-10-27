//! Boolean operation argument (port of `bubblesub/cmd/common/bool.py`).
//!
//! `BooleanOperation` is the `type=`/`choices=` pair the Python commands used
//! for `mute`, `pause` and `show-widget`: the operation is kept as the raw
//! string and interpreted only when the command applies it to the current
//! state, so `toggle` flips it.
//!
//! Python subclasses the class to narrow the accepted spellings
//! (`VisibilityMode` uses `show`/`hide`/`toggle`); here the spellings live in
//! the [`Values`] value, so a command writes
//! `BooleanOperation.withValues(text, visibility_mode)`.

const std = @import("std");

pub const BooleanOperation = struct {
    /// The operation text, `str(self.operation)` in Python.
    operation: []const u8,
    /// Accepted spellings (`YES`, `NO`, `TOGGLE` of the Python class).
    values: Values = .default,

    /// `YES`.
    pub const YES = [_][]const u8{ "1", "yes", "y", "on", "enable" };
    /// `NO`.
    pub const NO = [_][]const u8{ "0", "no", "n", "off", "disable" };
    /// `TOGGLE`.
    pub const TOGGLE = [_][]const u8{"toggle"};
    /// `YES + NO + TOGGLE`, the default `choices()` list.
    pub const ALL = YES ++ NO ++ TOGGLE;

    pub const Error = error{UnknownOperation};

    /// The spellings of one `BooleanOperation` flavour.
    pub const Values = struct {
        yes: []const []const u8,
        no: []const []const u8,
        toggle: []const []const u8,

        pub const default: Values = .{ .yes = &YES, .no = &NO, .toggle = &TOGGLE };

        /// `choices()`: every accepted spelling in `YES`, `NO`, `TOGGLE`
        /// order, written into `out` (which must hold `count()` entries).
        pub fn choices(self: Values, out: [][]const u8) []const []const u8 {
            var i: usize = 0;
            for (self.yes) |value| {
                out[i] = value;
                i += 1;
            }
            for (self.no) |value| {
                out[i] = value;
                i += 1;
            }
            for (self.toggle) |value| {
                out[i] = value;
                i += 1;
            }
            return out[0..i];
        }

        /// Number of accepted spellings (`len(choices())`).
        pub fn count(self: Values) usize {
            return self.yes.len + self.no.len + self.toggle.len;
        }

        /// Wraps `text` into an operation of this flavour.
        pub fn parse(self: Values, text: []const u8) BooleanOperation {
            return .{ .operation = text, .values = self };
        }
    };

    /// `BooleanOperation(operation)`.
    pub fn init(operation: []const u8) BooleanOperation {
        return .{ .operation = operation };
    }

    /// An operation of a custom flavour (`class VisibilityMode(BooleanOperation)`).
    pub fn withValues(operation: []const u8, values: Values) BooleanOperation {
        return .{ .operation = operation, .values = values };
    }

    /// Applies the operation to `origin` (`apply`); an unknown operation is
    /// `error.UnknownOperation` where Python raised `ValueError`.
    pub fn apply(self: BooleanOperation, origin: bool) Error!bool {
        for (self.values.yes) |value| {
            if (std.mem.eql(u8, value, self.operation)) return true;
        }
        for (self.values.no) |value| {
            if (std.mem.eql(u8, value, self.operation)) return false;
        }
        for (self.values.toggle) |value| {
            if (std.mem.eql(u8, value, self.operation)) return !origin;
        }
        return error.UnknownOperation;
    }

    /// `__eq__`: two operations are equal when their text is equal.
    pub fn eql(a: BooleanOperation, b: BooleanOperation) bool {
        return std.mem.eql(u8, a.operation, b.operation);
    }
};

const testing = std.testing;

test "values parse into the documented booleans" {
    for (BooleanOperation.YES) |value| {
        try testing.expect(try BooleanOperation.init(value).apply(false));
        try testing.expect(try BooleanOperation.init(value).apply(true));
    }
    for (BooleanOperation.NO) |value| {
        try testing.expect(!try BooleanOperation.init(value).apply(false));
        try testing.expect(!try BooleanOperation.init(value).apply(true));
    }
    try testing.expect(try BooleanOperation.init("toggle").apply(false));
    try testing.expect(!try BooleanOperation.init("toggle").apply(true));
}

test "unknown operations are rejected" {
    try testing.expectError(error.UnknownOperation, BooleanOperation.init("maybe").apply(true));
    try testing.expectError(error.UnknownOperation, BooleanOperation.init("").apply(true));
    try testing.expectError(error.UnknownOperation, BooleanOperation.init("SHOW").apply(true));
}

test "equality compares the operation text only" {
    try testing.expect(BooleanOperation.init("yes").eql(BooleanOperation.init("yes")));
    try testing.expect(!BooleanOperation.init("yes").eql(BooleanOperation.init("no")));
    // Python compares `isinstance(other, BooleanOperation) and
    // self.operation == other.operation`, so a subclass instance with the same
    // text is equal.
    const narrow: BooleanOperation.Values = .{
        .yes = &.{"show"},
        .no = &.{"hide"},
        .toggle = &.{"toggle"},
    };
    try testing.expect(BooleanOperation.withValues("toggle", narrow).eql(BooleanOperation.init("toggle")));
}

test "a narrowed flavour only accepts its own spellings" {
    const visibility: BooleanOperation.Values = .{
        .yes = &.{"show"},
        .no = &.{"hide"},
        .toggle = &.{"toggle"},
    };
    try testing.expect(try BooleanOperation.withValues("show", visibility).apply(false));
    try testing.expect(!try BooleanOperation.withValues("hide", visibility).apply(true));
    try testing.expect(try BooleanOperation.withValues("toggle", visibility).apply(false));
    try testing.expectError(error.UnknownOperation, BooleanOperation.withValues("on", visibility).apply(true));

    var buffer: [3][]const u8 = undefined;
    const choices = visibility.choices(&buffer);
    try testing.expectEqual(@as(usize, 3), choices.len);
    try testing.expectEqualStrings("show", choices[0]);
    try testing.expectEqualStrings("hide", choices[1]);
    try testing.expectEqualStrings("toggle", choices[2]);
    try testing.expectEqual(@as(usize, 3), visibility.count());
}

test "default choices list every spelling in order" {
    var buffer: [11][]const u8 = undefined;
    const choices = BooleanOperation.Values.default.choices(&buffer);
    try testing.expectEqual(BooleanOperation.ALL.len, choices.len);
    for (choices, BooleanOperation.ALL) |choice, expected| {
        try testing.expectEqualStrings(expected, choice);
    }
    // Every choice is accepted.
    for (choices) |choice| {
        _ = try BooleanOperation.init(choice).apply(false);
    }
}
