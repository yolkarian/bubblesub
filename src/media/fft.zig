//! Real-input FFT of the spectrogram windows, computed by the `num` package's
//! `num.fft.fft` — the Zig replacement for the FFTW3 single-precision plans
//! `pyfftw` drove in the Python program (`bubblesub/ui/audio/audio_preview.py`,
//! `SpectrumWorker`).
//!
//! The Python worker kept one FFTW plan for the whole session:
//!
//! ```python
//! self._input = pyfftw.empty_aligned(2 << DERIVATION_SIZE, dtype=np.float32)
//! self._output = pyfftw.empty_aligned((1 << DERIVATION_SIZE) + 1, dtype=np.complex64)
//! self._fftw = pyfftw.FFTW(self._input, self._output, flags=("FFTW_MEASURE",))
//! ```
//!
//! [`Transform`] is that workspace without the plan: it owns the `n` real input
//! samples as a `num.Array` and the full complex spectrum the last
//! [`Transform.execute`] produced, and exposes the `n // 2 + 1` bins of
//! `numpy.fft.rfft`. `num` has no planner state, so no mutex is involved and
//! different transforms are independent.
//!
//! The non-FFT helpers the audio preview needs from numpy (`linspace`,
//! `round`) live here too, next to their users.

const std = @import("std");
const Allocator = std.mem.Allocator;
const num = @import("num");

pub const Error = num.ShapeError || num.DTypeError || num.IndexError || Allocator.Error || error{
    /// A transform length of zero.
    InvalidLength,
};

/// A complex sample — `numpy.complex64`. `num.fft.fft` returns this type for
/// `f32` input (`num.fft.Complex64`, which is `std.math.Complex(f32)`).
pub const Complex = num.fft.Complex64;

/// `abs()` in `f64`: `sqrt(re² + im²)` of the `f32` parts, the magnitude the
/// spectrogram colours (kept in double precision, as the numpy code computed
/// it).
pub fn magnitude(bin: Complex) f64 {
    const re: f64 = bin.re;
    const im: f64 = bin.im;
    return @sqrt(re * re + im * im);
}

/// Number of frequency bins a transform of `n` real samples exposes
/// (`numpy.fft.rfft` returns `n // 2 + 1`).
pub fn binCount(n: usize) usize {
    std.debug.assert(n > 0);
    return n / 2 + 1;
}

/// One reusable transform of `n` real samples: the `pyfftw.FFTW` object of the
/// Python worker, minus the plan.
///
/// The `n` input samples live in a `num.Array` the caller fills through
/// [`inputSamples`], so consecutive columns reuse the same buffer exactly like
/// the Python worker's `self._input`; [`execute`] replaces the owned spectrum
/// and [`bins`] exposes its lower half.
pub const Transform = struct {
    n: usize,
    /// `n` `f32` samples, `self.input.asSlice(f32)`.
    input: num.Array,
    /// The last `num.fft.fft` result: `n` `c64` bins, owned.
    spectrum: ?num.Array = null,

    pub fn init(gpa: Allocator, n: usize) Error!Transform {
        if (n == 0) return error.InvalidLength;
        const input = try num.zeros(gpa, .{ .shape = &.{n}, .dtype = .f32 });
        return .{ .n = n, .input = input };
    }

    /// Releases the input samples and the last spectrum. Idempotent, so a
    /// caller can drop a workspace twice without leaking or double-freeing.
    pub fn deinit(self: *Transform) void {
        if (self.n == 0) return;
        self.input.deinit();
        if (self.spectrum) |*spectrum| spectrum.deinit();
        self.spectrum = null;
        self.n = 0;
    }

    /// The `n` real samples to transform; [`execute`] reads them.
    pub fn inputSamples(self: *Transform) []f32 {
        // A freshly allocated 1-D `num.Array` is always contiguous.
        return self.input.asSlice(f32) catch unreachable;
    }

    /// The `n // 2 + 1` frequency-domain samples of the last [`execute`]
    /// (empty before the first one) — the `numpy.fft.rfft` half of the
    /// spectrum.
    pub fn bins(self: *const Transform) []const Complex {
        const spectrum = self.spectrum orelse return &.{};
        // Same contiguous-1-D invariant as in `inputSamples`.
        const all = spectrum.asConstSlice(Complex) catch unreachable;
        return all[0..binCount(self.n)];
    }

    /// Computes the spectrum of [`inputSamples`] with `num.fft.fft`.
    pub fn execute(self: *Transform) Error!void {
        const spectrum = try num.fft.fft(self.input, .{});
        if (self.spectrum) |*old| old.deinit();
        self.spectrum = spectrum;
    }
};

