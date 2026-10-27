//! Small arithmetic expression evaluator (port of `bubblesub/util.py:eval_expr`).
//!
//! Python parses the expression with `ast.parse(mode="eval")` and evaluates
//! it with `Fraction` arithmetic, so `1/3` is exactly one third and `2 ** -1`
//! is exactly one half. Zig has no bignum rationals, therefore the result is
//! an `f64`: the division is performed in floating point and
//! `2 ** -1 == 0.5`. Results that fit into 53 bits of mantissa (which is
//! everything the program uses it for, e.g. playback speeds) are exact.
//!
//! Supported grammar (identical to the Python subset, minus the Python
//! literal forms that are irrelevant here):
//!
//! ```
//! expr    = term { ("+" | "-") term }
//! term    = factor { ("*" | "/") factor }
//! factor  = unary { "**" unary }          // right associative
//! unary   = "-" unary | "+" unary | atom
//! atom    = number | "(" expr ")"
//! number  = int | float                   // 12, 1_000, 0x1f, 1.5, .5, 1e3
//! ```
//!
//! Differences from Python, all documented on purpose:
//!
//! * unary `+` is accepted (Python evaluates it, too, even though the
//!   original code forgot to register `ast.UAdd`; that made `1++2` raise
//!   `KeyError`, so accepting it is a strict improvement);
//! * `^` (`ast.BitXor`) is a parse error here: on `Fraction` operands Python
//!   raises `TypeError: unsupported operand type(s) for ^`;
//! * names, calls, comparisons, strings and every other Python construct are
//!   rejected;
//! * division by zero is a plain error instead of `ZeroDivisionError`.
//!
//! The input is **not** whitespace trimmed on the left: Python rejects a
//! leading indentation (`" 2 * 3"` → `IndentationError`), so the parser
//! rejects it, too.

const std = @import("std");

pub const EvalError = error{
    /// Syntax error: trailing garbage, unbalanced parentheses, missing operand.
    SyntaxError,
    /// `^` — Python raises `TypeError` on Fraction operands.
    BitXorUnsupported,
    /// Division (or modulo) by zero.
    DivisionByZero,
    /// A numeric literal does not fit into an f64.
    NumberOverflow,
};

/// Evaluates a simple arithmetic expression.
pub fn evalExpr(text: []const u8) EvalError!f64 {
    var p: Parser = .{ .text = text };
    // Python's tokenizer raises IndentationError for a leading indent.
    if (text.len > 0 and (text[0] == ' ' or text[0] == '\t')) return error.SyntaxError;
    p.skipSpace();
    if (p.pos == text.len) return error.SyntaxError;
    const value = try p.parseExpr();
    p.skipTrailing();
    if (p.pos != p.text.len) {
        if (p.text[p.pos] == '^') return error.BitXorUnsupported;
        return error.SyntaxError;
    }
    return value;
}

