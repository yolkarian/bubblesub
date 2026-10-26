//! Iterative radix-2 FFT.
//!
//! The Python code used `numpy.fft` (or `pyfftw`) on fixed `2 << 10`-sample
//! windows; this is a plain in-place Cooley-Tukey implementation with the same
//! results (up to floating point rounding), plus the small helpers the
//! spectrogram needs.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{
    /// The transform length must be a power of two.
    NotPowerOfTwo,
    /// A power-of-two length was requested that does not fit `usize`.
    LengthOverflow,
};

/// A complex sample; identical layout to `numpy.complex64` after narrowing.
pub const Complex = struct {
    re: f64 = 0,
    im: f64 = 0,

    pub fn init(re: f64, im: f64) Complex {
        return .{ .re = re, .im = im };
    }

    pub fn add(a: Complex, b: Complex) Complex {
        return .{ .re = a.re + b.re, .im = a.im + b.im };
    }

    pub fn sub(a: Complex, b: Complex) Complex {
        return .{ .re = a.re - b.re, .im = a.im - b.im };
    }

    /// `(a.re + i·a.im) * (b.re + i·b.im)`.
    pub fn mul(a: Complex, b: Complex) Complex {
        return .{
            .re = a.re * b.re - a.im * b.im,
            .im = a.re * b.im + a.im * b.re,
        };
    }

    /// `sqrt(re² + im²)` — `abs()` of a complex number.
    pub fn magnitude(self: Complex) f64 {
        return @sqrt(self.re * self.re + self.im * self.im);
    }

    /// `re² + im²`, the squared magnitude.
    pub fn magnitudeSquared(self: Complex) f64 {
        return self.re * self.re + self.im * self.im;
    }
};

/// Number of frequency bins `numpy.fft.rfft` produces for `n` input samples.
pub fn binCount(n: usize) usize {
    std.debug.assert(n > 0);
    return n / 2 + 1;
}

fn isPowerOfTwo(n: usize) bool {
    return n != 0 and (n & (n - 1)) == 0;
}

/// In-place iterative radix-2 (decimation in time) complex FFT.
///
/// `buffer.len` must be a power of two. The sign convention matches
/// `numpy.fft.fft` (forward transform, `e^{-2πi k n / N}`); `inverse` runs the
/// unscaled reverse transform, exactly like `numpy.fft.ifft` before its `1/N`
/// factors.
pub fn transform(buffer: []Complex, comptime forward: bool) Error!void {
    const n = buffer.len;
    if (!isPowerOfTwo(n)) return error.NotPowerOfTwo;

    // Bit-reversal permutation.
    var j: usize = 0;
    for (1..n) |i| {
        var bit = n >> 1;
        while (j & bit != 0) : (bit >>= 1) j &= ~bit;
        j |= bit;
        if (i < j) std.mem.swap(Complex, &buffer[i], &buffer[j]);
    }

    const sign: f64 = if (forward) -1.0 else 1.0;

    // Butterfly passes; the twiddle factors are recomputed per stage instead
    // of being tabulated, which keeps the function allocation-free.
    var len: usize = 2;
    while (len <= n) : (len <<= 1) {
        const half = len / 2;
        const base_angle = sign * 2.0 * std.math.pi / @as(f64, @floatFromInt(len));
        for (0..half) |k| {
            const angle = base_angle * @as(f64, @floatFromInt(k));
            const w = Complex.init(@cos(angle), @sin(angle));
            var i: usize = k;
            while (i < n) : (i += len) {
                const even = buffer[i];
                const odd = buffer[i + half].mul(w);
                buffer[i] = even.add(odd);
                buffer[i + half] = even.sub(odd);
            }
        }
    }
}

/// Forward complex FFT (`numpy.fft.fft`), allocating the result.
pub fn fft(gpa: Allocator, input: []const Complex) (Error || Allocator.Error)![]Complex {
    const out = try gpa.dupe(Complex, input);
    errdefer gpa.free(out);
    if (out.len != 0) try transform(out, true);
    return out;
}