/// A real-input transform of a power-of-two length that allocates only in
/// [`init`]: the `n` real samples are transformed as `n/2` complex ones
/// (even samples real, odd ones imaginary) by an iterative radix-2 FFT, and
/// the `n/2 + 1` bins split out of the result. Made for analyses that run
/// every 10 ms over a whole episode (`speech`), where [`Transform`] spends
/// most of its time allocating a new spectrum per run.
pub const PowerOfTwo = struct {
    gpa: Allocator,
    n: usize,
    input: []f32,
    /// The `n/2` complex values being transformed.
    work: []Complex,
    /// `n/2 + 1` bins.
    out: []Complex,
    /// `exp(-2πik / (n/2))` for the butterflies, `k < n/4`.
    roots: []Complex,
    /// `exp(-2πik / n)` for the split, `k ≤ n/2`.
    split: []Complex,
    /// Bit-reversed position of every complex input.
    reversed: []u32,

    pub fn init(gpa: Allocator, n: usize) Error!PowerOfTwo {
        if (n < 4 or !std.math.isPowerOfTwo(n)) return error.InvalidLength;
        const m = n / 2;
        const input = try gpa.alloc(f32, n);
        errdefer gpa.free(input);
        @memset(input, 0);
        const work = try gpa.alloc(Complex, m);
        errdefer gpa.free(work);
        const out = try gpa.alloc(Complex, m + 1);
        errdefer gpa.free(out);
        const roots = try gpa.alloc(Complex, m / 2);
        errdefer gpa.free(roots);
        for (roots, 0..) |*root, k| root.* = unitRoot(k, m);
        const split = try gpa.alloc(Complex, m + 1);
        errdefer gpa.free(split);
        for (split, 0..) |*root, k| root.* = unitRoot(k, n);
        const reversed = try gpa.alloc(u32, m);
        const bits: u5 = @intCast(std.math.log2_int(usize, m));
        for (reversed, 0..) |*slot, i| slot.* = @bitReverse(@as(u32, @intCast(i))) >> @intCast(32 - @as(u6, bits));
        return .{ .gpa = gpa, .n = n, .input = input, .work = work, .out = out, .roots = roots, .split = split, .reversed = reversed };
    }

    pub fn deinit(self: *PowerOfTwo) void {
        self.gpa.free(self.input);
        self.gpa.free(self.work);
        self.gpa.free(self.out);
        self.gpa.free(self.roots);
        self.gpa.free(self.split);
        self.gpa.free(self.reversed);
        self.* = undefined;
    }

    /// The `n` real samples [`execute`] transforms.
    pub fn inputSamples(self: *PowerOfTwo) []f32 {
        return self.input;
    }

    /// The `n/2 + 1` bins of the last [`execute`], like `numpy.fft.rfft`.
    pub fn bins(self: *const PowerOfTwo) []const Complex {
        return self.out;
    }

    pub fn execute(self: *PowerOfTwo) void {
        const m = self.n / 2;
        for (self.reversed, 0..) |target, i| self.work[target] = .{ .re = self.input[2 * i], .im = self.input[2 * i + 1] };
        var size: usize = 2;
        while (size <= m) : (size *= 2) {
            const half = size / 2;
            const stride = m / size;
            var start: usize = 0;
            while (start < m) : (start += size) {
                for (0..half) |k| {
                    const w = self.roots[k * stride];
                    const a = self.work[start + k];
                    const c = self.work[start + k + half];
                    const b: Complex = .{ .re = c.re * w.re - c.im * w.im, .im = c.re * w.im + c.im * w.re };
                    self.work[start + k] = .{ .re = a.re + b.re, .im = a.im + b.im };
                    self.work[start + k + half] = .{ .re = a.re - b.re, .im = a.im - b.im };
                }
            }
        }
        // X[k] = (Z[k] + conj Z[m-k]) / 2 + e^(-2πik/n) · (Z[k] - conj Z[m-k]) / 2i
        for (self.out, self.split, 0..) |*bin, w, k| {
            const z = self.work[k % m];
            const mirror = self.work[(m - k) % m];
            const even: Complex = .{ .re = (z.re + mirror.re) / 2, .im = (z.im - mirror.im) / 2 };
            const odd: Complex = .{ .re = (z.im + mirror.im) / 2, .im = (mirror.re - z.re) / 2 };
            bin.* = .{ .re = even.re + w.re * odd.re - w.im * odd.im, .im = even.im + w.re * odd.im + w.im * odd.re };
        }
    }
};

