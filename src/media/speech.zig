//! Where someone speaks in a soundtrack, for timing subtitles without
//! listening: the [`Analyzer`] measures every 10 ms of audio, [`detect`]
//! turns the measurements into stretches of speech, unvoiced vocal sounds
//! and noise, and [`dips`] / [`syllablePeaks`] / [`timbreNovelty`] describe
//! the internal structure of continuous dialogue.
//!
//! Ambient sound and background music are kept out in four ways:
//! - The level is measured in the speech band (300–3400 Hz) against a noise
//!   floor that follows the quietest part of the surrounding seconds.
//! - A loud frame only counts when the level rises and falls like syllables
//!   or holds a voiced sound, which leaves out steady drones and sustained chords.
//! - When spatial information is present (centre vs surround in 5.1/7.1, or
//!   mid vs side in stereo), side-heavy background music and ambience are
//!   separated from centre-panned dialogue.
//! - Speech requires a voiced core — periodic at a voice pitch (75–500 Hz) —
//!   while centre-dominant unvoiced vocal bursts (gasps, screams, whispers)
//!   are separated from generic noise as `.vocal`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const fft = @import("fft.zig");

pub const Error = fft.Error;

/// Time between two frames.
pub const hop_ms: i64 = 10;

/// Level of digital silence.
pub const silence_db: f32 = -100;

/// Number of Mel filterbank bands used for timbre/speaker change.
pub const mel_bands = 12;

/// Speech band of the level.
const band_low_hz = 300.0;
const band_high_hz = 3400.0;
/// Sibilant / fricative high band.
const high_band_low_hz = 3500.0;
const high_band_high_hz = 8000.0;
/// Spectrum kept for voicing and F0: the hum below and hiss above carry no pitch.
const voicing_low_hz = 60.0;
const voicing_high_hz = 4000.0;
/// Mel filterbank span for speaker timbre comparison.
const mel_low_hz = 200.0;
const mel_high_hz = 4000.0;
/// Spectral centroid span.
const centroid_low_hz = 100.0;
const centroid_high_hz = 8000.0;
/// Pitch range of a voice.
const pitch_low_hz = 75.0;
const pitch_high_hz = 500.0;
/// Shortest window, enough for three periods of the lowest pitch.
const window_ms = 40;

/// One 10 ms frame.
pub const Frame = struct {
    /// RMS level of the speech band (300–3400 Hz) in dBFS (full-scale sine is −3).
    level: f32,
    /// RMS level of the high/sibilant band (3500–8000 Hz) in dBFS.
    high_level: f32 = silence_db,
    /// How periodic the frame is at a voice pitch: about 0 for noise, near
    /// 1 for a sustained vowel.
    voicing: f32,
    /// Fundamental frequency in Hz when voiced, `0` when unvoiced.
    f0_hz: f32 = 0,
    /// Power-weighted spectral centroid in Hz.
    centroid_hz: f32 = 0,
    /// Speech-band dominance of the dialogue channel (centre or mid) over the
    /// surround/side channels in dB; `null` for mono or forced channel mix.
    center_ratio: ?f32 = null,
    /// Mean-normalized log Mel-band energies for timbre/speaker shifts.
    mel: [mel_bands]f32 = @splat(0),
};

/// Second-order biquad filter (Direct Form II Transposed).
const Biquad = struct {
    b0: f64,
    b1: f64,
    b2: f64,
    a1: f64,
    a2: f64,
    z1: f64 = 0,
    z2: f64 = 0,

    fn lowpass(sample_rate: f64, cutoff_hz: f64) Biquad {
        const fc = @min(cutoff_hz, sample_rate * 0.45);
        const w0 = 2.0 * std.math.pi * fc / sample_rate;
        const c = @cos(w0);
        const alpha = @sin(w0) / std.math.sqrt2;
        const a0 = 1.0 + alpha;
        return .{
            .b0 = (1.0 - c) * 0.5 / a0,
            .b1 = (1.0 - c) / a0,
            .b2 = (1.0 - c) * 0.5 / a0,
            .a1 = -2.0 * c / a0,
            .a2 = (1.0 - alpha) / a0,
        };
    }

    fn highpass(sample_rate: f64, cutoff_hz: f64) Biquad {
        const fc = @min(cutoff_hz, sample_rate * 0.45);
        const w0 = 2.0 * std.math.pi * fc / sample_rate;
        const c = @cos(w0);
        const alpha = @sin(w0) / std.math.sqrt2;
        const a0 = 1.0 + alpha;
        return .{
            .b0 = (1.0 + c) * 0.5 / a0,
            .b1 = -(1.0 + c) / a0,
            .b2 = (1.0 + c) * 0.5 / a0,
            .a1 = -2.0 * c / a0,
            .a2 = (1.0 - alpha) / a0,
        };
    }

    inline fn step(self: *Biquad, x: f64) f64 {
        const y = self.b0 * x + self.z1;
        self.z1 = self.b1 * x - self.a1 * y + self.z2;
        self.z2 = self.b2 * x - self.a2 * y;
        return y;
    }

    fn reset(self: *Biquad) void {
        self.z1 = 0;
        self.z2 = 0;
    }
};

/// Speech-band (300–3400 Hz) Butterworth bandpass filter, used to measure
/// centre/mid vs surround/side energy without extra FFTs per channel.
pub const Bandpass = struct {
    hp: Biquad,
    lp: Biquad,

    pub fn init(sample_rate: u32) Bandpass {
        const rate: f64 = @floatFromInt(sample_rate);
        return .{
            .hp = Biquad.highpass(rate, band_low_hz),
            .lp = Biquad.lowpass(rate, band_high_hz),
        };
    }

    pub fn reset(self: *Bandpass) void {
        self.hp.reset();
        self.lp.reset();
    }

    pub inline fn step(self: *Bandpass, sample: f32) f32 {
        return @floatCast(self.lp.step(self.hp.step(sample)));
    }
};

/// One triangular Mel filterbank band over FFT bins `[lo, hi)`.
const MelBand = struct {
    lo: usize,
    hi: usize,
    offset: usize,
};

