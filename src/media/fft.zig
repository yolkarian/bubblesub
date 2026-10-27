//! FFT of the spectrogram windows, computed by FFTW3 single precision
//! (`libfftw3f`) — the library `pyfftw` wrapped in the Python program
//! (`bubblesub/ui/audio/audio_preview.py`, `SpectrumWorker`).
//!
//! The Python worker kept one plan for the whole session:
//!
//! ```python
//! self._input = pyfftw.empty_aligned(2 << DERIVATION_SIZE, dtype=np.float32)
//! self._output = pyfftw.empty_aligned((1 << DERIVATION_SIZE) + 1, dtype=np.complex64)
//! self._fftw = pyfftw.FFTW(self._input, self._output, flags=("FFTW_MEASURE",))
//! ```
//!
//! [`R2C`] is that plan: `fftwf_plan_dft_r2c_1d` with `FFTW_MEASURE` over two
//! `fftwf_malloc`'d (aligned) arrays, executed with
//! `fftwf_execute_dft_r2c`. FFTW's planner is not thread-safe, so plans are
//! created and destroyed under one process-wide mutex; execution is
//! thread-safe and runs on the spectrogram worker thread.
//!
//! The non-FFT helpers the audio preview needs from numpy (`linspace`,
//! `round`) live here too, next to their users.

const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("c_fftw");

pub const Error = error{
    /// A transform length of zero (or one that does not fit `c_int`).
    InvalidLength,
    /// `fftwf_alloc_real`/`fftwf_alloc_complex` returned NULL.
    OutOfMemory,
    /// `fftwf_plan_dft_r2c_1d` returned NULL.
    PlanFailed,
};

/// Guards every call into FFTW's planner (`fftwf_plan_dft_r2c_1d`,
/// `fftwf_destroy_plan`): the planner keeps process-global state and is not
/// thread-safe, while transform execution is.
var planner_mutex: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER;

fn lockPlanner() void {
    _ = std.c.pthread_mutex_lock(&planner_mutex);
}

fn unlockPlanner() void {
    _ = std.c.pthread_mutex_unlock(&planner_mutex);
}

/// A complex sample — `numpy.complex64`, the element type of FFTW's
/// `fftwf_complex` (two `float`s).
pub const Complex = extern struct {
    re: f32 = 0,
    im: f32 = 0,

    /// `abs()`: `sqrt(re² + im²)`, the magnitude the spectrogram colours.
    pub fn magnitude(self: Complex) f64 {
        const re: f64 = self.re;
        const im: f64 = self.im;
        return @sqrt(re * re + im * im);
    }
};

/// Number of frequency bins an r2c transform of `n` real samples produces
/// (`numpy.fft.rfft` returns `n // 2 + 1`).
pub fn binCount(n: usize) usize {
    std.debug.assert(n > 0);
    return n / 2 + 1;
}

/// One reusable real-to-complex transform of `n` samples: the
/// `pyfftw.FFTW` object of the Python worker.
///
/// The input and output arrays live inside the plan object (FFTW allocates
/// them with `fftwf_malloc`, which aligns them for the SIMD codelets
/// `FFTW_MEASURE` may pick), so callers fill [`inputSamples`] and read
/// [`bins`] after [`execute`].
pub const R2C = struct {
    handle: c.fftwf_plan = null,
    input: [*]f32 = undefined,
    output: [*]Complex = undefined,
    n: usize = 0,

    /// Plans a transform of `n` samples with `FFTW_MEASURE` — the flag the
    /// Python code passed to `pyfftw.FFTW`. Planning overwrites the input
    /// array (FFTW measures with real data).
    pub fn init(n: usize) Error!R2C {
        if (n == 0 or n > std.math.maxInt(c_int)) return error.InvalidLength;
        const bin_count = binCount(n);

        const input_ptr = c.fftwf_alloc_real(n);
        if (input_ptr == null) return error.OutOfMemory;
        const input: [*]f32 = @ptrCast(input_ptr);
        errdefer c.fftwf_free(input);

        const output_ptr = c.fftwf_alloc_complex(bin_count);
        if (output_ptr == null) return error.OutOfMemory;
        const output: [*]Complex = @ptrCast(output_ptr);
        errdefer c.fftwf_free(output);

        lockPlanner();
        const handle = c.fftwf_plan_dft_r2c_1d(@intCast(n), input, output_ptr, c.FFTW_MEASURE);
        unlockPlanner();
        if (handle == null) return error.PlanFailed;

        return .{ .handle = handle, .input = input, .output = output, .n = n };
    }

    /// Releases the plan and its arrays. Idempotent, so a caller can drop a
    /// workspace twice without leaking or double-freeing.
    pub fn deinit(self: *R2C) void {
        if (self.handle != null) {
            // Destroying a plan also touches FFTW's global planner state.
            lockPlanner();
            c.fftwf_destroy_plan(self.handle);
            unlockPlanner();
            self.handle = null;
        }
        if (self.n != 0) {
            c.fftwf_free(self.input);
            c.fftwf_free(self.output);
            self.n = 0;
        }
    }

    /// The `n` real samples to transform; the transform clobbers them.
    pub fn inputSamples(self: *R2C) []f32 {
        return self.input[0..self.n];
    }

    /// The `n // 2 + 1` frequency-domain samples of the last [`execute`].
    pub fn bins(self: *const R2C) []const Complex {
        return self.output[0..binCount(self.n)];
    }

    /// Runs the transform on the planned arrays; may be called from any
    /// thread (only planning is serialized).
    pub fn execute(self: *R2C) void {
        c.fftwf_execute_dft_r2c(self.handle, self.input, @ptrCast(self.output));
    }
};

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