const Parser = struct {
    text: []const u8,
    pos: usize = 0,

    fn skipSpace(self: *Parser) void {
        while (self.pos < self.text.len) : (self.pos += 1) {
            const c = self.text[self.pos];
            // Python allows spaces, tabs and form feeds between tokens.
            if (c != ' ' and c != '\t' and c != 0x0c) break;
        }
    }

    /// Trailing whitespace, line breaks and comments are accepted after a
    /// complete expression (`ast.parse` tokenizes them away).
    fn skipTrailing(self: *Parser) void {
        while (self.pos < self.text.len) {
            const c = self.text[self.pos];
            if (c == ' ' or c == '\t' or c == 0x0c or c == '\r' or c == '\n') {
                self.pos += 1;
            } else if (c == '#') {
                while (self.pos < self.text.len and self.text[self.pos] != '\n') self.pos += 1;
            } else break;
        }
    }

    fn peek(self: *Parser) ?u8 {
        self.skipSpace();
        if (self.pos >= self.text.len) return null;
        return self.text[self.pos];
    }

    fn parseExpr(self: *Parser) EvalError!f64 {
        var lhs = try self.parseTerm();
        while (self.peek()) |c| {
            switch (c) {
                '+' => {
                    self.pos += 1;
                    lhs += try self.parseTerm();
                },
                '-' => {
                    self.pos += 1;
                    lhs -= try self.parseTerm();
                },
                else => break,
            }
        }
        return lhs;
    }

    fn parseTerm(self: *Parser) EvalError!f64 {
        var lhs = try self.parseUnary();
        while (self.peek()) |c| {
            switch (c) {
                '*' => {
                    if (self.text[self.pos..].len >= 2 and self.text[self.pos + 1] == '*')
                        break; // `**` belongs to parsePower
                    self.pos += 1;
                    lhs *= try self.parseUnary();
                },
                '/' => {
                    self.pos += 1;
                    const rhs = try self.parseUnary();
                    if (rhs == 0) return error.DivisionByZero;
                    lhs /= rhs;
                },
                '^' => return error.BitXorUnsupported,
                else => break,
            }
        }
        return lhs;
    }

    /// `factor: ('+'|'-') factor | power` — unary minus binds *less* tightly
    /// than `**`, so `-2**2` is `-4`, while `2**-1` is `0.5`.
    fn parseUnary(self: *Parser) EvalError!f64 {
        switch (self.peek() orelse return error.SyntaxError) {
            '-' => {
                self.pos += 1;
                return -(try self.parseUnary());
            },
            '+' => {
                self.pos += 1;
                return try self.parseUnary();
            },
            else => return self.parsePower(),
        }
    }

    /// `power: atom ['**' factor]` — right associative.
    fn parsePower(self: *Parser) EvalError!f64 {
        const base = try self.parseAtom();
        self.skipSpace();
        if (self.pos + 1 < self.text.len and self.text[self.pos] == '*' and self.text[self.pos + 1] == '*') {
            self.pos += 2;
            const exponent = try self.parseUnary();
            return std.math.pow(f64, base, exponent);
        }
        return base;
    }

    fn parseAtom(self: *Parser) EvalError!f64 {
        const c = self.peek() orelse return error.SyntaxError;
        if (c == '(') {
            self.pos += 1;
            const value = try self.parseExpr();
            if ((self.peek() orelse return error.SyntaxError) != ')') return error.SyntaxError;
            self.pos += 1;
            return value;
        }
        if (c == ')') return error.SyntaxError;
        return self.parseNumber();
    }

    fn parseNumber(self: *Parser) EvalError!f64 {
        const start = self.pos;
        var seen_digit = false;
        var seen_dot = false;
        var seen_exp = false;

        // Hexadecimal integer literal (`0x1f`, `0X1_F`).
        if (self.text.len - self.pos >= 2 and self.text[self.pos] == '0' and
            (self.text[self.pos + 1] == 'x' or self.text[self.pos + 1] == 'X'))
        {
            self.pos += 2;
            var value: f64 = 0;
            var any = false;
            while (self.pos < self.text.len) : (self.pos += 1) {
                const ch = self.text[self.pos];
                if (ch == '_') continue;
                const digit = std.fmt.charToDigit(ch, 16) catch break;
                value = value * 16 + @as(f64, @floatFromInt(digit));
                any = true;
            }
            if (!any) return error.SyntaxError;
            return value;
        }

        while (self.pos < self.text.len) {
            const ch = self.text[self.pos];
            if (ch == '_') {
                self.pos += 1;
                continue;
            }
            if (ch >= '0' and ch <= '9') {
                seen_digit = true;
                self.pos += 1;
                continue;
            }
            if (ch == '.' and !seen_dot and !seen_exp) {
                seen_dot = true;
                self.pos += 1;
                continue;
            }
            if ((ch == 'e' or ch == 'E') and seen_digit and !seen_exp) {
                // Only consume the exponent when digits (possibly signed)
                // follow; otherwise it is left for the caller to reject.
                var look = self.pos + 1;
                if (look < self.text.len and (self.text[look] == '+' or self.text[look] == '-')) look += 1;
                if (look < self.text.len and self.text[look] >= '0' and self.text[look] <= '9') {
                    seen_exp = true;
                    self.pos = look;
                    continue;
                }
                break;
            }
            break;
        }

        if (!seen_digit) return error.SyntaxError;
        var buffer: [max_number_len]u8 = undefined;
        const literal = stripUnderscores(self.text[start..self.pos], &buffer) orelse
            return error.NumberOverflow;
        return std.fmt.parseFloat(f64, literal) catch error.NumberOverflow;
    }
};