/// Measures frames of mono audio at one sample rate. Not thread-safe; one per
/// analysis.
pub const Analyzer = struct {
    gpa: Allocator,
    sample_rate: f64,
    /// Window length in samples (a power of two of at least 40 ms).
    size: usize,
    spectrum: fft.PowerOfTwo,
    /// Zero-padded transform of length `2 * size` for exact linear
    /// autocorrelation (Boersma 1993), avoiding circular wraparound.
    padded: fft.PowerOfTwo,
    hann: []f32,
    /// Linear autocorrelation of the Hann window, normalized, for the pitch
    /// lags: dividing by it undoes the window's taper.
    window_correlation: []f32,
    band: [2]usize,
    high_band: [2]usize,
    centroid_band: [2]usize,
    voicing_band_2x: [2]usize,
    lags: [2]usize,
    bin_hz: f64,
    /// Turns the band's power sum into the mean square of the signal.
    band_scale: f64,
    mel_meta: [mel_bands]MelBand,
    mel_weights: []f32,

    pub fn init(gpa: Allocator, sample_rate: u32) Error!Analyzer {
        if (sample_rate == 0) return error.InvalidLength;
        const rate: f64 = @floatFromInt(sample_rate);
        const window_samples: usize = @as(usize, sample_rate) * window_ms / 1000;
        const size = std.math.ceilPowerOfTwo(usize, @max(64, window_samples)) catch
            return error.InvalidLength;
        const bin_hz = rate / @as(f64, @floatFromInt(size));
        const last_bin = size / 2;

        var spectrum = try fft.PowerOfTwo.init(gpa, size);
        errdefer spectrum.deinit();
        var padded = try fft.PowerOfTwo.init(gpa, size * 2);
        errdefer padded.deinit();

        const hann = try gpa.alloc(f32, size);
        errdefer gpa.free(hann);
        var hann_power: f64 = 0;
        for (hann, 0..) |*slot, n| {
            const w = 0.5 - 0.5 * @cos(2.0 * std.math.pi * @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(size)));
            slot.* = @floatCast(w);
            hann_power += w * w;
        }

        const lags = [2]usize{
            @max(2, @as(usize, @intFromFloat(@floor(rate / pitch_high_hz)))),
            @min(last_bin - 1, @as(usize, @intFromFloat(@ceil(rate / pitch_low_hz)))),
        };
        const window_correlation = try gpa.alloc(f32, lags[1] + 2);
        errdefer gpa.free(window_correlation);
        for (window_correlation, 0..) |*slot, lag| {
            var sum: f64 = 0;
            for (0..size - lag) |n| sum += @as(f64, hann[n]) * hann[n + lag];
            slot.* = @floatCast(@max(sum / hann_power, 1e-6));
        }

        // Precompute triangular Mel filterbank over 200–4000 Hz.
        var hz_pts: [mel_bands + 2]f64 = undefined;
        const mel_lo = hzToMel(mel_low_hz);
        const mel_hi = hzToMel(@min(mel_high_hz, rate * 0.48));
        for (&hz_pts, 0..) |*slot, i| {
            const frac = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(mel_bands + 1));
            slot.* = melToHz(mel_lo + frac * (mel_hi - mel_lo));
        }
        var weights: std.ArrayList(f32) = .empty;
        errdefer weights.deinit(gpa);
        var mel_meta: [mel_bands]MelBand = undefined;
        for (0..mel_bands) |m| {
            const f0 = hz_pts[m];
            const f1 = hz_pts[m + 1];
            const f2 = hz_pts[m + 2];
            const lo = @min(last_bin, @as(usize, @intFromFloat(@floor(f0 / bin_hz))));
            const hi = @min(last_bin + 1, @as(usize, @intFromFloat(@ceil(f2 / bin_hz))) + 1);
            const offset = weights.items.len;
            for (lo..hi) |k| {
                const freq = @as(f64, @floatFromInt(k)) * bin_hz;
                const up = (freq - f0) / @max(1e-6, f1 - f0);
                const dn = (f2 - freq) / @max(1e-6, f2 - f1);
                try weights.append(gpa, @floatCast(std.math.clamp(@min(up, dn), 0.0, 1.0)));
            }
            mel_meta[m] = .{ .lo = lo, .hi = hi, .offset = offset };
        }
        const mel_weights = try weights.toOwnedSlice(gpa);
        errdefer gpa.free(mel_weights);

        const bin_hz_2x = rate / @as(f64, @floatFromInt(size * 2));
        return .{
            .gpa = gpa,
            .sample_rate = rate,
            .size = size,
            .spectrum = spectrum,
            .padded = padded,
            .hann = hann,
            .window_correlation = window_correlation,
            .band = binRange(band_low_hz, band_high_hz, bin_hz, last_bin),
            .high_band = binRange(high_band_low_hz, high_band_high_hz, bin_hz, last_bin),
            .centroid_band = binRange(centroid_low_hz, centroid_high_hz, bin_hz, last_bin),
            .voicing_band_2x = binRange(voicing_low_hz, voicing_high_hz, bin_hz_2x, size),
            .lags = lags,
            .bin_hz = bin_hz,
            .band_scale = 2.0 / (@as(f64, @floatFromInt(size)) * hann_power),
            .mel_meta = mel_meta,
            .mel_weights = mel_weights,
        };
    }

    pub fn deinit(self: *Analyzer) void {
        self.spectrum.deinit();
        self.padded.deinit();
        self.gpa.free(self.hann);
        self.gpa.free(self.window_correlation);
        self.gpa.free(self.mel_weights);
        self.* = undefined;
    }

    /// The frame centred on `samples[center]`; samples outside `samples`
    /// count as silence.
    pub fn frameAt(self: *Analyzer, samples: []const f32, center: i64) Frame {
        const input = self.spectrum.inputSamples();
        const first = center - @as(i64, @intCast(self.size / 2));
        for (input, self.hann, 0..) |*slot, w, n| {
            const index = first + @as(i64, @intCast(n));
            slot.* = if (index >= 0 and index < @as(i64, @intCast(samples.len))) samples[@intCast(index)] * w else 0;
        }
        self.spectrum.execute();
        const bins = self.spectrum.bins();

        var band_power: f64 = 0;
        for (bins[self.band[0]..self.band[1]]) |bin| band_power += power(bin);
        const mean_square = band_power * self.band_scale;
        const level: f32 = if (mean_square > 1e-10) @floatCast(10.0 * std.math.log10(mean_square)) else silence_db;

        var high_power: f64 = 0;
        for (bins[self.high_band[0]..self.high_band[1]]) |bin| high_power += power(bin);
        const high_ms = high_power * self.band_scale;
        const high_level: f32 = if (high_ms > 1e-10) @floatCast(10.0 * std.math.log10(high_ms)) else silence_db;

        var total_power: f64 = 0;
        var weighted_freq: f64 = 0;
        for (self.centroid_band[0]..self.centroid_band[1]) |k| {
            const p = power(bins[k]);
            total_power += p;
            weighted_freq += p * @as(f64, @floatFromInt(k)) * self.bin_hz;
        }
        const centroid_hz: f32 = if (total_power > 1e-12) @floatCast(weighted_freq / total_power) else 0;

        var mel: [mel_bands]f32 = undefined;
        var mel_mean: f64 = 0;
        for (self.mel_meta, 0..) |meta, m| {
            var sum: f64 = 0;
            const w_slice = self.mel_weights[meta.offset..];
            for (meta.lo..meta.hi, 0..) |k, j| sum += power(bins[k]) * w_slice[j];
            const log_val = @log(sum + 1e-10);
            mel[m] = @floatCast(log_val);
            mel_mean += log_val;
        }
        const mean_f32: f32 = @floatCast(mel_mean / mel_bands);
        for (&mel) |*v| v.* -= mean_f32;

        // Too quiet to be speech: the voicing and pitch would not matter.
        if (level < absolute_gate_db - 6) {
            return .{
                .level = level,
                .high_level = high_level,
                .voicing = 0,
                .f0_hz = 0,
                .centroid_hz = centroid_hz,
                .mel = mel,
            };
        }

        // Exact linear autocorrelation via 2x zero-padded FFT.
        const pad_in = self.padded.inputSamples();
        @memcpy(pad_in[0..self.size], input);
        @memset(pad_in[self.size..], 0);
        self.padded.execute();
        const pad_bins = self.padded.bins();

        // Fold power spectrum into symmetric real sequence for the inverse transform.
        const n2 = self.size * 2;
        @memset(pad_in, 0);
        for (self.voicing_band_2x[0]..self.voicing_band_2x[1]) |k| {
            const val: f32 = @floatCast(power(pad_bins[k]));
            pad_in[k] = val;
            if (k != 0 and k != self.size) pad_in[n2 - k] = val;
        }
        self.padded.execute();
        const corr = self.padded.bins();
        const energy: f64 = corr[0].re;
        var global_max: f64 = 0;
        var best_lag: usize = self.lags[0];
        if (energy > 1e-12) {
            for (self.lags[0]..self.lags[1] + 1) |lag| {
                const r = @as(f64, corr[lag].re) / energy / self.window_correlation[lag];
                if (r > global_max) {
                    global_max = r;
                    best_lag = lag;
                }
            }
        }
        const voicing: f32 = @floatCast(std.math.clamp(global_max, 0, 1));
        var f0_hz: f32 = 0;
        if (voicing >= voiced_threshold and energy > 1e-12) {
            // First strong local peak (>= 85% of global max) avoids octave-halving errors.
            const peak_thresh = global_max * 0.85;
            var chosen = best_lag;
            for (self.lags[0]..self.lags[1] + 1) |lag| {
                const r = @as(f64, corr[lag].re) / energy / self.window_correlation[lag];
                if (r < peak_thresh) continue;
                const r_prev = @as(f64, corr[lag - 1].re) / energy / self.window_correlation[lag - 1];
                const r_next = @as(f64, corr[lag + 1].re) / energy / self.window_correlation[lag + 1];
                if (r >= r_prev and r >= r_next) {
                    chosen = lag;
                    break;
                }
            }
            const y0 = @as(f64, corr[chosen - 1].re) / energy / self.window_correlation[chosen - 1];
            const y1 = @as(f64, corr[chosen].re) / energy / self.window_correlation[chosen];
            const y2 = @as(f64, corr[chosen + 1].re) / energy / self.window_correlation[chosen + 1];
            const denom = y0 - 2.0 * y1 + y2;
            const shift = if (@abs(denom) > 1e-9) std.math.clamp(0.5 * (y0 - y2) / denom, -0.5, 0.5) else 0.0;
            f0_hz = @floatCast(self.sample_rate / (@as(f64, @floatFromInt(chosen)) + shift));
        }

        return .{
            .level = level,
            .high_level = high_level,
            .voicing = voicing,
            .f0_hz = f0_hz,
            .centroid_hz = centroid_hz,
            .mel = mel,
        };
    }
};