fn unitRoot(k: usize, n: usize) Complex {
    const angle = -2.0 * std.math.pi * @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(n));
    return .{ .re = @floatCast(@cos(angle)), .im = @floatCast(@sin(angle)) };
}

/// `numpy.linspace(start, stop, count)` — the x-coordinate generator the audio
/// preview uses to map pixels to PTS. `count == 1` yields `start`, like numpy.
///
/// `num.array.linspace` computes `start + i * step` for every element and
/// leaves the last one at that value, while numpy pins the endpoints
/// (`y[-1] = stop`); the pixel-to-PTS mapping depends on the exact `stop`, so
/// the numpy arithmetic is kept here.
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
/// integer, unlike Zig's `@round` (halves away from zero) and `num.round`
/// (which is `@round`).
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

const testing = std.testing;

/// Reference transform, evaluated straight from the DFT definition and cut
/// down to the bins of a real-input transform.
fn naiveR2C(allocator: Allocator, input: []const f32) ![]Complex {
    const bins = binCount(input.len);
    const out = try allocator.alloc(Complex, bins);
    errdefer allocator.free(out);
    const n: f64 = @floatFromInt(input.len);
    for (out, 0..) |*slot, k| {
        var re: f64 = 0;
        var im: f64 = 0;
        for (input, 0..) |sample, t| {
            const angle = -2.0 * std.math.pi * @as(f64, @floatFromInt(k)) *
                @as(f64, @floatFromInt(t)) / n;
            re += @as(f64, sample) * @cos(angle);
            im += @as(f64, sample) * @sin(angle);
        }
        slot.* = .{ .re = @floatCast(re), .im = @floatCast(im) };
    }
    return out;
}

/// A sine that completes exactly `bin` periods in `n` samples.
fn fillSine(samples: []f32, bin: usize, amplitude: f64) void {
    const n = samples.len;
    for (samples, 0..) |*slot, i| {
        const phase = 2.0 * std.math.pi * @as(f64, @floatFromInt(bin)) *
            @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n));
        slot.* = @floatCast(amplitude * @sin(phase));
    }
}

test "the transform matches the dft definition for arbitrary lengths" {
    const gpa = testing.allocator;
    // `num.fft.fft` handles every length (radix-2 above a power of two, the
    // direct DFT otherwise); these are deliberately mixed.
    const cases = [_][]const f32{
        &.{1},
        &.{ 1, -2, 3 },
        &.{ 1, 2, 3, 4, -5, 0.5, -0.25, 7 },
        &.{ 0.5, -1, 2.5, 0, -3, 1, 0.125, -0.5, 4, 2, -1, 0.75 },
    };

    for (cases) |input| {
        var transform = try Transform.init(gpa, input.len);
        defer transform.deinit();
        @memcpy(transform.inputSamples(), input);
        try transform.execute();

        const expected = try naiveR2C(gpa, input);
        defer gpa.free(expected);
        try testing.expectEqual(binCount(input.len), transform.bins().len);
        for (expected, transform.bins()) |want, got| {
            try testing.expectApproxEqAbs(want.re, got.re, 1e-4);
            try testing.expectApproxEqAbs(want.im, got.im, 1e-4);
        }
    }
}

test "a bin-centred sine peaks in the matching bin" {
    const n = 2048;
    const bin = 64;

    var transform = try Transform.init(testing.allocator, n);
    defer transform.deinit();
    fillSine(transform.inputSamples(), bin, 0.05);
    try transform.execute();

    const bins = transform.bins();
    try testing.expectEqual(@as(usize, 1025), bins.len);

    var peak: usize = 0;
    for (bins, 0..) |value, k| {
        if (magnitude(value) > magnitude(bins[peak])) peak = k;
    }
    try testing.expectEqual(@as(usize, bin), peak);
    // A real sine of amplitude A leaves A·N/2 in its bin.
    try testing.expectApproxEqAbs(@as(f64, n) * 0.05 / 2.0, magnitude(bins[bin]), 1e-2);
}

test "silence is zero" {
    var transform = try Transform.init(testing.allocator, 256);
    defer transform.deinit();
    @memset(transform.inputSamples(), 0);
    try transform.execute();
    for (transform.bins()) |value| {
        try testing.expectEqual(@as(f32, 0), value.re);
        try testing.expectEqual(@as(f32, 0), value.im);
    }
}