/// Forward FFT of real samples, producing `n / 2 + 1` bins — the same output
/// as `numpy.fft.rfft`, which the spectrogram code consumed.
///
/// `scratch` must hold at least the number of complex samples of `input`
/// (`>= input.len`, rounded up to a power of two by the caller if desired) and
/// is clobbered.
pub fn rfft(input: []const f64, out: []Complex, scratch: []Complex) Error!void {
    const n = input.len;
    if (!isPowerOfTwo(n)) return error.NotPowerOfTwo;
    if (out.len < binCount(n)) return error.LengthOverflow;
    if (scratch.len < n) return error.LengthOverflow;
    for (scratch[0..n], input) |*dst, sample| dst.* = .{ .re = sample, .im = 0 };
    try transform(scratch[0..n], true);
    @memcpy(out[0..binCount(n)], scratch[0..binCount(n)]);
}

/// `numpy.linspace(start, stop, count)` — the x-coordinate generator the audio
/// preview uses to map pixels to PTS. `count == 1` yields `start`, like numpy.
pub fn linspace(gpa: Allocator, start: f64, stop: f64, count: usize) Allocator.Error![]f64 {
    const out = try gpa.alloc(f64, count);
    if (count == 0) return out;
    if (count == 1) {
        out[0] = start;
        return out;
    }
    const step = (stop - start) / @as(f64, @floatFromInt(count - 1));
    for (out, 0..) |*slot, i| {
        slot.* = start + step * @as(f64, @floatFromInt(i));
    }
    // numpy pins the endpoints exactly, avoiding accumulated drift.
    out[0] = start;
    out[count - 1] = stop;
    return out;
}

/// `numpy.round(x)` for one value — numpy rounds halves to the nearest *even*
/// integer, unlike Zig's `@round` (which rounds halves away from zero) and
/// unlike Python's `round` only for negative halves (which agree here).
pub fn roundHalfEven(x: f64) f64 {
    const base = @floor(x);
    const fraction = x - base;
    if (fraction < 0.5) return base;
    if (fraction > 0.5) return base + 1.0;
    // Exact tie: pick whichever neighbour is even.
    return if (@mod(base, 2.0) == 0) base else base + 1.0;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

/// Naive O(n²) DFT, used as the reference implementation in the tests.
fn naiveDft(gpa: Allocator, input: []const Complex) ![]Complex {
    const n = input.len;
    const out = try gpa.alloc(Complex, n);
    errdefer gpa.free(out);
    for (out, 0..) |*slot, k| {
        var acc = Complex{};
        for (input, 0..) |sample, t| {
            const angle = -2.0 * std.math.pi * @as(f64, @floatFromInt(k)) *
                @as(f64, @floatFromInt(t)) / @as(f64, @floatFromInt(n));
            acc = acc.add(sample.mul(.{ .re = @cos(angle), .im = @sin(angle) }));
        }
        slot.* = acc;
    }
    return out;
}

fn expectComplexClose(expected: Complex, actual: Complex, tolerance: f64) !void {
    try std.testing.expectApproxEqAbs(expected.re, actual.re, tolerance);
    try std.testing.expectApproxEqAbs(expected.im, actual.im, tolerance);
}

test "complex fft matches the naive dft" {
    const gpa = std.testing.allocator;

    const cases = [_][]const Complex{
        &.{},
        &.{.{ .re = 1 }},
        &.{ .{ .re = 1 }, .{ .re = 2 } },
        &.{ .{ .re = 1, .im = -1 }, .{ .re = 2, .im = 0.5 }, .{ .re = -3 }, .{ .re = 0.25, .im = 4 } },
        &.{
            .{ .re = 0.5 }, .{ .re = -1.5 },   .{ .re = 2.25 },       .{ .re = 0 },
            .{ .re = 3 },   .{ .re = -0.125 }, .{ .re = 1, .im = 1 }, .{ .re = -1, .im = -1 },
        },
    };

    for (cases) |input| {
        const expected = try naiveDft(gpa, input);
        defer gpa.free(expected);
        const actual = try fft(gpa, input);
        defer gpa.free(actual);
        try std.testing.expectEqual(input.len, actual.len);
        for (expected, actual) |e, a| try expectComplexClose(e, a, 1e-9);
    }
}

test "complex fft transforms a bin-centred impulse" {
    const gpa = std.testing.allocator;
    const n = 16;
    var input: [n]Complex = @splat(.{});
    input[3] = .{ .re = 1 };
    const actual = try fft(gpa, &input);
    defer gpa.free(actual);
    for (actual, 0..) |value, k| {
        const angle = -2.0 * std.math.pi * 3.0 * @as(f64, @floatFromInt(k)) /
            @as(f64, @floatFromInt(n));
        try expectComplexClose(.{ .re = @cos(angle), .im = @sin(angle) }, value, 1e-9);
    }
}

test "inverse fft round trips" {
    var buffer: [8]Complex = .{
        .{ .re = 1 }, .{ .re = 2, .im = -1 }, .{ .re = 3 }, .{ .re = 4, .im = 2 },
        .{ .re = 5 }, .{ .re = 6 },           .{ .re = 7 }, .{ .re = 8 },
    };
    const original = buffer;
    try transform(&buffer, true);
    try transform(&buffer, false);
    // The unscaled inverse transform (like `numpy.fft.ifft` before its `1/N`)
    // brings the values back multiplied by N.
    for (buffer, original) |value, expected| {
        try expectComplexClose(.{ .re = expected.re * 8.0, .im = expected.im * 8.0 }, value, 1e-9);
    }
}

test "rfft of a real sine peaks in the matching bin" {
    const gpa = std.testing.allocator;
    const n = 256;
    const bin: usize = 8;
    var input: [n]f64 = undefined;
    for (&input, 0..) |*slot, i| {
        slot.* = @sin(2.0 * std.math.pi * @as(f64, @floatFromInt(bin)) *
            @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n)));
    }

    var out: [binCount(n)]Complex = undefined;
    var scratch: [n]Complex = undefined;
    try rfft(&input, &out, &scratch);

    // Every bin except the sine's own must be (almost) zero; a real sine shows
    // up in bins `bin` and `n - bin`, and the second one is folded away.
    var max_bin: usize = 0;
    for (out, 0..) |value, k| {
        if (value.magnitude() > out[max_bin].magnitude()) max_bin = k;
    }
    try std.testing.expectEqual(bin, max_bin);
    try std.testing.expectApproxEqAbs(@as(f64, n) / 2.0, out[bin].magnitude(), 1e-6);

    // The result matches the corresponding part of a full DFT.
    var full: [n]Complex = undefined;
    for (&full, input) |*dst, sample| dst.* = .{ .re = sample };
    try transform(&full, true);
    for (out, full[0..out.len]) |r, f| try expectComplexClose(f, r, 1e-9);
    _ = gpa;
}