fn hzToMel(hz: f64) f64 {
    return 2595.0 * std.math.log10(1.0 + hz / 700.0);
}

fn melToHz(mel: f64) f64 {
    return 700.0 * (std.math.pow(f64, 10.0, mel / 2595.0) - 1.0);
}

fn power(bin: fft.Complex) f64 {
    const re: f64 = bin.re;
    const im: f64 = bin.im;
    return re * re + im * im;
}

fn binRange(low_hz: f64, high_hz: f64, bin_hz: f64, last_bin: usize) [2]usize {
    const low: usize = @intFromFloat(@ceil(low_hz / bin_hz));
    const high: usize = @intFromFloat(@floor(high_hz / bin_hz));
    if (low > last_bin or high < low) return .{ last_bin, last_bin };
    return .{ @min(low, last_bin), @min(high + 1, last_bin + 1) };
}

/// How [`detect`] decides.
pub const Options = struct {
    /// dB above the noise floor where speech starts; it lasts until the
    /// level falls under half of that.
    threshold: f32 = 6,
    /// Shorter stretches are left out.
    min_speech_ms: i64 = 100,
    /// Shorter pauses join the speech around them.
    min_gap_ms: i64 = 150,
};

/// What a loud stretch is.
pub const Kind = enum {
    /// Voiced speech (or centre-panned singing).
    speech,
    /// Unvoiced centre-dominant vocal sound: gasp, scream, whisper, sigh.
    vocal,
    /// Rising and falling like speech but unvoiced and not vocal-like: knocks, steps, clatter.
    noise,

    pub fn name(self: Kind) []const u8 {
        return @tagName(self);
    }
};

/// A stretch of frames `[first, end)` louder than the noise floor.
pub const Segment = struct {
    first: usize,
    end: usize,
    kind: Kind,
    /// Fraction of voiced frames.
    voiced: f32,
    /// Mean level above the noise floor in dB.
    snr: f32,
    /// Mean level in dBFS.
    level: f32,
    /// Median fundamental frequency in Hz across voiced frames (`0` if none).
    f0_hz: f32 = 0,
    /// Mean centre/mid dominance in dB (`null` if mono/unmeasured).
    center_ratio: ?f32 = null,
    /// Mean spectral centroid in Hz.
    centroid_hz: f32 = 0,
    /// Estimated syllable peaks inside this stretch.
    syllables: u32 = 0,
};

/// A frame counts as voiced from here.
pub const voiced_threshold: f32 = 0.5;
/// Frames quieter than this are never speech, whatever the floor.
const absolute_gate_db: f32 = -65;
/// Half-widths, in frames, of the level smoothing (30 ms for the decision,
/// 210 ms for the floor), of the floor's search for the quietest stretch
/// (±3 s) and of the floor's own smoothing (±0.5 s).
const fast_radius = 1;
const slow_radius = 10;
const floor_radius = 300;
const floor_smooth_radius = 50;
/// How much the level wanders around its mean over ±250 ms (mean absolute
/// deviation in dB) where it rises and falls like syllables.
const modulation_radius = 25;
const min_modulation_db: f32 = 2.5;
/// Mean voicing over ±100 ms of a held vowel, a cry, a long "ah".
const sustained_radius = 10;
const sustained_voicing: f32 = 0.8;
/// Spatial smoothing (±30 ms) and centre-dominance gates for multi-channel audio:
/// voiced seeds must not be buried in surround/side music, edges get wider slack.
const spatial_radius = 3;
const spatial_seed_db: f32 = -1.0;
const spatial_edge_db: f32 = -5.0;
/// Thresholds separating an unvoiced vocal burst (gasp, scream, whisper) from noise.
const vocal_center_db: f32 = 4.0;
const vocal_snr_db: f32 = 8.0;
const vocal_centroid_lo: f32 = 400.0;
const vocal_centroid_hi: f32 = 4500.0;
/// Minimum voiced frames in a voiced cluster to count as speech.
const min_voiced_frames = 5;

