//! The master stage of a song: gain, DC block, compressor, the live low-pass
//! and high-pass, then the limiter. Walzer's order.
const std = @import("std");
const dsp = @import("dsp.zig");

pub const Settings = struct {
    gain: f32 = 1,
    dc_hz: f32 = 0,
    ceiling_db: f32 = 0,
    soft_limit: bool = false,
    compressor: bool = false,
    comp_threshold: f32 = 0,
    comp_ratio: f32 = 1,
    comp_knee: f32 = 0,
    comp_attack: f32 = 0.01,
    comp_release: f32 = 0.1,
    comp_makeup: f32 = 0,
};

/// The live filter of one render chunk: one-pole coefficients to move
/// toward, and how fast.
pub const LiveFilter = struct {
    lowpass: f32,
    highpass: f32,
    smooth: f32,

    pub fn init(lowpass_hz: f32, highpass_hz: f32, smooth: f32, sr: f32) LiveFilter {
        return .{
            .lowpass = lowpassCoefficient(lowpass_hz, sr),
            .highpass = highpassCoefficient(highpass_hz, sr),
            .smooth = smooth,
        };
    }
};

pub const Master = struct {
    settings: Settings = .{},
    comp_gain: f32 = 1,
    dc_l: f32 = 0,
    dc_r: f32 = 0,
    filter_lp_coef: f32 = 1,
    filter_hp_coef: f32 = 0,
    filter_lp_l: f32 = 0,
    filter_lp_r: f32 = 0,
    filter_hp_l: f32 = 0,
    filter_hp_r: f32 = 0,

    pub fn tick(self: *Master, mix: [2]f32, live: LiveFilter, sr: f32) [2]f32 {
        const set = &self.settings;
        var left = mix[0] * set.gain;
        var right = mix[1] * set.gain;
        if (set.dc_hz > 0) {
            const dc = 1 - @exp(-2 * std.math.pi * set.dc_hz / sr);
            self.dc_l += (left - self.dc_l) * dc;
            self.dc_r += (right - self.dc_r) * dc;
            left -= self.dc_l;
            right -= self.dc_r;
        }

        if (set.compressor) {
            const level = @max(@abs(left), @abs(right));
            if (level > 0.000001) {
                const level_db = 20 * @log(level) / 2.302585093;
                const over = level_db - set.comp_threshold;
                var target: f32 = 1;
                if (over > -set.comp_knee * 0.5) {
                    const reduction = if (over < set.comp_knee * 0.5)
                        (over + set.comp_knee * 0.5) * (over + set.comp_knee * 0.5) /
                            (2 * set.comp_knee) * (1 - 1 / set.comp_ratio)
                    else
                        over * (1 - 1 / set.comp_ratio);
                    target = std.math.pow(f32, 10, -reduction / 20);
                }
                const coef = if (target < self.comp_gain)
                    1 - @exp(-1 / (@max(0.0001, set.comp_attack) * sr))
                else
                    1 - @exp(-1 / (@max(0.0001, set.comp_release) * sr));
                self.comp_gain += (target - self.comp_gain) * coef;
            } else {
                const coef = 1 - @exp(-1 / (@max(0.0001, set.comp_release) * sr));
                self.comp_gain += (1 - self.comp_gain) * coef;
            }
            left *= self.comp_gain * std.math.pow(f32, 10, set.comp_makeup / 20);
            right *= self.comp_gain * std.math.pow(f32, 10, set.comp_makeup / 20);
        }

        self.filter_lp_coef += (live.lowpass - self.filter_lp_coef) * live.smooth;
        self.filter_hp_coef += (live.highpass - self.filter_hp_coef) * live.smooth;
        self.filter_lp_l += (left - self.filter_lp_l) * self.filter_lp_coef;
        self.filter_lp_r += (right - self.filter_lp_r) * self.filter_lp_coef;
        left = self.filter_lp_l;
        right = self.filter_lp_r;
        self.filter_hp_l += (left - self.filter_hp_l) * self.filter_hp_coef;
        self.filter_hp_r += (right - self.filter_hp_r) * self.filter_hp_coef;
        left -= self.filter_hp_l;
        right -= self.filter_hp_r;

        if (set.soft_limit) {
            const ceiling = std.math.pow(f32, 10, set.ceiling_db / 20);
            left = softLimit(left, ceiling);
            right = softLimit(right, ceiling);
        } else {
            left = dsp.clamp(left, -1, 1);
            right = dsp.clamp(right, -1, 1);
        }
        return .{ left, right };
    }
};

fn lowpassCoefficient(hz: f32, sr: f32) f32 {
    if (hz <= 0 or hz >= 20000 or hz >= sr * 0.4) return 1;
    return 1 - @exp(-2 * std.math.pi * hz / sr);
}

fn highpassCoefficient(hz: f32, sr: f32) f32 {
    if (hz <= 0) return 0;
    if (hz >= sr * 0.4) return 1;
    return 1 - @exp(-2 * std.math.pi * hz / sr);
}

fn softLimit(x: f32, ceiling: f32) f32 {
    const knee = ceiling * 0.5;
    const magnitude = @abs(x);
    if (magnitude <= knee) return x;
    const room = ceiling - knee;
    const shaped = knee + room * std.math.tanh((magnitude - knee) / room);
    return if (x < 0) -shaped else shaped;
}

test "soft limiter is transparent below its knee" {
    try std.testing.expectEqual(@as(f32, 0.2), softLimit(0.2, 0.9));
    try std.testing.expect(softLimit(2.0, 0.9) <= 0.9);
    try std.testing.expect(softLimit(-2.0, 0.9) >= -0.9);
}