/// Stack buffer for the literal without `_` separators; longer literals are
/// rejected (the program only formats playback speeds).
const max_number_len = 128;

fn stripUnderscores(literal: []const u8, buffer: *[max_number_len]u8) ?[]const u8 {
    if (std.mem.findScalar(u8, literal, '_') == null) return literal;
    if (literal.len > max_number_len) return null;
    var n: usize = 0;
    for (literal) |c| {
        if (c == '_') continue;
        buffer[n] = c;
        n += 1;
    }
    return buffer[0..n];
}

const testing = std.testing;

fn expectValue(expected: f64, expr: []const u8) !void {
    const actual = try evalExpr(expr);
    if (std.math.isNan(expected)) {
        try testing.expect(std.math.isNan(actual));
    } else {
        try testing.expectEqual(expected, actual);
    }
}

test "evalExpr evaluates the operations Python supports" {
    try expectValue(3, "1+2");
    try expectValue(3, "1.5*2");
    try expectValue(1.0 / 3.0, "1/3");
    try expectValue(8, "2**3");
    try expectValue(0.5, "2**-1");
    try expectValue(std.math.sqrt(2.0), "2**0.5");
    try expectValue(-3, "-1-2");
    try expectValue(9, "(1+2)*3");
    try expectValue(2.5, "10/4");
    const point_one: f64 = 0.1;
    const point_two: f64 = 0.2;
    try expectValue(point_one + point_two, "0.1+0.2");
    try expectValue(0.25, "2**-2");
    try expectValue(2.0, "4**0.5");
    try expectValue(3, "--3");
    try expectValue(3, "- -3");
    try expectValue(7, "1+2*3");
    try expectValue(512, "2**3**2");
    try expectValue(1000, "1e3");
    try expectValue(0.001, "1E-3");
    try expectValue(0.5, ".5");
    try expectValue(5, "5.");
    try expectValue(16, "0x10");
    try expectValue(1000, "1_000");
    try expectValue(1, "(1)");
    try expectValue(3, "((1+2))");
    try expectValue(-4, "-2**2");
    try expectValue(0.6, "1 + 2 * (3 - 4) / 5");
    try expectValue(6, "2 * 3");
    // Python's `eval_expr` forgot to register `ast.UAdd` (KeyError); we accept it.
    try expectValue(3, "1++2");
    try expectValue(24, "2 * (3 + 9)");
}

test "evalExpr rejects bitwise xor like Python does" {
    // Python: TypeError: unsupported operand type(s) for ^: 'Fraction' and 'Fraction'
    try testing.expectError(error.BitXorUnsupported, evalExpr("1^2"));
    try testing.expectError(error.BitXorUnsupported, evalExpr("(1+2)^3"));
}

test "evalExpr rejects malformed expressions" {
    const bad = [_][]const u8{
        "1 +",     "",
        "1 2",     "3 **",
        "*3",      "abc",
        "(1+2",    "1+2)",
        ")",       "()",
        "1..2",    "0x",
        "1e",
        // Leading indentation makes Python's tokenizer raise IndentationError.
             " 2 * 3",
        "\t2 * 3",
    };
    for (bad) |expr| {
        const result = evalExpr(expr);
        try testing.expectError(error.SyntaxError, result);
    }
}

test "evalExpr reports division by zero" {
    try testing.expectError(error.DivisionByZero, evalExpr("2/0"));
    try testing.expectError(error.DivisionByZero, evalExpr("1.0/0"));
    try testing.expectError(error.DivisionByZero, evalExpr("1/(1-1)"));
}