/// The stretches of `frames` that sound like speech, unvoiced vocal sounds
/// or noise, in order. Strictly monotone in `options.threshold`: lowering
/// `--threshold` never drops previously detected speech frames. Owned by `gpa`.
///
/// The floor of a frame comes from the frames up to 3 s around it, so give
/// the analysis a few seconds of context around the times that matter.
pub fn detect(gpa: Allocator, frames: []const Frame, options: Options) Allocator.Error![]Segment {
    const count = frames.len;
    if (count == 0) return gpa.alloc(Segment, 0);
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const temp = scratch.allocator();

    const levels = try temp.alloc(f32, count);
    const voicings = try temp.alloc(f32, count);
    var has_spatial = false;
    for (frames, levels, voicings) |frame, *level, *voicing| {
        level.* = frame.level;
        voicing.* = frame.voicing;
        if (frame.center_ratio != null) has_spatial = true;
    }

    const fast = try movingPowerDb(temp, levels, fast_radius);
    const floor = try noiseFloor(temp, levels);
    const deviation = try movingMean(temp, levels, modulation_radius);
    for (deviation, levels) |*slot, level| slot.* = @abs(level - slot.*);
    const modulation = try movingMean(temp, deviation, modulation_radius);
    const sustained = try movingMean(temp, voicings, sustained_radius);

    var cr_smooth: []f32 = &.{};
    if (has_spatial) {
        const cr_raw = try temp.alloc(f32, count);
        for (frames, cr_raw) |frame, *slot| slot.* = frame.center_ratio orelse 0;
        cr_smooth = try movingMean(temp, cr_raw, spatial_radius);
    }

    const over = try temp.alloc(f32, count);
    for (over, fast, floor) |*slot, lvl, flr| {
        slot.* = if (lvl < absolute_gate_db) 0 else @max(0, lvl - flr);
    }
    const peaks = try syllablePeaks(temp, over, options.threshold);

    const max_frames: i64 = @intCast(count);
    const min_gap: usize = @intCast(@min(max_frames, @divTrunc(@max(0, options.min_gap_ms) +| (hop_ms - 1), hop_ms)));
    const min_speech: usize = @intCast(@min(max_frames, @divTrunc(@max(0, options.min_speech_ms) +| (hop_ms - 1), hop_ms)));

    // Candidate frames (hysteresis loudness + syllabic modulation/voicing + spatial edge gate).
    const cand = try temp.alloc(bool, count);
    var loud = false;
    for (0..count) |i| {
        loud = fast[i] >= absolute_gate_db and
            fast[i] >= floor[i] + (if (loud) options.threshold / 2 else options.threshold);
        const edge_ok = !has_spatial or cr_smooth[i] >= spatial_edge_db;
        cand[i] = loud and (modulation[i] >= min_modulation_db or sustained[i] >= sustained_voicing) and edge_ok;
    }

    // Step 1: cluster voiced seed frames across pauses <= min_gap.
    // Clustering voiced seeds directly (instead of judging global voiced ratio
    // over a full candidate run) ensures lowering --threshold never dilutes a
    // real sentence with adjacent unvoiced noise and drops it.
    var clusters: std.ArrayList([2]usize) = .empty;
    var c_start: ?usize = null;
    var c_end: usize = 0;
    var c_voiced: usize = 0;
    for (0..count) |i| {
        const seed_ok = !has_spatial or cr_smooth[i] >= spatial_seed_db;
        if (!(cand[i] and frames[i].voicing >= voiced_threshold and seed_ok)) continue;
        if (c_start == null) {
            c_start = i;
            c_end = i + 1;
            c_voiced = 1;
        } else if (i - c_end <= min_gap) {
            c_end = i + 1;
            c_voiced += 1;
        } else {
            if (c_voiced >= min_voiced_frames) try clusters.append(temp, .{ c_start.?, c_end });
            c_start = i;
            c_end = i + 1;
            c_voiced = 1;
        }
    }
    if (c_start != null and c_voiced >= min_voiced_frames) try clusters.append(temp, .{ c_start.?, c_end });

    // Step 2: expand each voiced cluster into immediately attached unvoiced
    // consonants (up to min_gap each side) and merge nearby speech spans.
    var speech_runs: std.ArrayList([2]usize) = .empty;
    for (clusters.items) |cluster| {
        var s = cluster[0];
        while (s > 0 and cluster[0] - s < min_gap and cand[s - 1]) s -= 1;
        var e = cluster[1];
        while (e < count and e - cluster[1] < min_gap and cand[e]) e += 1;
        if (speech_runs.items.len > 0) {
            const last = &speech_runs.items[speech_runs.items.len - 1];
            if (s <= last[1] + min_gap) {
                last[1] = @max(last[1], e);
                continue;
            }
        }
        try speech_runs.append(temp, .{ s, e });
    }

    // Mark frames belonging to speech spans, then collect remaining candidate runs.
    const in_speech = try temp.alloc(bool, count);
    @memset(in_speech, false);
    for (speech_runs.items) |span| {
        if (span[1] - span[0] >= min_speech) @memset(in_speech[span[0]..span[1]], true);
    }

    var other_runs: std.ArrayList([2]usize) = .empty;
    var r_start: ?usize = null;
    for (0..count + 1) |i| {
        const active = i < count and cand[i] and !in_speech[i];
        if (active and r_start == null) r_start = i;
        if (!active and r_start != null) {
            if (i - r_start.? >= min_speech) try other_runs.append(temp, .{ r_start.?, i });
            r_start = null;
        }
    }

    // Merge speech spans and remaining vocal/noise runs in chronological order.
    var out: std.ArrayList(Segment) = .empty;
    errdefer out.deinit(gpa);
    var si: usize = 0;
    var oi: usize = 0;
    while (si < speech_runs.items.len or oi < other_runs.items.len) {
        const pick_speech = si < speech_runs.items.len and
            (oi >= other_runs.items.len or speech_runs.items[si][0] <= other_runs.items[oi][0]);
        if (pick_speech) {
            const span = speech_runs.items[si];
            si += 1;
            if (span[1] - span[0] < min_speech) continue;
            var seg = try measure(temp, frames, floor, peaks, span[0], span[1]);
            seg.kind = .speech;
            try out.append(gpa, seg);
        } else {
            const span = other_runs.items[oi];
            oi += 1;
            var seg = try measure(temp, frames, floor, peaks, span[0], span[1]);
            seg.kind = if (seg.center_ratio != null and
                seg.center_ratio.? >= vocal_center_db and
                seg.snr >= vocal_snr_db and
                seg.centroid_hz >= vocal_centroid_lo and
                seg.centroid_hz <= vocal_centroid_hi) .vocal else .noise;
            try out.append(gpa, seg);
        }
    }
    return out.toOwnedSlice(gpa);
}