const testing = std.testing;

/// Reference r2c transform, evaluated straight from the DFT definition.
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

test "r2c matches the dft definition for arbitrary lengths" {
    const gpa = testing.allocator;
    // FFTW handles every length; these are deliberately not powers of two.
    const cases = [_][]const f32{
        &.{1},
        &.{ 1, -2, 3 },
        &.{ 1, 2, 3, 4, -5, 0.5, -0.25, 7 },
        &.{ 0.5, -1, 2.5, 0, -3, 1, 0.125, -0.5, 4, 2, -1, 0.75 },
    };

    for (cases) |input| {
        var plan = try R2C.init(input.len);
        defer plan.deinit();
        @memcpy(plan.inputSamples(), input);
        plan.execute();

        const expected = try naiveR2C(gpa, input);
        defer gpa.free(expected);
        try testing.expectEqual(binCount(input.len), plan.bins().len);
        for (expected, plan.bins()) |want, got| {
            try testing.expectApproxEqAbs(want.re, got.re, 1e-4);
            try testing.expectApproxEqAbs(want.im, got.im, 1e-4);
        }
    }
}

test "r2c of a bin-centred sine peaks in the matching bin" {
    const n = 2048;
    const bin = 64;
    const allocator = testing.allocator;

    var plan = try R2C.init(n);
    defer plan.deinit();
    fillSine(plan.inputSamples(), bin, 0.05);
    plan.execute();

    const bins = plan.bins();
    try testing.expectEqual(@as(usize, 1025), bins.len);

    var peak: usize = 0;
    for (bins, 0..) |value, k| {
        if (value.magnitude() > bins[peak].magnitude()) peak = k;
    }
    try testing.expectEqual(@as(usize, bin), peak);
    // A real sine of amplitude A leaves A·N/2 in its bin.
    try testing.expectApproxEqAbs(@as(f64, n) * 0.05 / 2.0, bins[bin].magnitude(), 1e-2);
    _ = allocator;
}

test "r2c of silence is zero" {
    var plan = try R2C.init(256);
    defer plan.deinit();
    @memset(plan.inputSamples(), 0);
    plan.execute();
    for (plan.bins()) |value| {
        try testing.expectEqual(@as(f32, 0), value.re);
        try testing.expectEqual(@as(f32, 0), value.im);
    }
}

test "the input buffer survives between executions" {
    // The Python worker reused `self._input` across columns; the plan owns the
    // same kind of persistent array here.
    var plan = try R2C.init(16);
    defer plan.deinit();

    fillSine(plan.inputSamples(), 1, 1);
    plan.execute();
    const first = plan.bins()[1].magnitude();
    try testing.expect(first > 1);

    // A second run without touching the input reproduces the result.
    plan.execute();
    try testing.expectApproxEqAbs(first, plan.bins()[1].magnitude(), 1e-6);

    // And rewriting it changes the next result.
    @memset(plan.inputSamples(), 0);
    plan.execute();
    try testing.expectEqual(@as(f64, 0), plan.bins()[1].magnitude());
}

test "rejects a zero and an oversized length" {
    try testing.expectError(error.InvalidLength, R2C.init(0));
    try testing.expectError(
        error.InvalidLength,
        R2C.init(@as(usize, std.math.maxInt(c_int)) + 1),
    );
}

test "deinit twice is harmless" {
    var plan = try R2C.init(8);
    plan.deinit();
    plan.deinit();
}

// Plans are created concurrently here: FFTW's planner is serialized by the
// module mutex, and the transforms run on their own threads.
test "plans can be created and executed on several threads" {
    const Worker = struct {
        const result = struct { bin: usize, magnitude: f64 };

        fn run(n: usize, bin: usize, out: *result) void {
            var plan = R2C.init(n) catch return;
            defer plan.deinit();
            fillSine(plan.inputSamples(), bin, 1);
            plan.execute();
            var peak: usize = 0;
            for (plan.bins(), 0..) |value, k| {
                if (value.magnitude() > plan.bins()[peak].magnitude()) peak = k;
            }
            out.* = .{ .bin = peak, .magnitude = plan.bins()[bin].magnitude() };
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