test "rfft rejects non power-of-two lengths" {
    var input: [3]f64 = .{ 1, 2, 3 };
    var out: [2]Complex = undefined;
    var scratch: [3]Complex = undefined;
    try std.testing.expectError(error.NotPowerOfTwo, rfft(&input, &out, &scratch));
}

test "linspace matches numpy" {
    const gpa = std.testing.allocator;

    const a = try linspace(gpa, 10, 20, 1);
    defer gpa.free(a);
    try std.testing.expectEqualSlices(f64, &.{10}, a);

    const b = try linspace(gpa, 0, 10, 5);
    defer gpa.free(b);
    try std.testing.expectEqualSlices(f64, &.{ 0, 2.5, 5, 7.5, 10 }, b);

    const c = try linspace(gpa, -3, 3, 4);
    defer gpa.free(c);
    try std.testing.expectEqualSlices(f64, &.{ -3, -1, 1, 3 }, c);

    const d = try linspace(gpa, 1, 2, 0);
    defer gpa.free(d);
    try std.testing.expectEqual(@as(usize, 0), d.len);
}

test "round half to even" {
    try std.testing.expectEqual(@as(f64, 2), roundHalfEven(2.5));
    try std.testing.expectEqual(@as(f64, 4), roundHalfEven(3.5));
    try std.testing.expectEqual(@as(f64, -2), roundHalfEven(-2.5));
    try std.testing.expectEqual(@as(f64, 1), roundHalfEven(1.4));
    try std.testing.expectEqual(@as(f64, 2), roundHalfEven(1.6));
}