/// How far each frame rises over its noise floor in dB — the speech band
/// smoothed over 30 ms, against the floor [`detect`] compares it with — and
/// 0 for frames too quiet to be speech at all. Owned by `gpa`.
pub fn levelOverFloor(gpa: Allocator, frames: []const Frame) Allocator.Error![]f32 {
    return bandOverFloor(gpa, frames, false);
}

/// How far the high/sibilant band (3500–8000 Hz) rises over its noise floor
/// in dB, used to reveal unvoiced consonant onsets/tails (`/s/`, `/sh/`, `/t/`).
pub fn highOverFloor(gpa: Allocator, frames: []const Frame) Allocator.Error![]f32 {
    return bandOverFloor(gpa, frames, true);
}

fn bandOverFloor(gpa: Allocator, frames: []const Frame, high: bool) Allocator.Error![]f32 {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const temp = scratch.allocator();
    const levels = try temp.alloc(f32, frames.len);
    for (frames, levels) |frame, *level| level.* = if (high) frame.high_level else frame.level;
    const fast = try movingPowerDb(temp, levels, fast_radius);
    const floor = try noiseFloor(temp, levels);
    const out = try gpa.alloc(f32, frames.len);
    for (out, fast, floor) |*slot, level, frame_floor| {
        slot.* = if (level < absolute_gate_db) 0 else @max(0, level - frame_floor);
    }
    return out;
}

/// Syllable-nucleus peaks in `over` ([`levelOverFloor`]), in chronological
/// frame order. Owned by `gpa`.
pub fn syllablePeaks(gpa: Allocator, over: []const f32, threshold: f32) Allocator.Error![]usize {
    if (over.len < 3) return gpa.alloc(usize, 0);
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const temp = scratch.allocator();

    const smooth = try movingMean(temp, over, 3);
    const Candidate = struct { frame: usize, value: f32 };
    var candidates: std.ArrayList(Candidate) = .empty;
    for (1..smooth.len - 1) |i| {
        if (smooth[i] < threshold) continue;
        if (!(smooth[i] >= smooth[i - 1] and smooth[i] > smooth[i + 1])) continue;
        const left_min = std.mem.min(f32, smooth[i -| 15..i]);
        const right_min = std.mem.min(f32, smooth[i + 1 .. @min(smooth.len, i + 16)]);
        if (smooth[i] - @max(left_min, right_min) >= 2.0 or smooth[i] - @min(left_min, right_min) >= 4.0) {
            try candidates.append(temp, .{ .frame = i, .value = smooth[i] });
        }
    }
    std.mem.sort(Candidate, candidates.items, {}, struct {
        fn taller(_: void, a: Candidate, b: Candidate) bool {
            return a.value > b.value;
        }
    }.taller);
    var kept: std.ArrayList(usize) = .empty;
    errdefer kept.deinit(gpa);
    for (candidates.items) |cand| {
        for (kept.items) |existing| {
            if (@max(existing, cand.frame) - @min(existing, cand.frame) < 11) break;
        } else try kept.append(gpa, cand.frame);
    }
    std.mem.sort(usize, kept.items, {}, std.sort.asc(usize));
    return kept.toOwnedSlice(gpa);
}

/// Per-frame timbre-shift novelty (cosine distance `1 - cos` in `[0, 2]`
/// between mean Mel vectors of voiced speech in the preceding 350 ms and
/// following 350 ms). Same speaker stays near `0.1`; speaker switches exceed
/// `0.5`. Owned by `gpa`.
pub fn timbreNovelty(gpa: Allocator, frames: []const Frame, over: []const f32) Allocator.Error![]f32 {
    const count = frames.len;
    const out = try gpa.alloc(f32, count);
    errdefer gpa.free(out);
    @memset(out, 0);
    if (count < 8) return out;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const temp = scratch.allocator();

    // Prefix sums of masked Mel vectors and voiced frame counts for O(N) novelty.
    const counts = try temp.alloc(u32, count + 1);
    const sums = try temp.alloc([mel_bands]f64, count + 1);
    counts[0] = 0;
    sums[0] = @splat(0);
    for (frames, over, 0..) |frame, ov, i| {
        const active = ov > 6 and frame.voicing >= 0.4;
        counts[i + 1] = counts[i] + @intFromBool(active);
        sums[i + 1] = sums[i];
        if (active) {
            for (0..mel_bands) |m| sums[i + 1][m] += frame.mel[m];
        }
    }

    const radius: usize = 35;
    for (0..count) |i| {
        const lo = i -| radius;
        const hi = @min(count, i + radius + 1);
        const left_n = counts[i] - counts[lo];
        const right_n = counts[hi] - counts[i + 1];
        if (left_n < 3 or right_n < 3) continue;
        const ln: f64 = @floatFromInt(left_n);
        const rn: f64 = @floatFromInt(right_n);
        var dot: f64 = 0;
        var norm_l: f64 = 0;
        var norm_r: f64 = 0;
        for (0..mel_bands) |m| {
            const lv = (sums[i][m] - sums[lo][m]) / ln;
            const rv = (sums[hi][m] - sums[i + 1][m]) / rn;
            dot += lv * rv;
            norm_l += lv * lv;
            norm_r += rv * rv;
        }
        const denom = @sqrt(norm_l * norm_r);
        out[i] = if (denom > 1e-9) @floatCast(std.math.clamp(1.0 - dot / denom, 0.0, 2.0)) else 0;
    }
    return out;
}

/// A pause inside a stretch of speech: where the level dips between two
/// louder parts, as between two sentences or speakers said without a gap
/// long enough to split the stretch.
pub const Dip = struct {
    frame: usize,
    /// Duration the trough stays below half-depth, in milliseconds.
    width_ms: i64,
    /// dB under the lower of the peaks on either side.
    depth: f32,
    /// Level over the noise floor at the trough bottom, in dB.
    floor_snr: f32,
    /// Median F0 (Hz) before and after the dip (`0` when unvoiced).
    f0_before: f32,
    f0_after: f32,
    /// Pitch jump across the dip in semitones (`0` when either side lacks F0).
    delta_f0_st: f32,
    /// Spectral/timbre cosine distance (`1 - cos`, 0..2) across the dip.
    timbre_delta: f32,
    /// Composite split likelihood score (combines width, depth, floor, F0 & timbre jump).
    score: f32,
};

/// Dips at least this deep count.
pub const min_dip_db: f32 = 8;
/// The peaks and F0/timbre around a dip are looked for within ±400 ms; dips
/// closer than 150 ms to a higher-scoring one are left out.
const dip_reach = 40;
const dip_spacing = 15;