test "the input buffer survives between executions" {
    // The Python worker reused `self._input` across columns; the transform owns
    // the same kind of persistent array here.
    var transform = try Transform.init(testing.allocator, 16);
    defer transform.deinit();

    fillSine(transform.inputSamples(), 1, 1);
    try transform.execute();
    const first = magnitude(transform.bins()[1]);
    try testing.expect(first > 1);

    // A second run without touching the input reproduces the result.
    try transform.execute();
    try testing.expectApproxEqAbs(first, magnitude(transform.bins()[1]), 1e-6);

    // And rewriting it changes the next result.
    @memset(transform.inputSamples(), 0);
    try transform.execute();
    try testing.expectEqual(@as(f64, 0), magnitude(transform.bins()[1]));
}

test "rejects a zero length" {
    try testing.expectError(error.InvalidLength, Transform.init(testing.allocator, 0));
}

test "deinit twice is harmless" {
    var transform = try Transform.init(testing.allocator, 8);
    try transform.execute();
    transform.deinit();
    transform.deinit();
}

// Transforms are independent (num keeps no shared planner state), so they can
// be created and executed on several threads at once.
test "transforms can be created and executed on several threads" {
    const Worker = struct {
        const result = struct { bin: usize, magnitude: f64 };

        fn run(n: usize, bin: usize, out: *result) void {
            var transform = Transform.init(testing.allocator, n) catch return;
            defer transform.deinit();
            fillSine(transform.inputSamples(), bin, 1);
            transform.execute() catch return;
            var peak: usize = 0;
            for (transform.bins(), 0..) |value, k| {
                if (magnitude(value) > magnitude(transform.bins()[peak])) peak = k;
            }
            out.* = .{ .bin = peak, .magnitude = magnitude(transform.bins()[bin]) };
        }
    };

    const n = 256;
    const wanted_bins = [_]usize{ 3, 7, 11, 13 };
    var results: [wanted_bins.len]Worker.result = @splat(.{ .bin = 0, .magnitude = 0 });
    var threads: [wanted_bins.len]std.Thread = undefined;
    for (&threads, wanted_bins, 0..) |*thread, bin, i| {
        thread.* = try std.Thread.spawn(.{}, Worker.run, .{ n, bin, &results[i] });
    }
    for (threads) |thread| thread.join();

    for (results, wanted_bins) |got, bin| {
        try testing.expectEqual(bin, got.bin);
        try testing.expectApproxEqAbs(@as(f64, n) / 2.0, got.magnitude, 1e-2);
    }
}

test "the power-of-two transform matches the dft definition" {
    const gpa = testing.allocator;
    var prng = std.Random.DefaultPrng.init(7);
    for ([_]usize{ 4, 8, 64, 2048 }) |n| {
        var transform = try PowerOfTwo.init(gpa, n);
        defer transform.deinit();
        for (transform.inputSamples()) |*sample| sample.* = prng.random().float(f32) * 2 - 1;
        transform.execute();

        const expected = try naiveR2C(gpa, transform.inputSamples());
        defer gpa.free(expected);
        try testing.expectEqual(binCount(n), transform.bins().len);
        const tolerance = 1e-5 * @as(f32, @floatFromInt(n));
        for (expected, transform.bins()) |want, got| {
            try testing.expectApproxEqAbs(want.re, got.re, tolerance);
            try testing.expectApproxEqAbs(want.im, got.im, tolerance);
        }
    }
    try testing.expectError(error.InvalidLength, PowerOfTwo.init(gpa, 12));
}

test "linspace matches numpy" {
    const gpa = testing.allocator;

    const a = try linspace(gpa, 10, 20, 1);
    defer gpa.free(a);
    try testing.expectEqualSlices(f64, &.{10}, a);

    const b = try linspace(gpa, 0, 10, 5);
    defer gpa.free(b);
    try testing.expectEqualSlices(f64, &.{ 0, 2.5, 5, 7.5, 10 }, b);

    const negative = try linspace(gpa, -3, 3, 4);
    defer gpa.free(negative);
    try testing.expectEqualSlices(f64, &.{ -3, -1, 1, 3 }, negative);

    const empty = try linspace(gpa, 1, 2, 0);
    defer gpa.free(empty);
    try testing.expectEqual(@as(usize, 0), empty.len);
}

test "round half to even" {
    try testing.expectEqual(@as(f64, 2), roundHalfEven(2.5));
    try testing.expectEqual(@as(f64, 4), roundHalfEven(3.5));
    try testing.expectEqual(@as(f64, -2), roundHalfEven(-2.5));
    try testing.expectEqual(@as(f64, -4), roundHalfEven(-3.5));
    try testing.expectEqual(@as(f64, 2), roundHalfEven(2.4));
    try testing.expectEqual(@as(f64, 3), roundHalfEven(2.6));
}
