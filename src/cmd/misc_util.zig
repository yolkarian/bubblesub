//! Helpers shared by the arithmetic commands (`set-volume`,
//! `set-playback-speed`, `video-pan`, `video-zoom`).
//!
//! The Python originals compute their new value with
//! `eval_expr(self.args.expr.format(current))`, where `current` is a
//! `fractions.Fraction` (so `str()` prints `100` for whole numbers and
//! `3/2` for fractional ones). The ports keep `f64` state (see
//! `util/expr.zig`) and reproduce the substitution with [`fractionStr`], so
//! the same user expressions keep working.

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const util = @import("util");

/// `str(Fraction)` of an `f64`: an integer when the value is whole, otherwise
/// the exact `numerator/denominator` pair (reduced).
///
/// Non-finite values have no `Fraction` equivalent; they fall back to Zig's
/// shortest round-tripping formatting.
pub fn fractionStr(gpa: Allocator, value: f64) Allocator.Error![]u8 {
    if (!std.math.isFinite(value)) return gpa.print("{d}", .{value});

    const bits: u64 = @bitCast(value);
    const negative = (bits >> 63) != 0;
    const biased_exponent: i32 = @intCast((bits >> 52) & 0x7ff);
    var mantissa: u64 = bits & 0x000f_ffff_ffff_ffff;
    var exponent: i32 = 0;
    if (biased_exponent == 0) {
        exponent = -1074;
    } else {
        mantissa |= 1 << 52;
        exponent = biased_exponent - 1075;
    }

    if (mantissa == 0) return gpa.dupe(u8, "0");

    // Reduce: the denominator is a power of two, so only twos cancel.
    while (exponent < 0 and (mantissa & 1) == 0) {
        mantissa >>= 1;
        exponent += 1;
    }

    const sign: []const u8 = if (negative) "-" else "";

    if (exponent >= 0) {
        // The value is an integer; anything wider than u128 falls back.
        const shift: u7 = @intCast(@min(exponent, 74));
        if (exponent > 74 or mantissa > (@as(u128, std.math.maxInt(u128)) >> shift)) {
            return gpa.print("{d}", .{value});
        }
        const whole: u128 = @as(u128, mantissa) << shift;
        return gpa.print("{s}{d}", .{ sign, whole });
    }

    const denom_shift: u7 = @intCast(@min(-exponent, 127));
    const denominator: u128 = @as(u128, 1) << denom_shift;
    return gpa.print("{s}{d}/{d}", .{ sign, mantissa, denominator });
}

/// `self.args.<dest>` formatted with the current value, then evaluated:
/// the port of `eval_expr(self.args.expression.format(value))`.
pub fn evalFormatted(
    ctx: *api.Context,
    dest: []const u8,
    value: f64,
) anyerror!f64 {
    const template = ctx.str(dest) orelse "";
    const formatted = try fractionStr(ctx.arena, value);
    const expression = try std.mem.replaceOwned(
        u8,
        ctx.arena,
        template,
        "{}",
        formatted,
    );
    return util.evalExpr(expression) catch |err| switch (err) {
        error.SyntaxError => ctx.fail("invalid syntax (<unknown>, line 1)", .{}),
        error.BitXorUnsupported => ctx.fail(
            "unsupported operand type(s) for ^: 'Fraction' and 'Fraction'",
            .{},
        ),
        error.DivisionByZero => ctx.fail("Fraction(1, 0)", .{}),
        error.NumberOverflow => ctx.fail("number overflow", .{}),
    };
}

const testing = std.testing;

test "fraction strings match str(Fraction)" {
    const cases = [_]struct { value: f64, expected: []const u8 }{
        .{ .value = 100.0, .expected = "100" },
        .{ .value = 0.0, .expected = "0" },
        .{ .value = -1.0, .expected = "-1" },
        .{ .value = 10.0, .expected = "10" },
        .{ .value = 1.5, .expected = "3/2" },
        .{ .value = 0.5, .expected = "1/2" },
        .{ .value = -2.5, .expected = "-5/2" },
    };
    for (cases) |case| {
        const actual = try fractionStr(testing.allocator, case.value);
        defer testing.allocator.free(actual);
        try testing.expectEqualStrings(case.expected, actual);
    }
}