/// The dips of frames `[first, end)` of `over` ([`levelOverFloor`]), in order.
/// Flat-bottom pauses are centred on the plateau rather than biased to its edge.
/// Owned by `gpa`.
pub fn dips(gpa: Allocator, frames: []const Frame, over: []const f32, first: usize, end: usize) Allocator.Error![]Dip {
    if (end <= first + 2) return gpa.alloc(Dip, 0);
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const temp = scratch.allocator();

    var candidates: std.ArrayList(Dip) = .empty;
    var i = first + 1;
    while (i + 1 < end) {
        if (over[i] <= over[i - 1]) {
            var j = i;
            while (j + 1 < end and over[j + 1] == over[i]) j += 1;
            if (j + 1 < end and over[j] < over[j + 1]) {
                const left = std.mem.max(f32, over[@max(first, i -| dip_reach)..i]);
                const right = std.mem.max(f32, over[j + 1 .. @min(end, j + dip_reach + 1)]);
                const peak = @min(left, right);
                const bottom = over[i];
                const depth = peak - bottom;
                if (depth >= min_dip_db) {
                    const mid = (i + j) / 2;
                    const half_lvl = peak - depth * 0.5;
                    var wl = i;
                    while (wl > first and over[wl - 1] <= half_lvl) wl -= 1;
                    var wr = j;
                    while (wr + 1 < end and over[wr + 1] <= half_lvl) wr += 1;
                    const width_ms: i64 = @as(i64, @intCast(wr - wl + 1)) * hop_ms;

                    const f0_before = try medianF0(temp, frames[@max(first, i -| dip_reach)..i]);
                    const f0_after = try medianF0(temp, frames[j + 1 .. @min(end, j + dip_reach + 1)]);
                    const delta_f0_st: f32 = if (f0_before > 0 and f0_after > 0)
                        @floatCast(@abs(12.0 * std.math.log2(@as(f64, f0_after) / @as(f64, f0_before))))
                    else
                        0;
                    const td = melDistance(
                        frames[@max(first, i -| dip_reach)..i],
                        over[@max(first, i -| dip_reach)..i],
                        frames[j + 1 .. @min(end, j + dip_reach + 1)],
                        over[j + 1 .. @min(end, j + dip_reach + 1)],
                    );
                    const score = dipScore(width_ms, depth, bottom, delta_f0_st, td);
                    try candidates.append(temp, .{
                        .frame = mid,
                        .width_ms = width_ms,
                        .depth = depth,
                        .floor_snr = bottom,
                        .f0_before = f0_before,
                        .f0_after = f0_after,
                        .delta_f0_st = delta_f0_st,
                        .timbre_delta = td,
                        .score = score,
                    });
                }
            }
            i = j + 1;
        } else {
            i += 1;
        }
    }

    // Highest boundary score first, then keep those far enough apart.
    std.mem.sort(Dip, candidates.items, {}, struct {
        fn stronger(_: void, a: Dip, b: Dip) bool {
            return a.score > b.score;
        }
    }.stronger);
    var kept: std.ArrayList(Dip) = .empty;
    errdefer kept.deinit(gpa);
    for (candidates.items) |candidate| {
        for (kept.items) |dip| {
            if (@max(dip.frame, candidate.frame) - @min(dip.frame, candidate.frame) < dip_spacing) break;
        } else try kept.append(gpa, candidate);
    }
    std.mem.sort(Dip, kept.items, {}, struct {
        fn earlier(_: void, a: Dip, b: Dip) bool {
            return a.frame < b.frame;
        }
    }.earlier);
    return kept.toOwnedSlice(gpa);
}

fn dipScore(width_ms: i64, depth: f32, floor_snr: f32, delta_f0_st: f32, timbre_delta: f32) f32 {
    const w: f32 = @floatFromInt(@min(width_ms, 300));
    return w / 30.0 +
        depth * 0.2 +
        @max(@as(f32, 0), 10.0 - floor_snr) * 0.4 +
        @min(delta_f0_st, 12.0) * 0.4 +
        @min(timbre_delta, 1.5) * 3.5;
}

fn medianF0(arena: Allocator, slice: []const Frame) Allocator.Error!f32 {
    var vals: std.ArrayList(f32) = .empty;
    for (slice) |frame| {
        if (frame.f0_hz > 0) try vals.append(arena, frame.f0_hz);
    }
    if (vals.items.len < 3) return 0;
    std.mem.sort(f32, vals.items, {}, std.sort.asc(f32));
    return vals.items[vals.items.len / 2];
}

fn melDistance(left_f: []const Frame, left_o: []const f32, right_f: []const Frame, right_o: []const f32) f32 {
    var l_sum: [mel_bands]f64 = @splat(0);
    var l_n: usize = 0;
    for (left_f, left_o) |f, o| {
        if (o > 6 and f.voicing >= 0.4) {
            for (0..mel_bands) |m| l_sum[m] += f.mel[m];
            l_n += 1;
        }
    }
    var r_sum: [mel_bands]f64 = @splat(0);
    var r_n: usize = 0;
    for (right_f, right_o) |f, o| {
        if (o > 6 and f.voicing >= 0.4) {
            for (0..mel_bands) |m| r_sum[m] += f.mel[m];
            r_n += 1;
        }
    }
    if (l_n < 3 or r_n < 3) return 0;
    const lf: f64 = @floatFromInt(l_n);
    const rf: f64 = @floatFromInt(r_n);
    var dot: f64 = 0;
    var norm_l: f64 = 0;
    var norm_r: f64 = 0;
    for (0..mel_bands) |m| {
        const lv = l_sum[m] / lf;
        const rv = r_sum[m] / rf;
        dot += lv * rv;
        norm_l += lv * lv;
        norm_r += rv * rv;
    }
    const denom = @sqrt(norm_l * norm_r);
    return if (denom > 1e-9) @floatCast(std.math.clamp(1.0 - dot / denom, 0.0, 2.0)) else 0;
}

/// The noise floor of every frame: the quietest 210 ms within ±3 s, smoothed
/// over ±0.5 s.
fn noiseFloor(arena: Allocator, levels: []const f32) Allocator.Error![]f32 {
    const lowest = try arena.alloc(f32, levels.len);
    try slidingMin(arena, try movingPowerDb(arena, levels, slow_radius), floor_radius, lowest);
    return movingMean(arena, lowest, floor_smooth_radius);
}

/// The statistics of frames `[first, end)`.
fn measure(arena: Allocator, frames: []const Frame, floor: []const f32, peaks: []const usize, first: usize, end: usize) Allocator.Error!Segment {
    var voiced: usize = 0;
    var level: f64 = 0;
    var snr: f64 = 0;
    var centroid: f64 = 0;
    var cr_sum: f64 = 0;
    var cr_n: usize = 0;
    for (frames[first..end], floor[first..end]) |frame, frame_floor| {
        if (frame.voicing >= voiced_threshold) voiced += 1;
        level += frame.level;
        snr += frame.level - frame_floor;
        centroid += frame.centroid_hz;
        if (frame.center_ratio) |cr| {
            cr_sum += cr;
            cr_n += 1;
        }
    }
    const len: f64 = @floatFromInt(end - first);
    const fraction: f32 = @floatCast(@as(f64, @floatFromInt(voiced)) / len);
    var syllables: u32 = 0;
    for (peaks) |p| {
        if (p >= first and p < end) syllables += 1;
    }
    return .{
        .first = first,
        .end = end,
        .kind = .noise,
        .voiced = fraction,
        .snr = @floatCast(snr / len),
        .level = @floatCast(level / len),
        .f0_hz = try medianF0(arena, frames[first..end]),
        .center_ratio = if (cr_n > 0) @floatCast(cr_sum / @as(f64, @floatFromInt(cr_n))) else null,
        .centroid_hz = @floatCast(centroid / len),
        .syllables = syllables,
    };
}

fn dbToPower(db: f32) f64 {
    return std.math.pow(f64, 10, @as(f64, db) / 10.0);
}

/// The mean of `values` over `±radius` frames (fewer at the ends).
fn movingMean(arena: Allocator, values: []const f32, radius: usize) Allocator.Error![]f32 {
    const prefix = try prefixSums(arena, values, null);
    const out = try arena.alloc(f32, values.len);
    for (out, 0..) |*slot, i| slot.* = @floatCast(windowMean(prefix, i, radius));
    return out;
}

/// The level (dB) of the mean power of the levels `levels` over `±radius`
/// frames.
fn movingPowerDb(arena: Allocator, levels: []const f32, radius: usize) Allocator.Error![]f32 {
    const prefix = try prefixSums(arena, levels, dbToPower);
    const out = try arena.alloc(f32, levels.len);
    for (out, 0..) |*slot, i| {
        const mean = windowMean(prefix, i, radius);
        slot.* = if (mean > 1e-10) @floatCast(10.0 * std.math.log10(mean)) else silence_db;
    }
    return out;
}

fn prefixSums(arena: Allocator, values: []const f32, comptime map: ?fn (f32) f64) Allocator.Error![]f64 {
    const prefix = try arena.alloc(f64, values.len + 1);
    prefix[0] = 0;
    for (values, 0..) |value, i| prefix[i + 1] = prefix[i] + if (map) |f| f(value) else value;
    return prefix;
}

fn windowMean(prefix: []const f64, i: usize, radius: usize) f64 {
    const lo = i -| radius;
    const hi = @min(prefix.len - 1, i + radius + 1);
    return (prefix[hi] - prefix[lo]) / @as(f64, @floatFromInt(hi - lo));
}

/// `out[i] = min(values[i - radius ..= i + radius])`, with a monotonic queue.
fn slidingMin(gpa: Allocator, values: []const f32, radius: usize, out: []f32) Allocator.Error!void {
    const queue = try gpa.alloc(usize, values.len);
    defer gpa.free(queue);
    var head: usize = 0;
    var tail: usize = 0;
    var next: usize = 0;
    for (out, 0..) |*slot, i| {
        const hi = @min(values.len, i + radius + 1);
        while (next < hi) : (next += 1) {
            while (tail > head and values[queue[tail - 1]] >= values[next]) tail -= 1;
            queue[tail] = next;
            tail += 1;
        }
        while (queue[head] + radius < i) head += 1;
        slot.* = values[queue[head]];
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;
const test_rate = 16000;

/// Deterministic white noise at `db` dBFS RMS.
fn addNoise(samples: []f32, db: f64, seed: u64) void {
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    const amplitude = std.math.pow(f64, 10, db / 20.0) * @sqrt(3.0);
    for (samples) |*slot| slot.* += @floatCast((random.float(f64) * 2 - 1) * amplitude);
}

/// A vowel-like tone at fundamental `pitch_hz` between `from_ms` and `to_ms`.
fn addTone(samples: []f32, from_ms: usize, to_ms: usize, pitch_hz: f64, db: f64) void {
    const amplitude = std.math.pow(f64, 10, db / 20.0) * std.math.sqrt2;
    for (from_ms * test_rate / 1000..to_ms * test_rate / 1000) |n| {
        const t = @as(f64, @floatFromInt(n)) / test_rate;
        var value: f64 = 0;
        var harmonic: f64 = 1;
        while (harmonic * pitch_hz <= 3000) : (harmonic += 1) {
            value += @sin(2 * std.math.pi * pitch_hz * harmonic * t) / harmonic;
        }
        samples[n] += @floatCast(value * amplitude);
    }
}

fn addVowel(samples: []f32, from_ms: usize, to_ms: usize, db: f64) void {
    addTone(samples, from_ms, to_ms, 150, db);
}

/// Every frame of `samples`, 10 ms apart from the first sample.
fn analyzeAll(samples: []const f32) ![]Frame {
    var analyzer = try Analyzer.init(testing.allocator, test_rate);
    defer analyzer.deinit();
    const frame_samples: usize = test_rate * hop_ms / 1000;
    const frames = try testing.allocator.alloc(Frame, samples.len / frame_samples);
    errdefer testing.allocator.free(frames);
    for (frames, 0..) |*frame, i| frame.* = analyzer.frameAt(samples, @intCast(i * frame_samples));
    return frames;
}

/// Speech found at `from_ms ..< to_ms`, give or take `tolerance` ms.
fn expectSpeech(segments: []const Segment, from_ms: usize, to_ms: usize, tolerance: u64) !void {
    for (segments) |segment| {
        if (segment.kind != .speech) continue;
        const first_ms = segment.first * hop_ms;
        const end_ms = segment.end * hop_ms;
        if (end_ms <= from_ms or first_ms >= to_ms) continue;
        if (@abs(@as(i64, @intCast(first_ms)) - @as(i64, @intCast(from_ms))) <= tolerance and
            @abs(@as(i64, @intCast(end_ms)) - @as(i64, @intCast(to_ms))) <= tolerance) return;
        std.debug.print("speech at {d}..{d} ms found at {d}..{d} ms\n", .{ from_ms, to_ms, first_ms, end_ms });
        return error.TestUnexpectedResult;
    }
    std.debug.print("no speech found at {d}..{d} ms\n", .{ from_ms, to_ms });
    return error.TestUnexpectedResult;
}

fn speechCount(segments: []const Segment) usize {
    var total: usize = 0;
    for (segments) |segment| total += @intFromBool(segment.kind == .speech);
    return total;
}

test "a voice and a noise burst are told apart and F0 matches pitch" {
    const samples = try testing.allocator.alloc(f32, 8 * test_rate);
    defer testing.allocator.free(samples);
    @memset(samples, 0);
    addNoise(samples, -50, 1);
    addTone(samples, 1000, 2000, 140, -24);
    addTone(samples, 3500, 4200, 280, -24);
    addNoise(samples[5500 * test_rate / 1000 .. 5800 * test_rate / 1000], -20, 2);

    const frames = try analyzeAll(samples);
    defer testing.allocator.free(frames);
    try testing.expect(frames[150].voicing >= voiced_threshold);
    try testing.expectApproxEqAbs(@as(f32, 140), frames[150].f0_hz, 5);
    try testing.expectApproxEqAbs(@as(f32, 280), frames[385].f0_hz, 8);
    try testing.expect(frames[565].voicing < voiced_threshold);
    try testing.expectEqual(@as(f32, 0), frames[565].f0_hz);

    const segments = try detect(testing.allocator, frames, .{});
    defer testing.allocator.free(segments);
    try testing.expectEqual(@as(usize, 2), speechCount(segments));
    try expectSpeech(segments, 1000, 2000, 40);
    try expectSpeech(segments, 3500, 4200, 40);
    var slam = false;
    for (segments) |segment| {
        if (segment.kind == .noise and segment.first * hop_ms < 5800 and segment.end * hop_ms > 5500) slam = true;
    }
    try testing.expect(slam);
}

test "a loud background raises the floor instead of passing for speech" {
    const samples = try testing.allocator.alloc(f32, 12 * test_rate);
    defer testing.allocator.free(samples);
    @memset(samples, 0);
    addNoise(samples[0 .. 4 * test_rate], -55, 3);
    addNoise(samples[4 * test_rate ..], -30, 4);
    addVowel(samples, 1500, 2500, -30);
    addVowel(samples, 8000, 9500, -22);

    const frames = try analyzeAll(samples);
    defer testing.allocator.free(frames);
    const segments = try detect(testing.allocator, frames, .{});
    defer testing.allocator.free(segments);
    try testing.expectEqual(@as(usize, 2), speechCount(segments));
    try expectSpeech(segments, 1500, 2500, 40);
    try expectSpeech(segments, 8000, 9500, 100);
}

test "short pauses join speech and dips report centred time, width and pitch shift" {
    const samples = try testing.allocator.alloc(f32, 5 * test_rate);
    defer testing.allocator.free(samples);
    @memset(samples, 0);
    addNoise(samples, -60, 5);
    // Male voice (130 Hz) then female voice (260 Hz) separated by a 100 ms gap.
    addTone(samples, 1000, 1600, 130, -25);
    addTone(samples, 1700, 2300, 260, -25);
    addTone(samples, 3000, 3600, 150, -25);

    const frames = try analyzeAll(samples);
    defer testing.allocator.free(frames);
    const joined = try detect(testing.allocator, frames, .{});
    defer testing.allocator.free(joined);
    try testing.expectEqual(@as(usize, 2), speechCount(joined));
    try expectSpeech(joined, 1000, 2300, 40);

    const over = try levelOverFloor(testing.allocator, frames);
    defer testing.allocator.free(over);
    const sentence = for (joined) |segment| {
        if (segment.kind == .speech) break segment;
    } else return error.TestUnexpectedResult;
    const pauses = try dips(testing.allocator, frames, over, sentence.first, sentence.end);
    defer testing.allocator.free(pauses);
    try testing.expectEqual(@as(usize, 1), pauses.len);
    try testing.expect(@abs(@as(i64, @intCast(pauses[0].frame * hop_ms)) - 1650) <= 30);
    try testing.expect(pauses[0].width_ms >= 50);
    try testing.expectApproxEqAbs(@as(f32, 12.0), pauses[0].delta_f0_st, 1.0);

    const apart = try detect(testing.allocator, frames, .{ .min_gap_ms = 10 });
    defer testing.allocator.free(apart);
    try testing.expectEqual(@as(usize, 3), speechCount(apart));
}

test "lowering threshold never loses detected speech and spatial gate separates BGM and vocal cries" {
    // 600 frames = 6 s: speech at 100..150 surrounded by long unvoiced noise at 150..350,
    // side-heavy BGM at 400..460, and a centre-dominant unvoiced vocal cry at 500..540.
    var frames: [600]Frame = undefined;
    for (&frames, 0..) |*f, i| {
        f.* = .{ .level = -55, .voicing = 0, .centroid_hz = 1200, .center_ratio = 0 };
        if (i >= 100 and i < 150) {
            f.level = -25 + @as(f32, if (i % 6 < 3) 4 else -4);
            f.voicing = 0.85;
            f.f0_hz = 180;
            f.center_ratio = 10;
        } else if (i >= 150 and i < 350) {
            // Unvoiced rustle sitting 5 dB over floor: merges into cand at th=4, not th=6.
            f.level = -50 + @as(f32, if (i % 4 < 2) 3 else -3);
            f.voicing = 0.05;
            f.center_ratio = 0;
        } else if (i >= 400 and i < 460) {
            // Side-heavy BGM: voiced and loud, but negative center_ratio.
            f.level = -25 + @as(f32, if (i % 6 < 3) 4 else -4);
            f.voicing = 0.9;
            f.f0_hz = 220;
            f.center_ratio = -6;
        } else if (i >= 500 and i < 540) {
            // Unvoiced vocal cry: loud, strong center dominance, vocal centroid.
            f.level = -25 + @as(f32, if (i % 4 < 2) 4 else -4);
            f.voicing = 0.05;
            f.centroid_hz = 1800;
            f.center_ratio = 12;
        }
    }

    const at6 = try detect(testing.allocator, &frames, .{ .threshold = 6 });
    defer testing.allocator.free(at6);
    const at4 = try detect(testing.allocator, &frames, .{ .threshold = 4 });
    defer testing.allocator.free(at4);

    // Every speech frame at th=6 must still be speech at th=4 (strict monotonicity).
    try testing.expectEqual(@as(usize, 1), speechCount(at6));
    try testing.expectEqual(@as(usize, 1), speechCount(at4));
    for (at6) |seg| {
        if (seg.kind != .speech) continue;
        for (seg.first..seg.end) |idx| {
            var covered = false;
            for (at4) |other| {
                if (other.kind == .speech and idx >= other.first and idx < other.end) covered = true;
            }
            try testing.expect(covered);
        }
    }

    // Side-heavy BGM (400..460) must be excluded; vocal cry (500..540) classified as .vocal.
    var saw_vocal = false;
    for (at6) |seg| {
        try testing.expect(!(seg.first < 460 and seg.end > 400));
        if (seg.kind == .vocal and seg.first < 540 and seg.end > 500) saw_vocal = true;
    }
    try testing.expect(saw_vocal);
}

test "bandpass keeps speech band and rejects sub-bass and ultra-high tones" {
    var bp = Bandpass.init(16000);
    var pass_pow: f64 = 0;
    var sub_pow: f64 = 0;
    for (0..1600) |n| {
        const t = @as(f64, @floatFromInt(n)) / 16000.0;
        const y = bp.step(@floatCast(@sin(2.0 * std.math.pi * 1000.0 * t)));
        if (n >= 400) pass_pow += @as(f64, y) * y;
    }
    bp.reset();
    for (0..1600) |n| {
        const t = @as(f64, @floatFromInt(n)) / 16000.0;
        const y = bp.step(@floatCast(@sin(2.0 * std.math.pi * 50.0 * t)));
        if (n >= 400) sub_pow += @as(f64, y) * y;
    }
    try testing.expect(pass_pow > sub_pow * 100.0);
}

test "sliding minimum" {
    const values = [_]f32{ 5, 3, 4, 8, 1, 9, 7, 6 };
    var out: [values.len]f32 = undefined;
    try slidingMin(testing.allocator, &values, 1, &out);
    try testing.expectEqualSlices(f32, &.{ 3, 3, 3, 1, 1, 1, 6, 6 }, &out);
}
