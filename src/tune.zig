// tune: a tiny, device-free walzer score player.
//
// The public ABI is in include/tune.h. This file has no file I/O and no JSON
// parser. A .tune file is a header, fixed-size tables and PCM. The caller keeps
// the file bytes alive for the life of the engine.
const std = @import("std");

const HEADER_SIZE: usize = 128;
const TRACK_SIZE: usize = 8;
const EVENT_SIZE: usize = 212;
const ASSET_SIZE: usize = 32;
const VERSION: u16 = 6;
const FLAG_LOOP: u16 = 1;
const FLAG_SOFT_LIMIT: u16 = 2;
const FLAG_COMPRESSOR: u16 = 4;
const FLAG_BANK: u16 = 8;
const ASSET_IN_BANK: u8 = 1;
const BANK_HEADER_SIZE: usize = 32;
const BANK_ASSET_SIZE: usize = 32;
const BANK_VERSION: u16 = 1;
const MAX_BANK_ASSETS: usize = 4096;
const MAX_VOICES: usize = 64;
const MAX_TRACKS: usize = 32;
const MAX_ASSETS: usize = 256;
const MAX_EVENTS: usize = 100_000;
const NO_SAMPLE: u16 = 0xffff;
const KIND_SAMPLE: u8 = 5;
const KIND_PINK: u8 = 6;
const DELAY_LEN: usize = 96_000; // 2 s at 48 kHz
const CHORUS_LEN: usize = 8192;
const PREDELAY_LEN: usize = 9600;
const REVERB_LEN: usize = 2048;
// The room runs at 48 kHz: the file rate and the packer rate. Frame counts are
// fixed, not scaled.
const ROOM_COMBS = [4]usize{ 1116, 1188, 1277, 1356 };
const ROOM_ALLPASSES = [2]usize{ 556, 441 };
const ROOM_WET: f32 = 0.33;
const ROOM_DAMP_SCALE: f32 = 4;

const PhaserState = struct {
    x: [4]f32 = .{ 0, 0, 0, 0 },
    y: [4]f32 = .{ 0, 0, 0, 0 },
};

const Voice = struct {
    active: bool = false,
    kind: u8 = 0,
    flags: u8 = 0,
    track: u16 = 0,
    sample_index: u16 = NO_SAMPLE,
    note: f32 = 60,
    root: f32 = 48,
    gain: f32 = 0.8,
    pan: f32 = 0,
    attack: f32 = 0.001,
    decay: f32 = 0.001,
    sustain: f32 = 1,
    release: f32 = 0.01,
    cutoff: f32 = 0,
    highpass: f32 = 0,
    lp_env: f32 = 0,
    lp_attack: f32 = 0.001,
    lp_decay: f32 = 0.001,
    lp_sustain: f32 = 1,
    lp_release: f32 = 0.01,
    fm_amount: f32 = 0,
    fm_ratio: f32 = 1,
    fm_attack: f32 = 0.001,
    fm_decay: f32 = 0.001,
    fm_sustain: f32 = 1,
    fm_release: f32 = 0,
    pitch_env: f32 = 0,
    pitch_attack: f32 = 0.001,
    pitch_decay: f32 = 0.001,
    pitch_sustain: f32 = 1,
    pitch_release: f32 = 0,
    pitch_anchor: f32 = 0,
    shape: f32 = 0,
    chorus: f32 = 0,
    room_send: f32 = 0,
    delay_send: f32 = 0,
    unison: u8 = 1,
    detune: f32 = 0,
    spread: f32 = 0,
    speed: f32 = 1,
    vib_hz: f32 = 0,
    vib_depth: f32 = 0,
    triode: f32 = 0,
    vib_phase: f32 = 0,
    tremolo_hz: f32 = 0,
    tremolo_depth: f32 = 0,
    tremolo_phase: f32 = 0.25,
    phaser_center: f32 = 0,
    phaser_rate: f32 = 0,
    phaser_depth: f32 = 0,
    phaser_sweep: f32 = 0,
    phaser_phase: f32 = 0,
    phaser_coef: f32 = 0,
    phaser_tick: u8 = 0,
    phaser_state: [2]PhaserState = .{ .{}, .{} },
    reverse: bool = false,
    begin: f32 = 0,
    end: f32 = 1,
    loop_start: f32 = 0,
    loop_end: f32 = 0,
    region_start: f64 = 0,
    region_end: f64 = 1,
    loop_start_frames: f64 = 0,
    loop_end_frames: f64 = 0,
    pink: [3]f32 = .{ 0, 0, 0 },
    rng: u32 = 1,
    gate: u32 = 1,
    age: u64 = 0,
    seq: u64 = 0,
    sample_pos: f64 = 0,
    sample_step: f64 = 1,
    base_freq: f32 = 440,
    phases: [8]f32 = [8]f32{ 0, 0, 0, 0, 0, 0, 0, 0 },
    fm_phase: f32 = 0,
    // Two-pole state-variable filters, one state pair per channel, as in walzer.
    lp_coef: SvfCoef = .{},
    hp_coef: SvfCoef = .{},
    lp_state: [2][2]f32 = .{ .{ 0, 0 }, .{ 0, 0 } },
    hp_state: [2][2]f32 = .{ .{ 0, 0 }, .{ 0, 0 } },
    filter_tick: u8 = 0,
    filter_kind: u8 = 0,
    pitch_curved: bool = false,
    ladder_coef: LadderCoef = .{},
    ladders: [2]Ladder = .{ .{}, .{} },
};

const Event = struct {
    start: u32,
    dur: u32,
    track: u16,
    kind: u8,
    flags: u8,
    note: f32,
    gain: f32,
    pan: f32,
    attack: f32,
    decay: f32,
    sustain: f32,
    release: f32,
    cutoff: f32,
    highpass: f32,
    lp_env: f32,
    lp_attack: f32,
    lp_decay: f32,
    lp_sustain: f32,
    lp_release: f32,
    fm_amount: f32,
    fm_ratio: f32,
    fm_attack: f32,
    fm_decay: f32,
    fm_sustain: f32,
    fm_release: f32,
    pitch_env: f32,
    pitch_attack: f32,
    pitch_decay: f32,
    pitch_sustain: f32,
    pitch_release: f32,
    pitch_anchor: f32,
    filter_kind: u8,
    pitch_curve: f32,
    shape: f32,
    chorus: f32,
    room_send: f32,
    delay_send: f32,
    sample_index: u16,
    unison: u8,
    detune: f32,
    spread: f32,
    root: f32,
    speed: f32,
    vib_hz: f32,
    vib_depth: f32,
    triode: f32,
    begin: f32,
    end: f32,
    loop_start: f32,
    loop_end: f32,
    phaser_center: f32,
    phaser_rate: f32,
    phaser_depth: f32,
    phaser_sweep: f32,
    tremolo_hz: f32,
    tremolo_depth: f32,
};

const Asset = struct {
    sample_rate: u32,
    frames: u32,
    channels: u16,
    flags: u8,
    pcm_offset: u32,
    pcm_bytes: u32,
    content_id: u32,
};

const Bank = struct {
    table: []const u8,
    pcm: []const u8,
};

const Header = struct {
    sample_rate: u32,
    loop_frames: u32,
    tail_frames: u32,
    track_count: u16,
    flags: u16,
    event_count: u32,
    asset_count: u16,
    max_voices: u16,
    pcm_offset: u32,
    pcm_bytes: u32,
    track_offset: u32,
    event_offset: u32,
    asset_offset: u32,
    total_size: u32,
    master_gain: f32,
    master_dc: f32,
    master_ceiling_db: f32,
    comp_threshold: f32,
    comp_ratio: f32,
    comp_knee: f32,
    comp_attack: f32,
    comp_release: f32,
    comp_makeup: f32,
    delay_time: f32,
    delay_feedback: f32,
    room_size: f32,
    room_lp: f32,
    room_dim: f32,
    room_predelay: f32,
    room_fade: f32,
};

pub const Tune = struct {
    sample_rate: u32,
    data: []const u8 = &.{},
    tracks: []const u8 = &.{},
    events: []const u8 = &.{},
    assets: []const u8 = &.{},
    pcm: []const u8 = &.{},
    // The shared sample bank, set by setBank and kept across load and reset.
    bank_table: []const u8 = &.{},
    bank_pcm: []const u8 = &.{},
    loop_frames: u32 = 1,
    tail_frames: u32 = 0,
    track_count: u16 = 0,
    event_count: u32 = 0,
    asset_count: u16 = 0,
    max_voices: u16 = MAX_VOICES,
    looping: bool = false,
    soft_limit: bool = false,
    compressor: bool = false,
    master_gain: f32 = 1,
    master_dc_hz: f32 = 0,
    master_ceiling_db: f32 = 0,
    comp_threshold: f32 = 0,
    comp_ratio: f32 = 1,
    comp_knee: f32 = 0,
    comp_attack: f32 = 0.01,
    comp_release: f32 = 0.1,
    comp_makeup: f32 = 0,
    comp_gain: f32 = 1,
    delay_time: f32 = 0,
    delay_feedback: f32 = 0,
    room_size: f32 = 0,
    room_lp: f32 = 20000,
    room_dim: f32 = 20000,
    room_predelay: f32 = 0,
    room_fade: f32 = 0,
    pos: u32 = 0,
    pass: u32 = 0,
    event_cursor: u32 = 0,
    tail_elapsed: u32 = 0,
    finished: bool = false,
    stopped: bool = false,
    intensity: f32 = 0.7,
    intensity_target: std.atomic.Value(u32) = std.atomic.Value(u32).init(
        @as(u32, @bitCast(@as(f32, 0.7))),
    ),
    filter_lowpass_target: std.atomic.Value(u32) = std.atomic.Value(u32).init(
        @as(u32, @bitCast(@as(f32, 20000))),
    ),
    filter_highpass_target: std.atomic.Value(u32) = std.atomic.Value(u32).init(
        @as(u32, @bitCast(@as(f32, 0))),
    ),
    filter_lp_coef: f32 = 1,
    filter_hp_coef: f32 = 0,
    filter_lp_l: f32 = 0,
    filter_lp_r: f32 = 0,
    filter_hp_l: f32 = 0,
    filter_hp_r: f32 = 0,
    finished_flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    track_gain: [MAX_TRACKS]f32 = std.mem.zeroes([MAX_TRACKS]f32),
    voices: [MAX_VOICES]Voice = @splat(Voice{}),
    active: u32 = 0,
    next_seq: u64 = 1,
    dc_l: f32 = 0,
    dc_r: f32 = 0,
    delay_l: [DELAY_LEN]f32 = std.mem.zeroes([DELAY_LEN]f32),
    delay_r: [DELAY_LEN]f32 = std.mem.zeroes([DELAY_LEN]f32),
    delay_write: usize = 0,
    chorus_buf: [CHORUS_LEN]f32 = std.mem.zeroes([CHORUS_LEN]f32),
    chorus_write: usize = 0,
    chorus_phase: f32 = 0,
    predelay_l: [PREDELAY_LEN]f32 = std.mem.zeroes([PREDELAY_LEN]f32),
    predelay_r: [PREDELAY_LEN]f32 = std.mem.zeroes([PREDELAY_LEN]f32),
    predelay_write: usize = 0,
    rev_l: [4][REVERB_LEN]f32 = std.mem.zeroes([4][REVERB_LEN]f32),
    rev_r: [4][REVERB_LEN]f32 = std.mem.zeroes([4][REVERB_LEN]f32),
    rev_idx_l: [4]usize = std.mem.zeroes([4]usize),
    rev_idx_r: [4]usize = std.mem.zeroes([4]usize),
    rev_damp_l: [4]f32 = std.mem.zeroes([4]f32),
    rev_damp_r: [4]f32 = std.mem.zeroes([4]f32),
    rev_ap_l: [2][REVERB_LEN]f32 = std.mem.zeroes([2][REVERB_LEN]f32),
    rev_ap_r: [2][REVERB_LEN]f32 = std.mem.zeroes([2][REVERB_LEN]f32),
    rev_ap_idx_l: [2]usize = std.mem.zeroes([2]usize),
    rev_ap_idx_r: [2]usize = std.mem.zeroes([2]usize),
    rev_lp_l: f32 = 0,
    rev_lp_r: f32 = 0,
    error_buf: [192]u8 = std.mem.zeroes([192]u8),
    error_len: usize = 0,

    pub fn create(sample_rate: u32) ?*Tune {
        if (sample_rate < 8000 or sample_rate > 192000) return null;
        const tune = std.heap.page_allocator.create(Tune) catch return null;
        tune.* = .{ .sample_rate = sample_rate };
        tune.error_buf[0] = 0;
        return tune;
    }

    pub fn destroy(self: *Tune) void {
        std.heap.page_allocator.destroy(self);
    }

    pub fn setIntensity(self: *Tune, value: f32) void {
        if (!std.math.isFinite(value)) return;
        const target = clamp(value, 0, 1);
        self.intensity_target.store(@as(u32, @bitCast(target)), .release);
    }

    // A master low-pass and high-pass after the compressor. 20 kHz (or above
    // 40% of the sample rate) is an open low-pass; 0 Hz is an open high-pass.
    pub fn setFilter(self: *Tune, lowpass_hz: f32, highpass_hz: f32) void {
        if (!std.math.isFinite(lowpass_hz) or !std.math.isFinite(highpass_hz)) return;
        const nyquist = @as(f32, @floatFromInt(self.sample_rate)) * 0.5;
        const low = clamp(lowpass_hz, 0, nyquist);
        const high = clamp(highpass_hz, 0, nyquist);
        self.filter_lowpass_target.store(@as(u32, @bitCast(low)), .release);
        self.filter_highpass_target.store(@as(u32, @bitCast(high)), .release);
    }

    pub fn activeVoices(self: *const Tune) u32 {
        return self.active;
    }

    pub fn sampleRate(self: *const Tune) u32 {
        return self.sample_rate;
    }

    // Rebuild all scheduler, voice and effect state from the loaded blob.
    // The original file bytes must still be alive, as they must for the
    // lifetime of the engine.
    pub fn reset(self: *Tune) bool {
        const rate = self.sample_rate;
        const bytes = self.data;
        const bank_table = self.bank_table;
        const bank_pcm = self.bank_pcm;
        if (bytes.len == 0) {
            self.setError("no song loaded");
            return false;
        }
        self.* = .{ .sample_rate = rate, .bank_table = bank_table, .bank_pcm = bank_pcm };
        return self.loadMusic(bytes);
    }

    // A loaded song points into the file bytes and the bank. Changing the
    // bank under it would leave voices reading bytes that moved or are gone,
    // so a bank change unloads the song first.
    fn unload(self: *Tune) void {
        const rate = self.sample_rate;
        self.* = .{ .sample_rate = rate };
        self.stopped = true;
        self.error_len = 0;
        self.error_buf[0] = 0;
    }

    // A shared sample bank, the bytes of a .tunebank file. Songs that carry
    // only sample references read their PCM from it. The bytes must stay
    // alive while the song plays.
    pub fn setBank(self: *Tune, bytes: []const u8) bool {
        const bank = parseBank(bytes) orelse {
            self.setError("not a tune sample bank");
            return false;
        };
        self.unload();
        self.bank_table = bank.table;
        self.bank_pcm = bank.pcm;
        return true;
    }

    pub fn clearBank(self: *Tune) void {
        self.unload();
        self.bank_table = &.{};
        self.bank_pcm = &.{};
    }

    pub fn loopFrames(self: *const Tune) u32 {
        return self.loop_frames;
    }

    pub fn tailFrames(self: *const Tune) u32 {
        return self.tail_frames;
    }

    pub fn isLooping(self: *const Tune) bool {
        return self.looping;
    }

    pub fn errorText(self: *const Tune) []const u8 {
        return self.error_buf[0..self.error_len];
    }

    fn setError(self: *Tune, message: []const u8) void {
        const n = @min(message.len, self.error_buf.len - 1);
        @memcpy(self.error_buf[0..n], message[0..n]);
        self.error_buf[n] = 0;
        self.error_len = n;
    }

    fn fail(self: *Tune, comptime fmt: []const u8, args: anytype) bool {
        const text = std.fmt.bufPrint(self.error_buf[0 .. self.error_buf.len - 1], fmt, args) catch {
            self.setError("load error");
            return false;
        };
        self.error_buf[text.len] = 0;
        self.error_len = text.len;
        return false;
    }

    pub fn loadMusic(self: *Tune, bytes: []const u8) bool {
        const bank_table = self.bank_table;
        const bank_pcm = self.bank_pcm;
        const h = parseHeader(bytes) orelse {
            self.setError("not a tune v6 file");
            return false;
        };
        if (h.sample_rate != self.sample_rate) {
            return self.fail(
                "sample rate mismatch: file {d}, engine {d}",
                .{ h.sample_rate, self.sample_rate },
            );
        }
        if ((h.flags & FLAG_BANK) != 0) {
            if (bank_pcm.len == 0 or bank_table.len == 0) {
                self.setError("song needs a sample bank: set one before loading");
                return false;
            }
            if (h.pcm_bytes != 0) {
                self.setError("banked song carries PCM of its own");
                return false;
            }
        }
        const tracks_end = @as(usize, h.track_offset) + @as(usize, h.track_count) * TRACK_SIZE;
        const events_end = @as(usize, h.event_offset) + @as(usize, h.event_count) * EVENT_SIZE;
        const assets_end = @as(usize, h.asset_offset) + @as(usize, h.asset_count) * ASSET_SIZE;
        const pcm_end = @as(usize, h.pcm_offset) + @as(usize, h.pcm_bytes);
        if (tracks_end > bytes.len or events_end > bytes.len or
            assets_end > bytes.len or pcm_end > bytes.len or h.total_size > bytes.len)
        {
            self.setError("table or PCM outside the file");
            return false;
        }
        if (h.pcm_offset < assets_end or h.asset_offset < events_end or
            h.event_offset < tracks_end or h.track_offset < HEADER_SIZE)
        {
            self.setError("tables overlap or are out of order");
            return false;
        }
        if (h.track_count == 0 or h.asset_count > MAX_ASSETS or
            h.event_count > MAX_EVENTS or h.max_voices == 0 or h.max_voices > MAX_VOICES)
        {
            self.setError("count outside the format limits");
            return false;
        }
        for (0..h.asset_count) |i| {
            const a = assetAtRaw(bytes[h.asset_offset..], i);
            if (a.channels != 1 and a.channels != 2) {
                self.setError("asset channel count is not 1 or 2");
                return false;
            }
            if (@as(u64, a.pcm_bytes) != @as(u64, a.frames) * @as(u64, a.channels) * 2) {
                self.setError("asset PCM size does not match its frames");
                return false;
            }
            if ((a.flags & ASSET_IN_BANK) != 0) {
                if (bank_pcm.len == 0 or bank_table.len == 0) {
                    self.setError("song needs a sample bank: set one before loading");
                    return false;
                }
                if (@as(usize, a.pcm_offset) + @as(usize, a.pcm_bytes) > bank_pcm.len) {
                    self.setError("asset PCM outside the sample bank");
                    return false;
                }
                if (!bankHasAsset(bank_table, a)) {
                    self.setError("sample bank does not match the song");
                    return false;
                }
            } else if (@as(usize, a.pcm_offset) + @as(usize, a.pcm_bytes) > h.pcm_bytes) {
                self.setError("asset PCM outside the PCM block");
                return false;
            }
        }
        for (0..h.event_count) |i| {
            const e = eventAtRaw(bytes[h.event_offset..], i);
            if (!validEvent(e, h.track_count, h.asset_count, h.sample_rate, h.loop_frames)) {
                return self.fail("event {d} has a field outside its range", .{i});
            }
        }
        if (!std.math.isFinite(h.delay_time) or !std.math.isFinite(h.delay_feedback) or
            !std.math.isFinite(h.room_size) or !std.math.isFinite(h.room_lp) or
            !std.math.isFinite(h.room_dim) or !std.math.isFinite(h.room_predelay) or
            !std.math.isFinite(h.room_fade) or h.room_fade < 0 or h.room_fade > 5 or
            !std.math.isFinite(h.master_gain) or !std.math.isFinite(h.master_dc) or
            !std.math.isFinite(h.master_ceiling_db))
        {
            self.setError("non-finite master or bus value");
            return false;
        }

        const sr = self.sample_rate;
        self.* = .{ .sample_rate = sr, .bank_table = bank_table, .bank_pcm = bank_pcm };
        self.data = bytes;
        self.tracks = bytes[h.track_offset..tracks_end];
        self.events = bytes[h.event_offset..events_end];
        self.assets = bytes[h.asset_offset..assets_end];
        self.pcm = bytes[h.pcm_offset..pcm_end];
        self.loop_frames = h.loop_frames;
        self.tail_frames = h.tail_frames;
        self.track_count = h.track_count;
        self.event_count = h.event_count;
        self.asset_count = h.asset_count;
        self.max_voices = h.max_voices;
        self.looping = (h.flags & FLAG_LOOP) != 0;
        self.soft_limit = (h.flags & FLAG_SOFT_LIMIT) != 0;
        self.compressor = (h.flags & FLAG_COMPRESSOR) != 0;
        self.master_gain = h.master_gain;
        self.master_dc_hz = h.master_dc;
        self.master_ceiling_db = h.master_ceiling_db;
        self.comp_threshold = h.comp_threshold;
        self.comp_ratio = h.comp_ratio;
        self.comp_knee = h.comp_knee;
        self.comp_attack = h.comp_attack;
        self.comp_release = h.comp_release;
        self.comp_makeup = h.comp_makeup;
        self.delay_time = h.delay_time;
        self.delay_feedback = h.delay_feedback;
        self.room_size = h.room_size;
        self.room_lp = h.room_lp;
        self.room_dim = h.room_dim;
        self.room_predelay = h.room_predelay;
        self.room_fade = h.room_fade;
        self.intensity = 0.7;
        for (0..self.track_count) |i| {
            self.track_gain[i] = self.trackTarget(@intCast(i));
        }
        self.error_len = 0;
        self.error_buf[0] = 0;
        return true;
    }

    pub fn render(self: *Tune, out: []f32) void {
        self.renderInternal(out, false);
    }

    pub fn renderAdd(self: *Tune, out: []f32) void {
        self.renderInternal(out, true);
    }

    fn renderInternal(self: *Tune, out: []f32, add: bool) void {
        if (out.len < 2) return;
        const frames = out.len / 2;
        var i: usize = 0;
        while (i < frames) {
            const n: usize = @min(@as(usize, 128), frames - i);
            self.renderChunk(out[i * 2 ..][0 .. n * 2], n, add);
            i += n;
        }
    }

    fn renderChunk(self: *Tune, out: []f32, frames: usize, add: bool) void {
        const sr = @as(f32, @floatFromInt(self.sample_rate));
        const smooth = 1 - @exp(-1 / (0.02 * sr));
        self.intensity = @as(f32, @bitCast(self.intensity_target.load(.acquire)));
        const lp_target = lowpassCoefficient(
            @as(f32, @bitCast(self.filter_lowpass_target.load(.acquire))),
            sr,
        );
        const hp_target = highpassCoefficient(
            @as(f32, @bitCast(self.filter_highpass_target.load(.acquire))),
            sr,
        );
        for (0..frames) |i| {
            self.smoothTracks(smooth);
            if (!self.stopped and !self.finished) self.startDueEvents();

            var dry_l: f32 = 0;
            var dry_r: f32 = 0;
            var room_l: f32 = 0;
            var room_r: f32 = 0;
            var delay_l: f32 = 0;
            var delay_r: f32 = 0;
            var chorus_in: f32 = 0;
            for (&self.voices) |*voice| {
                if (!voice.active) continue;
                const sample = self.renderVoice(voice);
                const tg = if (voice.track < self.track_count)
                    self.track_gain[voice.track]
                else
                    0;
                const l = sample[0] * tg;
                const r = sample[1] * tg;
                dry_l += l;
                dry_r += r;
                // A bus room fade shapes each voice's room send, like the fade
                // in walzer's generated impulse response.
                if (voice.room_send > 0) {
                    const fade = roomFade(voice.age, self.room_fade, sr);
                    room_l += l * voice.room_send * fade;
                    room_r += r * voice.room_send * fade;
                }
                delay_l += l * voice.delay_send;
                delay_r += r * voice.delay_send;
                chorus_in += (l + r) * 0.5 * voice.chorus;
            }

            const delay_wet = self.processDelay(delay_l, delay_r, sr);
            const room_wet = self.processReverb(room_l, room_r, sr);
            const chorus_wet = self.processChorus(chorus_in, sr);
            var left = dry_l + delay_wet[0] + room_wet[0] + chorus_wet;
            var right = dry_r + delay_wet[1] + room_wet[1] + chorus_wet;

            // Walzer's master order: gain, DC block, compressor, then the limiter.
            left *= self.master_gain;
            right *= self.master_gain;
            if (self.master_dc_hz > 0) {
                const dc = 1 - @exp(-2 * std.math.pi * self.master_dc_hz / sr);
                self.dc_l += (left - self.dc_l) * dc;
                self.dc_r += (right - self.dc_r) * dc;
                left -= self.dc_l;
                right -= self.dc_r;
            }

            if (self.compressor) {
                const level = @max(@abs(left), @abs(right));
                if (level > 0.000001) {
                    const level_db = 20 * @log(level) / 2.302585093;
                    const over = level_db - self.comp_threshold;
                    var target: f32 = 1;
                    if (over > -self.comp_knee * 0.5) {
                        const reduction = if (over < self.comp_knee * 0.5)
                            (over + self.comp_knee * 0.5) * (over + self.comp_knee * 0.5) /
                                (2 * self.comp_knee) * (1 - 1 / self.comp_ratio)
                        else
                            over * (1 - 1 / self.comp_ratio);
                        target = std.math.pow(f32, 10, -reduction / 20);
                    }
                    const coef = if (target < self.comp_gain)
                        1 - @exp(-1 / (@max(0.0001, self.comp_attack) * sr))
                    else
                        1 - @exp(-1 / (@max(0.0001, self.comp_release) * sr));
                    self.comp_gain += (target - self.comp_gain) * coef;
                } else {
                    const coef = 1 - @exp(-1 / (@max(0.0001, self.comp_release) * sr));
                    self.comp_gain += (1 - self.comp_gain) * coef;
                }
                left *= self.comp_gain * std.math.pow(f32, 10, self.comp_makeup / 20);
                right *= self.comp_gain * std.math.pow(f32, 10, self.comp_makeup / 20);
            }

            self.filter_lp_coef += (lp_target - self.filter_lp_coef) * smooth;
            self.filter_hp_coef += (hp_target - self.filter_hp_coef) * smooth;
            self.filter_lp_l += (left - self.filter_lp_l) * self.filter_lp_coef;
            self.filter_lp_r += (right - self.filter_lp_r) * self.filter_lp_coef;
            left = self.filter_lp_l;
            right = self.filter_lp_r;
            self.filter_hp_l += (left - self.filter_hp_l) * self.filter_hp_coef;
            self.filter_hp_r += (right - self.filter_hp_r) * self.filter_hp_coef;
            left -= self.filter_hp_l;
            right -= self.filter_hp_r;

            if (self.soft_limit) {
                const ceiling = std.math.pow(f32, 10, self.master_ceiling_db / 20);
                left = softLimit(left, ceiling);
                right = softLimit(right, ceiling);
            } else {
                left = clamp(left, -1, 1);
                right = clamp(right, -1, 1);
            }
            if (add) {
                out[i * 2] += left;
                out[i * 2 + 1] += right;
            } else {
                out[i * 2] = left;
                out[i * 2 + 1] = right;
            }
            self.advance();
        }
    }

    fn smoothTracks(self: *Tune, smooth: f32) void {
        for (0..self.track_count) |i| {
            const target = self.trackTarget(@intCast(i));
            self.track_gain[i] += (target - self.track_gain[i]) * smooth;
        }
    }

    fn trackTarget(self: *const Tune, index: usize) f32 {
        const base = index * TRACK_SIZE;
        const threshold = readF32(self.tracks, base);
        const gain = readF32(self.tracks, base + 4);
        if (threshold <= 0) return gain;
        const x = clamp((self.intensity - threshold + 0.12) / 0.24, 0, 1);
        return gain * x * x * (3 - 2 * x);
    }

    fn startDueEvents(self: *Tune) void {
        while (self.event_cursor < self.event_count) {
            const event = eventAtRaw(self.events, self.event_cursor);
            if (event.start > self.pos) break;
            if (event.start == self.pos) self.startEvent(event);
            self.event_cursor += 1;
        }
    }

    fn startEvent(self: *Tune, event: Event) void {
        var slot: usize = 0;
        var found = false;
        const limit = @min(@as(usize, self.max_voices), MAX_VOICES);
        for (self.voices[0..limit], 0..) |*voice, i| {
            if (!voice.active) {
                slot = i;
                found = true;
                break;
            }
        }
        if (!found) {
            var oldest = self.voices[0].seq;
            slot = 0;
            for (self.voices[0..limit], 0..) |voice, i| {
                if (voice.seq < oldest) {
                    oldest = voice.seq;
                    slot = i;
                }
            }
            if (self.voices[slot].active) self.active -= 1;
        }
        const voice = &self.voices[slot];
        voice.* = .{
            .filter_tick = 0,
            .active = true,
            .kind = event.kind,
            .flags = event.flags,
            .track = event.track,
            .sample_index = event.sample_index,
            .note = event.note,
            .root = event.root,
            .gain = event.gain,
            .pan = event.pan,
            .attack = event.attack,
            .decay = event.decay,
            .sustain = event.sustain,
            .release = event.release,
            .cutoff = event.cutoff,
            .highpass = event.highpass,
            .lp_env = event.lp_env,
            .lp_attack = event.lp_attack,
            .lp_decay = event.lp_decay,
            .lp_sustain = event.lp_sustain,
            .lp_release = event.lp_release,
            .fm_amount = event.fm_amount,
            .fm_ratio = event.fm_ratio,
            .fm_attack = event.fm_attack,
            .fm_decay = event.fm_decay,
            .fm_sustain = event.fm_sustain,
            .fm_release = event.fm_release,
            .pitch_env = event.pitch_env,
            .pitch_attack = event.pitch_attack,
            .pitch_decay = event.pitch_decay,
            .pitch_sustain = event.pitch_sustain,
            .pitch_release = event.pitch_release,
            .pitch_anchor = event.pitch_anchor,
            .filter_kind = event.filter_kind,
            .pitch_curved = event.pitch_curve >= 0.5,
            .shape = event.shape,
            .chorus = event.chorus,
            .room_send = event.room_send,
            .delay_send = event.delay_send,
            .unison = @max(1, event.unison),
            .detune = event.detune,
            .spread = event.spread,
            .speed = event.speed,
            .vib_hz = event.vib_hz,
            .vib_depth = event.vib_depth,
            .triode = event.triode,
            .tremolo_hz = event.tremolo_hz,
            .tremolo_depth = event.tremolo_depth,
            .phaser_center = event.phaser_center,
            .phaser_rate = event.phaser_rate,
            .phaser_depth = event.phaser_depth,
            .phaser_sweep = event.phaser_sweep,
            .begin = event.begin,
            .end = event.end,
            .loop_start = event.loop_start,
            .loop_end = event.loop_end,
            .rng = seedFromSeq(self.next_seq),
            .gate = @max(1, event.dur),
            .seq = self.next_seq,
        };
        for (0..voice.unison) |u| {
            const g = @as(f32, @floatFromInt(u)) * 0.61803398875;
            voice.phases[u] = g - @floor(g);
        }
        if (event.kind == KIND_SAMPLE) {
            const a = assetAt(self, event.sample_index);
            var step = @as(f64, @floatFromInt(a.sample_rate)) /
                @as(f64, @floatFromInt(self.sample_rate));
            if (event.note >= 0) {
                step *= @floatCast(std.math.pow(f32, 2, (event.note - event.root) / 12));
            }
            // A negative speed plays the region backward from its end, as walzer does.
            voice.reverse = event.speed < 0;
            voice.sample_step = step * @abs(event.speed);
            const frames: f64 = @floatFromInt(a.frames);
            voice.region_start = @floor(event.begin * frames);
            voice.region_end = @max(@floor(event.end * frames), voice.region_start);
            if (!voice.reverse) {
                const recorded: f64 = @floatFromInt(a.sample_rate);
                voice.loop_start_frames = @as(f64, event.loop_start) * recorded;
                voice.loop_end_frames = @as(f64, event.loop_end) * recorded;
            }
        } else {
            voice.base_freq = if (event.note >= 0)
                440 * std.math.pow(f32, 2, (event.note - 69) / 12)
            else
                440;
        }
        self.next_seq += 1;
        self.active += 1;
    }

    fn updateVoiceFilters(self: *Tune, voice: *Voice, t: f32, gate: f32, sr: f32) void {
        _ = self;
        if (voice.cutoff > 0) {
            const env = adsr(
                t,
                gate,
                voice.lp_attack,
                voice.lp_decay,
                voice.lp_sustain,
                voice.lp_release,
            );
            const hz = clamp(
                voice.cutoff * std.math.pow(f32, 2, voice.lp_env * env),
                10,
                sr * 0.48,
            );
            if (voice.filter_kind == 1) {
                // Walzer's ladder takes the same 1 dB resonance control.
                voice.ladder_coef = ladderCoef(hz, 1, sr);
            } else {
                voice.lp_coef = svfCoef(hz, FILTER_Q, sr);
            }
        }
        if (voice.highpass > 0) {
            voice.hp_coef = svfCoef(clamp(voice.highpass, 10, sr * 0.48), FILTER_Q, sr);
        }
    }

    fn renderVoice(self: *Tune, voice: *Voice) [2]f32 {
        const sr = @as(f32, @floatFromInt(self.sample_rate));
        const age_frames = @as(f32, @floatFromInt(voice.age));
        const t = age_frames / sr;
        const gate = @as(f32, @floatFromInt(voice.gate)) / sr;
        const env = ampEnvelope(voice, sr);
        if (env <= 0.00001 and t > voice.attack + voice.decay) {
            self.deactivate(voice);
            return .{ 0, 0 };
        }

        // Vibrato is one sine LFO per voice: depth in semitones at vib_hz.
        var vib_semis: f32 = 0;
        if (voice.vib_hz > 0 and voice.vib_depth != 0) {
            vib_semis = voice.vib_depth * @sin(2 * std.math.pi * voice.vib_phase);
            voice.vib_phase += voice.vib_hz / sr;
            voice.vib_phase -= @floor(voice.vib_phase);
        }
        const vib_ratio: f32 = if (vib_semis == 0)
            1
        else
            std.math.pow(f32, 2, vib_semis / 12);

        var left: f32 = 0;
        var right: f32 = 0;
        if (voice.kind == KIND_SAMPLE) {
            const a = assetAt(self, voice.sample_index);
            const pcm = if ((a.flags & ASSET_IN_BANK) != 0) self.bank_pcm else self.pcm;
            const channels: usize = a.channels;
            const length = voice.region_end - voice.region_start;
            if (length < 2) {
                self.deactivate(voice);
                return .{ 0, 0 };
            }
            // Walzer wraps a loop before it checks the end of the region.
            if (voice.loop_end_frames > voice.loop_start_frames) {
                const last = voice.region_start + length - 1;
                const le = @min(voice.loop_end_frames, last);
                const at = voice.region_start + voice.sample_pos;
                if (at >= le and le > voice.loop_start_frames) {
                    voice.sample_pos = voice.loop_start_frames +
                        @mod(at - voice.loop_start_frames, le - voice.loop_start_frames) -
                        voice.region_start;
                }
            }
            if (voice.sample_pos >= length - 1) {
                self.deactivate(voice);
                return .{ 0, 0 };
            }
            const at: f64 = if (voice.reverse)
                voice.region_end - 1 - voice.sample_pos
            else
                voice.region_start + voice.sample_pos;
            const last = a.frames - 1;
            const index: usize = @intFromFloat(@max(at, 0));
            const frac: f32 = @floatCast(at - @as(f64, @floatFromInt(index)));
            const p0 = index -| 1;
            const p2 = @min(index + 1, last);
            const p3 = @min(index + 2, last);
            const stride: usize = channels * 2;
            if (@as(usize, a.pcm_offset) + p3 * stride + stride > pcm.len) {
                self.deactivate(voice);
                return .{ 0, 0 };
            }
            // Four-point Hermite, as walzer uses to resample at any rate.
            const at0 = @as(usize, a.pcm_offset) + p0 * stride;
            const at1 = @as(usize, a.pcm_offset) + index * stride;
            const at2 = @as(usize, a.pcm_offset) + p2 * stride;
            const at3 = @as(usize, a.pcm_offset) + p3 * stride;
            const l0 = hermite(
                readSample(pcm, at0),
                readSample(pcm, at1),
                readSample(pcm, at2),
                readSample(pcm, at3),
                frac,
            );
            const r0 = if (channels == 2)
                hermite(
                    readSample(pcm, at0 + 2),
                    readSample(pcm, at1 + 2),
                    readSample(pcm, at2 + 2),
                    readSample(pcm, at3 + 2),
                    frac,
                )
            else
                l0;
            // Stereo samples take walzer's gain-compensated pan (sqrt(2), clamped),
            // so a centered stereo voice stays at full level; mono keeps equal power.
            const angle = (voice.pan + 1) * std.math.pi * 0.25;
            if (channels == 2) {
                const s = @sqrt(@as(f32, 2));
                left = l0 * @min(s * @cos(angle), 1);
                right = r0 * @min(s * @sin(angle), 1);
            } else {
                left = l0 * @cos(angle);
                right = r0 * @sin(angle);
            }
            voice.sample_pos += voice.sample_step * vib_ratio;
        } else {
            const fm_env = adsr(
                t,
                gate,
                voice.fm_attack,
                voice.fm_decay,
                voice.fm_sustain,
                voice.fm_release,
            );
            // Walzer's pcurve bends each segment of the pitch envelope.
            const pitch_env = adsrCurved(
                t,
                gate,
                voice.pitch_attack,
                voice.pitch_decay,
                voice.pitch_sustain,
                voice.pitch_release,
                voice.pitch_curved,
            );
            const freq = voice.base_freq * std.math.pow(
                f32,
                2,
                voice.pitch_env * (pitch_env - voice.pitch_anchor) / 12,
            ) * vib_ratio;
            const n: usize = voice.unison;
            const center = (@as(f32, @floatFromInt(n)) - 1) * 0.5;
            var sum_l: f32 = 0;
            var sum_r: f32 = 0;
            for (0..n) |u| {
                const cents = (@as(f32, @floatFromInt(u)) - center) * voice.detune * 100;
                const inc = freq / sr * std.math.pow(f32, 2, cents / 1200);
                var raw = if (voice.kind == KIND_PINK)
                    pinkNoise(voice)
                else
                    waveform(voice.kind, voice.phases[u], inc);
                if (voice.fm_amount > 0 and voice.kind == 0) {
                    raw = @sin(
                        2 * std.math.pi * voice.phases[u] +
                            voice.fm_amount * fm_env * @sin(2 * std.math.pi * voice.fm_phase),
                    );
                }
                // Walzer's level: band-limited sawtooth and square carry ~1.179
                // Gibbs overshoot and sit 1.4 dB lower than the other waves.
                raw *= if (voice.kind == 2 or voice.kind == 3) 0.3 / 1.17898 else 0.3;
                voice.phases[u] += inc;
                voice.phases[u] -= @floor(voice.phases[u]);
                var p = voice.pan;
                if (n > 1) {
                    p += (@as(f32, @floatFromInt(u)) - center) / center * voice.spread;
                }
                p = clamp(p, -1, 1);
                const angle = (p + 1) * std.math.pi * 0.25;
                sum_l += raw * @cos(angle);
                sum_r += raw * @sin(angle);
            }
            voice.fm_phase += (freq * voice.fm_ratio / sr);
            voice.fm_phase -= @floor(voice.fm_phase);
            const norm = 1 / @sqrt(@as(f32, @floatFromInt(n)));
            left = sum_l * norm;
            right = sum_r * norm;
        }

        // Walzer's voice filters are two-pole state-variable filters with 1 dB of
        // resonance, updated every 16 frames, one per channel.
        if (voice.cutoff > 0 or voice.highpass > 0) {
            if (voice.filter_tick == 0) self.updateVoiceFilters(voice, t, gate, sr);
            voice.filter_tick = (voice.filter_tick + 1) & (FILTER_CONTROL - 1);
            if (voice.cutoff > 0) {
                if (voice.filter_kind == 1) {
                    left = ladderTick(&voice.ladders[0], voice.ladder_coef, left);
                    right = ladderTick(&voice.ladders[1], voice.ladder_coef, right);
                } else {
                    left = svfLow(voice.lp_coef, &voice.lp_state[0], left);
                    right = svfLow(voice.lp_coef, &voice.lp_state[1], right);
                }
            }
            if (voice.highpass > 0) {
                left = svfHigh(voice.hp_coef, &voice.hp_state[0], left);
                right = svfHigh(voice.hp_coef, &voice.hp_state[1], right);
            }
        }
        const amp = env * voice.gain;
        left *= amp;
        right *= amp;
        // Walzer shapes after the gain, then saturates with the triode curve.
        if (voice.shape > 0) {
            left = shapeDrive(voice.shape, left);
            right = shapeDrive(voice.shape, right);
        }
        // Walzer saturates after the gain, so the drive depends on the voice level.
        if (voice.triode > 0) {
            left = triodeShape(voice.triode, left);
            right = triodeShape(voice.triode, right);
        }
        // Walzer's order after the filters: tremolo, then the phaser.
        if (voice.tremolo_hz > 0 and voice.tremolo_depth > 0) {
            const u = (@sin(2 * std.math.pi * voice.tremolo_phase) + 1) * 0.5;
            const gain = 1 - voice.tremolo_depth * (1 - u);
            left *= gain;
            right *= gain;
            voice.tremolo_phase += voice.tremolo_hz / sr;
            voice.tremolo_phase -= @floor(voice.tremolo_phase);
        }
        if (voice.phaser_rate > 0) {
            // The phaser LFO runs on the 16-frame control grid.
            if (voice.phaser_tick == 0) {
                const lfo = @sin(2 * std.math.pi * voice.phaser_phase);
                const hz = @max(20, voice.phaser_center + voice.phaser_sweep * 0.5 * lfo);
                voice.phaser_coef = phaserCoef(hz, sr);
                voice.phaser_phase += voice.phaser_rate * 16 / sr;
                voice.phaser_phase -= @floor(voice.phaser_phase);
            }
            voice.phaser_tick = (voice.phaser_tick + 1) & 15;
            left = phaserTick(&voice.phaser_state[0], voice.phaser_coef, voice.phaser_depth, left);
            right = phaserTick(&voice.phaser_state[1], voice.phaser_coef, voice.phaser_depth, right);
        }
        voice.age += 1;

        if (voice.kind != KIND_SAMPLE or (voice.flags & 1) != 0) {
            const end = @as(f32, @floatFromInt(voice.gate)) + voice.release * sr;
            if (age_frames > end) {
                self.deactivate(voice);
                return .{ 0, 0 };
            }
        }
        return .{ left, right };
    }

    fn processDelay(self: *Tune, in_l: f32, in_r: f32, sr: f32) [2]f32 {
        if (self.delay_time <= 0) return .{ 0, 0 };
        const time = @min(@as(usize, @intFromFloat(self.delay_time * sr)), DELAY_LEN - 1);
        const read = (self.delay_write + DELAY_LEN - time) % DELAY_LEN;
        const dl = self.delay_l[read];
        const dr = self.delay_r[read];
        self.delay_l[self.delay_write] = in_l + dl * self.delay_feedback;
        self.delay_r[self.delay_write] = in_r + dr * self.delay_feedback;
        self.delay_write = (self.delay_write + 1) % DELAY_LEN;
        return .{ dl, dr };
    }

    fn processReverb(self: *Tune, in_l: f32, in_r: f32, sr: f32) [2]f32 {
        if (self.room_size <= 0) return .{ 0, 0 };
        const pre = @min(@as(usize, @intFromFloat(self.room_predelay * sr)), PREDELAY_LEN - 1);
        const pre_read = (self.predelay_write + PREDELAY_LEN - pre) % PREDELAY_LEN;
        const pl = if (pre == 0) in_l else self.predelay_l[pre_read];
        const pr = if (pre == 0) in_r else self.predelay_r[pre_read];
        self.predelay_l[self.predelay_write] = in_l;
        self.predelay_r[self.predelay_write] = in_r;
        self.predelay_write = (self.predelay_write + 1) % PREDELAY_LEN;

        const combs = ROOM_COMBS;
        const aps = ROOM_ALLPASSES;
        // roomsize is an RT60 in seconds, as in walzer, not a 0..1 knob.
        const feedback = clamp(@exp(-6.9077553 * 0.026 / @max(self.room_size, 0.05)), 0.7, 0.995);
        // roomdim is a damping frequency in Hz, as in walzer: high frequencies
        // die faster than the low end. A Freeverb tail is darker than walzer's
        // generated IR at the same cutoff, so the cutoff sits a factor 4 up.
        const damp_hz = @min(ROOM_DAMP_SCALE * self.room_dim, 20_000);
        const damp = clamp(1 - @exp(-2 * std.math.pi * damp_hz / sr), 0.05, 0.95);
        var out_l: f32 = 0;
        var out_r: f32 = 0;
        for (0..4) |c| {
            const len = combs[c];
            // idx is the write slot, so the oldest value is at idx: a delay of
            // `len` frames. Reading at idx-1 would give a one-frame comb.
            const il = self.rev_idx_l[c];
            const ir = self.rev_idx_r[c];
            const yl = self.rev_l[c][il];
            const yr = self.rev_r[c][ir];
            self.rev_damp_l[c] += (yl - self.rev_damp_l[c]) * damp;
            self.rev_damp_r[c] += (yr - self.rev_damp_r[c]) * damp;
            self.rev_l[c][self.rev_idx_l[c]] = pl + self.rev_damp_l[c] * feedback;
            self.rev_r[c][self.rev_idx_r[c]] = pr + self.rev_damp_r[c] * feedback;
            self.rev_idx_l[c] = (self.rev_idx_l[c] + 1) % len;
            self.rev_idx_r[c] = (self.rev_idx_r[c] + 1) % len;
            out_l += yl;
            out_r += yr;
        }
        out_l *= 0.25;
        out_r *= 0.25;
        for (0..2) |a| {
            const len = aps[a];
            const il = self.rev_ap_idx_l[a];
            const ir = self.rev_ap_idx_r[a];
            const bl = self.rev_ap_l[a][il];
            const br = self.rev_ap_r[a][ir];
            const yl = -out_l + bl;
            const yr = -out_r + br;
            self.rev_ap_l[a][il] = out_l + yl * 0.5;
            self.rev_ap_r[a][ir] = out_r + yr * 0.5;
            self.rev_ap_idx_l[a] = (il + 1) % len;
            self.rev_ap_idx_r[a] = (ir + 1) % len;
            out_l = yl;
            out_r = yr;
        }
        const lp = onePole(self.room_lp, sr);
        self.rev_lp_l += (out_l - self.rev_lp_l) * lp;
        self.rev_lp_r += (out_r - self.rev_lp_r) * lp;
        return .{ self.rev_lp_l * ROOM_WET, self.rev_lp_r * ROOM_WET };
    }

    fn processChorus(self: *Tune, input: f32, sr: f32) f32 {
        self.chorus_phase += 2 * std.math.pi * 0.5 / sr;
        self.chorus_phase -= @floor(self.chorus_phase);
        const delay = (0.018 + 0.004 * @sin(self.chorus_phase)) * sr;
        const time: usize = @intFromFloat(delay);
        const read = (self.chorus_write + CHORUS_LEN - @min(time, CHORUS_LEN - 1)) % CHORUS_LEN;
        const wet = self.chorus_buf[read];
        self.chorus_buf[self.chorus_write] = input;
        self.chorus_write = (self.chorus_write + 1) % CHORUS_LEN;
        return wet * 0.5;
    }

    fn deactivate(self: *Tune, voice: *Voice) void {
        if (voice.active) {
            voice.active = false;
            self.active -= 1;
        }
    }

    fn advance(self: *Tune) void {
        if (self.finished) {
            self.tail_elapsed += 1;
            if (self.active == 0 and self.tail_elapsed >= self.tail_frames) {
                self.stopped = true;
                self.finished_flag.store(true, .release);
            }
            return;
        }
        self.pos += 1;
        if (self.pos >= self.loop_frames) {
            if (self.looping) {
                self.pos = 0;
                self.pass += 1;
                self.event_cursor = 0;
            } else {
                self.pos = self.loop_frames;
                self.finished = true;
                self.tail_elapsed = 0;
            }
        }
    }
};

fn validEvent(e: Event, track_count: u16, asset_count: u16, sr: u32, loop_frames: u32) bool {
    if (e.track >= track_count) return false;
    if (e.start >= loop_frames) return false;
    if (e.dur == 0) return false;
    if (e.kind > KIND_PINK) return false;
    if (e.kind == KIND_SAMPLE and e.sample_index >= asset_count) return false;
    if (e.unison < 1 or e.unison > 8) return false;
    if (!finite(e.gain) or e.gain < 0 or e.gain > 4) return false;
    if (!finite(e.pan) or e.pan < -1 or e.pan > 1) return false;
    if (!positive(e.attack) or !positive(e.decay) or !finite(e.release) or e.release < 0) return false;
    if (!finite(e.sustain) or e.sustain < 0 or e.sustain > 1) return false;
    if (!finite(e.cutoff) or e.cutoff < 0 or e.cutoff > @as(f32, @floatFromInt(sr)) / 2) return false;
    if (!finite(e.highpass) or e.highpass < 0 or e.highpass > @as(f32, @floatFromInt(sr)) / 2) return false;
    if (!positive(e.lp_attack) or !positive(e.lp_decay) or !finite(e.lp_release) or e.lp_release < 0) return false;
    if (!finite(e.lp_sustain) or e.lp_sustain < 0 or e.lp_sustain > 1) return false;
    if (!positive(e.fm_attack) or !positive(e.fm_decay) or !finite(e.fm_release) or e.fm_release < 0) return false;
    if (!finite(e.fm_sustain) or e.fm_sustain < 0 or e.fm_sustain > 1) return false;
    // A pitch envelope may have a zero-length attack or decay; walzer's
    // defaults use both.
    if (!finite(e.pitch_attack) or e.pitch_attack < 0 or
        !finite(e.pitch_decay) or e.pitch_decay < 0 or
        !finite(e.pitch_release) or e.pitch_release < 0) return false;
    if (!finite(e.pitch_sustain) or e.pitch_sustain < 0 or e.pitch_sustain > 1) return false;
    if (!finite(e.pitch_anchor) or e.pitch_anchor < 0 or e.pitch_anchor > 1) return false;
    if (e.filter_kind > 1) return false;
    if (!finite(e.pitch_curve) or e.pitch_curve < 0 or e.pitch_curve > 1) return false;
    if (!finite(e.shape) or e.shape < 0 or e.shape > 1) return false;
    if (!finite(e.chorus) or e.chorus < 0 or e.chorus > 1) return false;
    if (!finite(e.room_send) or e.room_send < 0 or e.room_send > 1) return false;
    if (!finite(e.delay_send) or e.delay_send < 0 or e.delay_send > 1) return false;
    if (!finite(e.note) or e.note < -1 or e.note > 127) return false;
    if (!finite(e.root) or e.root < -24 or e.root > 151) return false;
    if (!finite(e.detune) or e.detune < 0 or e.detune > 2) return false;
    if (!finite(e.spread) or e.spread < 0 or e.spread > 1) return false;
    if (!finite(e.speed) or @abs(e.speed) < 0.05 or @abs(e.speed) > 32) return false;
    if (!finite(e.begin) or e.begin < 0 or e.begin > 1) return false;
    if (!finite(e.end) or e.end < 0 or e.end > 1) return false;
    if (!finite(e.loop_start) or e.loop_start < 0 or e.loop_start > 3600) return false;
    if (!finite(e.loop_end) or e.loop_end < e.loop_start or e.loop_end > 3600) return false;
    const sr_hz: f32 = @floatFromInt(sr);
    if (!finite(e.phaser_center) or e.phaser_center < 0 or e.phaser_center > sr_hz / 2) return false;
    if (!finite(e.phaser_rate) or e.phaser_rate < 0 or e.phaser_rate > 100) return false;
    if (!finite(e.phaser_depth) or e.phaser_depth < 0 or e.phaser_depth > 1) return false;
    if (!finite(e.phaser_sweep) or e.phaser_sweep < 0 or e.phaser_sweep > sr_hz / 2) return false;
    if (!finite(e.tremolo_hz) or e.tremolo_hz < 0 or e.tremolo_hz > 1000) return false;
    if (!finite(e.tremolo_depth) or e.tremolo_depth < 0 or e.tremolo_depth > 2) return false;
    if (!finite(e.vib_hz) or e.vib_hz < 0 or e.vib_hz > 100) return false;
    if (!finite(e.vib_depth) or @abs(e.vib_depth) > 24) return false;
    if (!finite(e.triode) or e.triode < 0 or e.triode > 10) return false;
    return true;
}

fn finite(x: f32) bool {
    return std.math.isFinite(x);
}

fn positive(x: f32) bool {
    return finite(x) and x > 0;
}

fn ampEnvelope(voice: *const Voice, sr: f32) f32 {
    if (voice.kind == KIND_SAMPLE and (voice.flags & 1) == 0) return 1;
    return adsr(
        @as(f32, @floatFromInt(voice.age)) / sr,
        @as(f32, @floatFromInt(voice.gate)) / sr,
        voice.attack,
        voice.decay,
        voice.sustain,
        voice.release,
    );
}

// Walzer's exponential envelope segment: 1 - e^(-5x), normalized to 1.
// Walzer's room fade is a cosine rise from 0 to 1 over `fade` seconds.
fn roomFade(age: u64, fade: f32, sr: f32) f32 {
    if (fade <= 0) return 1;
    const x = @as(f32, @floatFromInt(age)) / (fade * sr);
    if (x >= 1) return 1;
    return 0.5 * (1 - @cos(std.math.pi * x));
}

fn bend(x: f32) f32 {
    const scale: f32 = 1.0 / (1.0 - @exp(-5.0));
    return (1.0 - @exp(-5.0 * x)) * scale;
}

fn adsrCurved(
    t: f32,
    gate: f32,
    attack: f32,
    decay: f32,
    sustain: f32,
    release: f32,
    curved: bool,
) f32 {
    if (t < attack) {
        const x = t / @max(attack, 0.0001);
        return if (curved) bend(x) else x;
    }
    if (t < attack + decay) {
        const x = (t - attack) / @max(decay, 0.0001);
        const k = if (curved) bend(x) else x;
        return 1 + (sustain - 1) * k;
    }
    if (t < gate) return sustain;
    const x = (t - gate) / @max(release, 0.0001);
    if (x >= 1) return 0;
    const k = if (curved) bend(x) else x;
    return sustain * (1 - k);
}

fn adsr(t: f32, gate: f32, attack: f32, decay: f32, sustain: f32, release: f32) f32 {
    if (t < attack) return t / @max(attack, 0.0001);
    if (t < attack + decay) {
        const k = (t - attack) / @max(decay, 0.0001);
        return 1 + (sustain - 1) * k;
    }
    if (t < gate) return sustain;
    const k = (t - gate) / @max(release, 0.0001);
    if (k >= 1) return 0;
    return sustain * (1 - k);
}

fn assetAt(tune: *const Tune, index: u16) Asset {
    return assetAtRaw(tune.assets, index);
}

fn assetAtRaw(table: []const u8, index: usize) Asset {
    const at = index * ASSET_SIZE;
    return .{
        .sample_rate = readU32(table, at),
        .frames = readU32(table, at + 4),
        .channels = readU16(table, at + 8),
        .flags = table[at + 10],
        .pcm_offset = readU32(table, at + 12),
        .pcm_bytes = readU32(table, at + 16),
        .content_id = readU32(table, at + 20),
    };
}

// A song that reads the bank holds a record of each sample it uses. The
// record must be in the bank the caller set, or the offsets mean nothing.
fn bankHasAsset(table: []const u8, a: Asset) bool {
    var at: usize = 0;
    while (at + BANK_ASSET_SIZE <= table.len) : (at += BANK_ASSET_SIZE) {
        if (readU32(table, at) == a.sample_rate and
            readU32(table, at + 4) == a.frames and
            readU16(table, at + 8) == a.channels and
            readU32(table, at + 12) == a.pcm_offset and
            readU32(table, at + 16) == a.pcm_bytes and
            readU32(table, at + 20) == a.content_id)
        {
            return true;
        }
    }
    return false;
}

fn parseBank(bytes: []const u8) ?Bank {
    if (bytes.len < BANK_HEADER_SIZE) return null;
    if (!std.mem.eql(u8, bytes[0..4], "TUNB")) return null;
    if (readU16(bytes, 4) != BANK_VERSION) return null;
    if (readU16(bytes, 6) < BANK_HEADER_SIZE) return null;
    const count = readU32(bytes, 8);
    const table_offset = readU32(bytes, 12);
    const pcm_offset = readU32(bytes, 16);
    const pcm_bytes = readU32(bytes, 20);
    const total = readU32(bytes, 24);
    if (count > MAX_BANK_ASSETS) return null;
    if (table_offset < BANK_HEADER_SIZE) return null;
    const table_end = @as(usize, table_offset) + @as(usize, count) * BANK_ASSET_SIZE;
    const pcm_end = @as(usize, pcm_offset) + @as(usize, pcm_bytes);
    if (pcm_offset < table_end) return null;
    if (table_end > bytes.len or pcm_end > bytes.len or total > bytes.len) return null;
    for (0..count) |i| {
        const at = @as(usize, table_offset) + i * BANK_ASSET_SIZE;
        const frames = readU32(bytes, at + 4);
        const channels = readU16(bytes, at + 8);
        const offset = readU32(bytes, at + 12);
        const size = readU32(bytes, at + 16);
        if (channels != 1 and channels != 2) return null;
        if (@as(u64, size) != @as(u64, frames) * @as(u64, channels) * 2) return null;
        if (@as(usize, offset) + @as(usize, size) > pcm_bytes) return null;
    }
    return .{
        .table = bytes[table_offset..table_end],
        .pcm = bytes[pcm_offset..pcm_end],
    };
}

fn eventAtRaw(table: []const u8, index: usize) Event {
    const at = index * EVENT_SIZE;
    return .{
        .start = readU32(table, at),
        .dur = readU32(table, at + 4),
        .track = readU16(table, at + 8),
        .kind = table[at + 10],
        .flags = table[at + 11],
        .note = readF32(table, at + 12),
        .gain = readF32(table, at + 16),
        .pan = readF32(table, at + 20),
        .attack = readF32(table, at + 24),
        .decay = readF32(table, at + 28),
        .sustain = readF32(table, at + 32),
        .release = readF32(table, at + 36),
        .cutoff = readF32(table, at + 40),
        .highpass = readF32(table, at + 44),
        .lp_env = readF32(table, at + 48),
        .lp_attack = readF32(table, at + 52),
        .lp_decay = readF32(table, at + 56),
        .lp_sustain = readF32(table, at + 60),
        .lp_release = readF32(table, at + 64),
        .fm_amount = readF32(table, at + 68),
        .fm_ratio = readF32(table, at + 72),
        .fm_attack = readF32(table, at + 76),
        .fm_decay = readF32(table, at + 80),
        .fm_sustain = readF32(table, at + 84),
        .fm_release = readF32(table, at + 88),
        .pitch_env = readF32(table, at + 92),
        .pitch_attack = readF32(table, at + 96),
        .pitch_decay = readF32(table, at + 100),
        .pitch_sustain = readF32(table, at + 104),
        .pitch_release = readF32(table, at + 108),
        .shape = readF32(table, at + 112),
        .pitch_anchor = readF32(table, at + 144),
        .filter_kind = table[at + 204],
        .pitch_curve = readF32(table, at + 208),
        .chorus = readF32(table, at + 116),
        .room_send = readF32(table, at + 120),
        .delay_send = readF32(table, at + 124),
        .sample_index = readU16(table, at + 128),
        .unison = table[at + 130],
        .detune = readF32(table, at + 132),
        .spread = readF32(table, at + 136),
        .root = readF32(table, at + 140),
        .speed = readF32(table, at + 148),
        .vib_hz = readF32(table, at + 152),
        .vib_depth = readF32(table, at + 156),
        .triode = readF32(table, at + 160),
        .begin = readF32(table, at + 164),
        .end = readF32(table, at + 168),
        .loop_start = readF32(table, at + 172),
        .loop_end = readF32(table, at + 176),
        .phaser_center = readF32(table, at + 180),
        .phaser_rate = readF32(table, at + 184),
        .phaser_depth = readF32(table, at + 188),
        .phaser_sweep = readF32(table, at + 192),
        .tremolo_hz = readF32(table, at + 196),
        .tremolo_depth = readF32(table, at + 200),
    };
}

fn parseHeader(bytes: []const u8) ?Header {
    if (bytes.len < HEADER_SIZE) return null;
    if (!std.mem.eql(u8, bytes[0..4], "TUNE")) return null;
    if (readU16(bytes, 4) != VERSION) return null;
    if (readU16(bytes, 6) < HEADER_SIZE) return null;
    const h = Header{
        .sample_rate = readU32(bytes, 8),
        .loop_frames = readU32(bytes, 12),
        .tail_frames = readU32(bytes, 16),
        .track_count = readU16(bytes, 20),
        .flags = readU16(bytes, 22),
        .event_count = readU32(bytes, 24),
        .asset_count = readU16(bytes, 28),
        .max_voices = readU16(bytes, 30),
        .pcm_offset = readU32(bytes, 32),
        .pcm_bytes = readU32(bytes, 36),
        .track_offset = readU32(bytes, 40),
        .event_offset = readU32(bytes, 44),
        .asset_offset = readU32(bytes, 48),
        .total_size = readU32(bytes, 52),
        .master_gain = readF32(bytes, 56),
        .master_dc = readF32(bytes, 60),
        .master_ceiling_db = readF32(bytes, 64),
        .comp_threshold = readF32(bytes, 68),
        .comp_ratio = readF32(bytes, 72),
        .comp_knee = readF32(bytes, 76),
        .comp_attack = readF32(bytes, 80),
        .comp_release = readF32(bytes, 84),
        .comp_makeup = readF32(bytes, 88),
        .delay_time = readF32(bytes, 92),
        .delay_feedback = readF32(bytes, 96),
        .room_size = readF32(bytes, 100),
        .room_lp = readF32(bytes, 104),
        .room_dim = readF32(bytes, 108),
        .room_predelay = readF32(bytes, 112),
        .room_fade = readF32(bytes, 116),
    };
    if (h.sample_rate < 8000 or h.sample_rate > 192000) return null;
    if (h.loop_frames == 0) return null;
    if (h.track_count == 0 or h.track_count > MAX_TRACKS) return null;
    if (h.asset_count > MAX_ASSETS) return null;
    if (h.event_count > MAX_EVENTS) return null;
    if (h.max_voices == 0 or h.max_voices > MAX_VOICES) return null;
    if (h.track_offset < HEADER_SIZE) return null;
    if (h.event_offset < h.track_offset) return null;
    if (h.asset_offset < h.event_offset) return null;
    if (h.pcm_offset < h.asset_offset) return null;
    if (h.total_size < h.pcm_offset) return null;
    return h;
}

fn readU16(bytes: []const u8, at: usize) u16 {
    return @as(u16, bytes[at]) | (@as(u16, bytes[at + 1]) << 8);
}

fn readU32(bytes: []const u8, at: usize) u32 {
    return @as(u32, bytes[at]) |
        (@as(u32, bytes[at + 1]) << 8) |
        (@as(u32, bytes[at + 2]) << 16) |
        (@as(u32, bytes[at + 3]) << 24);
}

fn readF32(bytes: []const u8, at: usize) f32 {
    return @bitCast(readU32(bytes, at));
}

fn readSample(bytes: []const u8, at: usize) f32 {
    const raw: i16 = @bitCast(readU16(bytes, at));
    return @as(f32, @floatFromInt(raw)) / 32768;
}

fn waveform(kind: u8, phase: f32, step: f32) f32 {
    return switch (kind) {
        0 => @sin(phase * 2 * std.math.pi),
        1 => blitTriangle(phase),
        2, 4 => 2 * phase - 1 - polyBlep(phase, step),
        3 => blitSquare(phase, step),
        else => 0,
    };
}

fn blitTriangle(phase: f32) f32 {
    const q = phase - 0.25;
    return 1 - 4 * @abs(q - @round(q));
}

fn blitSquare(phase: f32, step: f32) f32 {
    const naive: f32 = if (phase < 0.5) 1 else -1;
    const fall = phase - 0.5;
    return naive + polyBlep(phase, step) - polyBlep(fall - @floor(fall), step);
}

fn polyBlep(phase: f32, step: f32) f32 {
    const dt = @max(@abs(step), 0.000001);
    if (phase < dt) {
        const x = phase / dt;
        return x + x - x * x - 1;
    }
    if (phase > 1 - dt) {
        const x = (phase - 1) / dt;
        return x * x + x + x + 1;
    }
    return 0;
}

fn onePole(cutoff: f32, sr: f32) f32 {
    const c = clamp(cutoff, 20, sr * 0.45);
    return 1 - @exp(-2 * std.math.pi * c / sr);
}

// Walzer's voice filters: low- and high-pass Q is 1 dB of resonance (10^(1/20)),
// and their coefficients update every 16 frames.
const FILTER_Q: f32 = 1.1220185;
const FILTER_CONTROL: u8 = 16;

// Walzer's ladder filter: four one-pole low-passes in a loop, solved without
// a unit delay. Servus-neon asks for it on its pad and chimes.
const LadderCoef = struct {
    g: f32 = 0,
    beta: f32 = 0,
    k: f32 = 0,
};

const Ladder = struct {
    s: [4]f32 = .{ 0, 0, 0, 0 },
};

fn ladderCoef(hz: f32, resonance: f32, sr: f32) LadderCoef {
    const g = std.math.tan(std.math.pi * clamp(hz / sr, 1e-6, 0.49));
    return .{
        .g = g / (1 + g),
        .beta = 1 / (1 + g),
        .k = 3.95 * (1 - @exp(-@max(resonance, 0) / 8)),
    };
}

fn ladderTick(l: *Ladder, c: LadderCoef, x: f32) f32 {
    const g = c.g;
    const g2 = g * g;
    const sigma = c.beta * (g2 * g * l.s[0] + g2 * l.s[1] + g * l.s[2] + l.s[3]);
    const y4 = (g2 * g2 * x + sigma) / (1 + c.k * g2 * g2);
    var u = x - c.k * y4;
    for (&l.s) |*s| {
        const v = (u - s.*) * g;
        const y = v + s.*;
        s.* = y + v;
        u = y;
    }
    // Resonance thins the low end; this restores roughly the passband level.
    return u * (1 + 0.5 * c.k);
}

const SvfCoef = struct {
    a1: f32 = 0,
    a2: f32 = 0,
    a3: f32 = 0,
    k: f32 = 1,
};

fn svfCoef(hz: f32, q: f32, sr: f32) SvfCoef {
    const g = std.math.tan(std.math.pi * clamp(hz / sr, 1e-6, 0.49));
    const k = 1 / @max(q, 0.01);
    const a1 = 1 / (1 + g * (g + k));
    const a2 = g * a1;
    return .{ .a1 = a1, .a2 = a2, .a3 = g * a2, .k = k };
}

fn svfLow(c: SvfCoef, s: *[2]f32, x: f32) f32 {
    const v3 = x - s[1];
    const v1 = c.a1 * s[0] + c.a2 * v3;
    const v2 = s[1] + c.a2 * s[0] + c.a3 * v3;
    s[0] = 2 * v1 - s[0];
    s[1] = 2 * v2 - s[1];
    return v2;
}

fn hermite(a: f32, b: f32, c: f32, d: f32, t: f32) f32 {
    const c1 = 0.5 * (c - a);
    const c2 = a - 2.5 * b + 2.0 * c - 0.5 * d;
    const c3 = 0.5 * (d - a) + 1.5 * (b - c);
    return ((c3 * t + c2) * t + c1) * t + b;
}

fn seedFromSeq(seq: u64) u32 {
    const s: u32 = @truncate(seq);
    const v = (s +% 1) *% 2654435761;
    return if (v == 0) 1 else v;
}

fn noise(state: *u32) f32 {
    var x = state.*;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    state.* = x;
    return @as(f32, @floatFromInt(x >> 8)) / 8388608.0 - 1;
}

// Walzer's pink noise: three one-pole filters over white noise, 6.6 dB below it.
fn pinkNoise(voice: *Voice) f32 {
    const white = noise(&voice.rng);
    voice.pink[0] = 0.99765 * voice.pink[0] + white * 0.099046;
    voice.pink[1] = 0.963 * voice.pink[1] + white * 0.2965164;
    voice.pink[2] = 0.57 * voice.pink[2] + white * 1.0526913;
    return (voice.pink[0] + voice.pink[1] + voice.pink[2] + white * 0.1848) * 0.25 * 0.468;
}

// Walzer's soft shaper: unity at amount 0, more drive and harder knees as it rises.
fn shapeDrive(amount: f32, x: f32) f32 {
    const a = @min(amount, 0.999);
    const k = 2 * a / (1 - a);
    return (1 + k) * x / (1 + k * @abs(x));
}

fn phaserCoef(hz: f32, sr: f32) f32 {
    const t = std.math.tan(std.math.pi * clamp(hz / sr, 1e-5, 0.49));
    return (1 - t) / (1 + t);
}

fn phaserTick(s: *PhaserState, a: f32, depth: f32, input: f32) f32 {
    var v = input;
    for (0..4) |i| {
        const y = -a * v + s.x[i] + a * s.y[i];
        s.x[i] = v;
        s.y[i] = y;
        v = y;
    }
    return (input + depth * v) / (1 + depth);
}

fn svfHigh(c: SvfCoef, s: *[2]f32, x: f32) f32 {
    const v3 = x - s[1];
    const v1 = c.a1 * s[0] + c.a2 * v3;
    const v2 = s[1] + c.a2 * s[0] + c.a3 * v3;
    s[0] = 2 * v1 - s[0];
    s[1] = 2 * v2 - s[1];
    return x - c.k * v1 - v2;
}

fn lowpassCoefficient(hz: f32, sr: f32) f32 {
    if (hz <= 0 or hz >= 20000 or hz >= sr * 0.4) return 1;
    return 1 - @exp(-2 * std.math.pi * hz / sr);
}

fn highpassCoefficient(hz: f32, sr: f32) f32 {
    if (hz <= 0) return 0;
    if (hz >= sr * 0.4) return 1;
    return 1 - @exp(-2 * std.math.pi * hz / sr);
}

// Tube-like asymmetric saturation, the same curve as walzer's triode.
fn triodeShape(amount: f32, x: f32) f32 {
    const g = 1 + 4 * amount;
    const y = if (x > 0) std.math.tanh(g * x) else g * x / (1 + g * 0.5 * @abs(x));
    return y / @max(@sqrt(g), 1);
}

fn softLimit(x: f32, ceiling: f32) f32 {
    const knee = ceiling * 0.5;
    const magnitude = @abs(x);
    if (magnitude <= knee) return x;
    const room = ceiling - knee;
    const shaped = knee + room * std.math.tanh((magnitude - knee) / room);
    return if (x < 0) -shaped else shaped;
}

fn clamp(x: f32, lo: f32, hi: f32) f32 {
    return @min(@max(x, lo), hi);
}

test "the voice high-pass matches walzer's two-pole response" {
    const sr: f32 = 48000;
    const c = svfCoef(175, FILTER_Q, sr);
    const freqs = [_]f32{ 100, 200 };
    const want = [_]f32{ 0.387, 1.228 };
    for (freqs, want) |hz, expected| {
        var state = [2]f32{ 0, 0 };
        var phase: f32 = 0;
        var sum: f64 = 0;
        var count: usize = 0;
        for (0..48_000) |i| {
            const x = @sin(2 * std.math.pi * phase);
            phase += hz / sr;
            phase -= @floor(phase);
            const y = svfHigh(c, &state, x);
            if (i >= 24_000) {
                sum += @as(f64, y) * @as(f64, y);
                count += 1;
            }
        }
        const gain = @sqrt(sum / @as(f64, @floatFromInt(count))) * @sqrt(@as(f64, 2));
        try std.testing.expectApproxEqAbs(@as(f64, expected), gain, 0.02);
    }
}

test "ADSR uses seconds" {
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), adsr(0.5, 1, 1, 0.1, 0.8, 0.2), 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.6), adsr(1.05, 1, 0.1, 0.1, 0.8, 0.2), 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), adsr(1.2, 1, 0.1, 0.1, 0.8, 0.2), 0.0001);
}

test "soft limiter is transparent below its knee" {
    try std.testing.expectEqual(@as(f32, 0.2), softLimit(0.2, 0.9));
    try std.testing.expect(softLimit(2.0, 0.9) <= 0.9);
    try std.testing.expect(softLimit(-2.0, 0.9) >= -0.9);
}

test "a new engine is not finished" {
    const t = Tune.create(48000) orelse return error.OutOfMemory;
    defer t.destroy();
    try std.testing.expectEqual(@as(i32, 0), tune_is_finished(t));
}

test "finishing publishes the atomic flag" {
    const t = Tune.create(48000) orelse return error.OutOfMemory;
    defer t.destroy();
    t.finished = true;
    t.tail_frames = 0;
    t.active = 0;
    t.advance();
    try std.testing.expect(t.stopped);
    try std.testing.expectEqual(@as(i32, 1), tune_is_finished(t));
}

test "a short blob is not a tune header" {
    var bytes: [8]u8 = @splat(0);
    try std.testing.expect(parseHeader(&bytes) == null);
}

fn putU16(bytes: []u8, at: usize, v: u16) void {
    bytes[at] = @truncate(v);
    bytes[at + 1] = @truncate(v >> 8);
}

fn putU32(bytes: []u8, at: usize, v: u32) void {
    bytes[at] = @truncate(v);
    bytes[at + 1] = @truncate(v >> 8);
    bytes[at + 2] = @truncate(v >> 16);
    bytes[at + 3] = @truncate(v >> 24);
}

fn contentId(bytes: []const u8) u32 {
    var h: u32 = 2166136261;
    for (bytes) |b| {
        h ^= b;
        h *%= 16777619;
    }
    return h;
}

// One sample of 4 mono frames, 0, 16384, -16384, 0.
const test_pcm = [8]u8{ 0, 0, 0x00, 0x40, 0x00, 0xC0, 0, 0 };

fn buildTestBank(out: *[72]u8) void {
    @memset(out[0..], 0);
    @memcpy(out[0..4], "TUNB");
    putU16(out, 4, BANK_VERSION);
    putU16(out, 6, @intCast(BANK_HEADER_SIZE));
    putU32(out, 8, 1);
    putU32(out, 12, @intCast(BANK_HEADER_SIZE));
    putU32(out, 16, BANK_HEADER_SIZE + BANK_ASSET_SIZE);
    putU32(out, 20, test_pcm.len);
    putU32(out, 24, out.len);
    putU32(out, BANK_HEADER_SIZE, 48000);
    putU32(out, BANK_HEADER_SIZE + 4, 4);
    putU16(out, BANK_HEADER_SIZE + 8, 1);
    putU32(out, BANK_HEADER_SIZE + 12, 0);
    putU32(out, BANK_HEADER_SIZE + 16, test_pcm.len);
    putU32(out, BANK_HEADER_SIZE + 20, contentId(&test_pcm));
    @memcpy(out[BANK_HEADER_SIZE + BANK_ASSET_SIZE ..], &test_pcm);
}

fn buildTestSong(out: *[400]u8, in_bank: bool) void {
    buildTestSongWith(out, in_bank, 1, 0);
}

fn buildTestSongWith(out: *[400]u8, in_bank: bool, speed: f32, triode: f32) void {
    const track_offset = HEADER_SIZE;
    const event_offset = track_offset + TRACK_SIZE;
    const asset_offset = event_offset + EVENT_SIZE;
    const pcm_offset = asset_offset + ASSET_SIZE;
    const pcm_bytes: u32 = if (in_bank) 0 else test_pcm.len;
    const total = pcm_offset + pcm_bytes;
    @memset(out[0..], 0);
    @memcpy(out[0..4], "TUNE");
    putU16(out, 4, VERSION);
    putU16(out, 6, @intCast(HEADER_SIZE));
    putU32(out, 8, 48000);
    putU32(out, 12, 48000);
    putU16(out, 20, 1);
    putU16(out, 22, FLAG_LOOP | (if (in_bank) FLAG_BANK else 0));
    putU32(out, 24, 1);
    putU16(out, 28, 1);
    putU16(out, 30, 8);
    putU32(out, 32, pcm_offset);
    putU32(out, 36, pcm_bytes);
    putU32(out, 40, track_offset);
    putU32(out, 44, event_offset);
    putU32(out, 48, asset_offset);
    putU32(out, 52, @intCast(total));
    putU32(out, 56, 0x3f800000); // master gain 1.0
    putU32(out, track_offset + 4, 0x3f800000); // track gain 1.0
    // Event: start 0, gate 48000, track 0, kind 5, note -1, gain 1, pan 0.
    putU32(out, event_offset, 0);
    putU32(out, event_offset + 4, 48000);
    out[event_offset + 10] = KIND_SAMPLE;
    putU32(out, event_offset + 12, 0xbf800000);
    putU32(out, event_offset + 16, 0x3f800000);
    // Envelopes use the packer's defaults.
    putU32(out, event_offset + 24, 0x3a83126f);
    putU32(out, event_offset + 28, 0x3a83126f);
    putU32(out, event_offset + 32, 0x3f800000);
    putU32(out, event_offset + 52, 0x3a83126f);
    putU32(out, event_offset + 56, 0x3a83126f);
    putU32(out, event_offset + 60, 0x3f800000);
    putU32(out, event_offset + 76, 0x3a83126f);
    putU32(out, event_offset + 80, 0x3a83126f);
    putU32(out, event_offset + 84, 0x3f800000);
    putU32(out, event_offset + 96, 0x3a83126f);
    putU32(out, event_offset + 100, 0x3a83126f);
    putU32(out, event_offset + 104, 0x3f800000);
    putU32(out, event_offset + 140, 0x42400000);
    putU32(out, event_offset + 148, @bitCast(speed));
    putU32(out, event_offset + 160, @bitCast(triode));
    putU32(out, event_offset + 168, 0x3f800000); // sample end 1.0
    out[event_offset + 130] = 1;
    // Asset: one mono sample, in the file or in the bank.
    putU32(out, asset_offset, 48000);
    putU32(out, asset_offset + 4, 4);
    putU16(out, asset_offset + 8, 1);
    out[asset_offset + 10] = if (in_bank) ASSET_IN_BANK else 0;
    putU32(out, asset_offset + 12, 0);
    putU32(out, asset_offset + 16, test_pcm.len);
    putU32(out, asset_offset + 20, contentId(&test_pcm));
    if (!in_bank) @memcpy(out[pcm_offset..total], &test_pcm);
}

test "a song reads its sample from a shared bank" {
    var bank: [72]u8 = undefined;
    var song: [400]u8 = undefined;
    buildTestBank(&bank);
    buildTestSong(&song, true);
    const t = Tune.create(48000) orelse return error.OutOfMemory;
    defer t.destroy();
    try std.testing.expect(t.setBank(&bank));
    try std.testing.expect(t.loadMusic(&song));
    var out: [128]f32 = @splat(0);
    t.render(&out);
    var peak: f32 = 0;
    for (out) |s| peak = @max(peak, @abs(s));
    try std.testing.expect(peak > 0.1);
}

fn buildRoomSong(out: *[400]u8) void {
    buildTestSong(out, false);
    putU32(out, 100, 0x40a00000); // room size 5 s
    putU32(out, 104, 0x45fa0000); // room low-pass 8000 Hz
    putU32(out, 108, 0x44610000); // damping 900 Hz
    putU32(out, 112, 0x3c23d70a); // pre-delay 0.01 s
    putU32(out, HEADER_SIZE + TRACK_SIZE + 16, 0x40400000); // gain 3, so the tail is measurable
    putU32(out, HEADER_SIZE + TRACK_SIZE + 120, 0x3f800000); // room send 1
}

test "a room fade softens the start of the tail" {
    var fast: [400]u8 = undefined;
    var faded: [400]u8 = undefined;
    buildRoomSong(&fast);
    buildRoomSong(&faded);
    putU32(&faded, 116, 0x3e4ccccd); // room fade 0.2 s
    const a = Tune.create(48000) orelse return error.OutOfMemory;
    defer a.destroy();
    const b = Tune.create(48000) orelse return error.OutOfMemory;
    defer b.destroy();
    try std.testing.expect(a.loadMusic(&fast));
    try std.testing.expect(b.loadMusic(&faded));
    var out_a: [24000]f32 = @splat(0);
    var out_b: [24000]f32 = @splat(0);
    a.render(&out_a);
    b.render(&out_b);
    var early_a: f64 = 0;
    var early_b: f64 = 0;
    for (out_a[4800..14400]) |v| early_a += v * v;
    for (out_b[4800..14400]) |v| early_b += v * v;
    try std.testing.expect(early_b < early_a * 0.9);
}

test "the ladder filter is stable" {
    var l: Ladder = .{};
    const c = ladderCoef(1000, 1, 48000);
    var peak: f32 = 0;
    for (0..48000) |i| {
        const y = ladderTick(&l, c, if (i < 48) 1 else 0);
        peak = @max(peak, @abs(y));
    }
    try std.testing.expect(std.math.isFinite(peak));
    try std.testing.expect(peak < 2);
}

test "the curved pitch envelope bends its segments" {
    const linear = adsr(0.5, 2, 0, 1, 0, 1);
    const curved = adsrCurved(0.5, 2, 0, 1, 0, 1, true);
    try std.testing.expect(curved < linear * 0.2);
}

test "a file with an unsupported filter type is rejected" {
    var song: [400]u8 = undefined;
    buildTestSong(&song, false);
    song[HEADER_SIZE + TRACK_SIZE + 204] = 2; // 24 dB cascade
    const t = Tune.create(48000) orelse return error.OutOfMemory;
    defer t.destroy();
    try std.testing.expect(!t.loadMusic(&song));
}

test "the room keeps ringing after the voice ends" {
    var song: [400]u8 = undefined;
    buildRoomSong(&song);
    const t = Tune.create(48000) orelse return error.OutOfMemory;
    defer t.destroy();
    try std.testing.expect(t.loadMusic(&song));
    var out: [192000]f32 = @splat(0); // 2 s
    t.render(&out);
    // The sample is four frames long, so after 0.1 s only the room can sound.
    // Check that the tail exists at 0.5 s and is still there at 1.5 s.
    var early: f64 = 0;
    for (out[48000..67200]) |v| early += v * v;
    var late: f64 = 0;
    for (out[144000..163200]) |v| late += v * v;
    try std.testing.expect(@sqrt(early / 19200) > 0.00002);
    try std.testing.expect(@sqrt(late / 19200) > 0.0000002);
}

fn buildLoopSong(out: *[400]u8) void {
    buildTestSongWith(out, false, 1, 0);
    putU32(out, HEADER_SIZE + TRACK_SIZE + 172, 0); // loop start 0 s
    putU32(out, HEADER_SIZE + TRACK_SIZE + 176, 0x3f800000); // loop end 1 s
}

test "a looped sample keeps playing after its end" {
    var song: [400]u8 = undefined;
    buildLoopSong(&song);
    const t = Tune.create(48000) orelse return error.OutOfMemory;
    defer t.destroy();
    try std.testing.expect(t.loadMusic(&song));
    var out: [512]f32 = @splat(0);
    for (0..4) |_| t.render(&out);
    try std.testing.expect(t.active > 0);
}

test "sample speed changes what the voice reads" {
    var slow: [400]u8 = undefined;
    var fast: [400]u8 = undefined;
    buildTestSongWith(&slow, false, 1, 0);
    buildTestSongWith(&fast, false, 2, 0);
    const a = Tune.create(48000) orelse return error.OutOfMemory;
    defer a.destroy();
    const b = Tune.create(48000) orelse return error.OutOfMemory;
    defer b.destroy();
    try std.testing.expect(a.loadMusic(&slow));
    try std.testing.expect(b.loadMusic(&fast));
    var oa: [256]f32 = @splat(0);
    var ob: [256]f32 = @splat(0);
    a.render(&oa);
    b.render(&ob);
    try std.testing.expect(!std.mem.eql(f32, &oa, &ob));
}

test "the triode curve boosts quiet signals and saturates loud ones" {
    try std.testing.expect(triodeShape(4, 0.5) < 0.3);
    try std.testing.expect(triodeShape(4, 0.001) > 0.003);
}

test "triode changes the voice output" {
    var clean: [400]u8 = undefined;
    var driven: [400]u8 = undefined;
    buildTestSongWith(&clean, false, 1, 0);
    buildTestSongWith(&driven, false, 1, 4);
    const a = Tune.create(48000) orelse return error.OutOfMemory;
    defer a.destroy();
    const b = Tune.create(48000) orelse return error.OutOfMemory;
    defer b.destroy();
    try std.testing.expect(a.loadMusic(&clean));
    try std.testing.expect(b.loadMusic(&driven));
    var oa: [64]f32 = @splat(0);
    var ob: [64]f32 = @splat(0);
    a.render(&oa);
    b.render(&ob);
    var peak_a: f32 = 0;
    var peak_b: f32 = 0;
    for (oa) |s| peak_a = @max(peak_a, @abs(s));
    for (ob) |s| peak_b = @max(peak_b, @abs(s));
    try std.testing.expect(peak_a > 0.01);
    try std.testing.expect(peak_b > 0.01);
    try std.testing.expect(!std.mem.eql(f32, &oa, &ob));
}

test "a song that needs a bank fails without one" {
    var song: [400]u8 = undefined;
    buildTestSong(&song, true);
    const t = Tune.create(48000) orelse return error.OutOfMemory;
    defer t.destroy();
    try std.testing.expect(!t.loadMusic(&song));
    try std.testing.expect(std.mem.indexOf(u8, t.errorText(), "sample bank") != null);
}

test "a stale bank fails the load" {
    var bank: [72]u8 = undefined;
    var song: [400]u8 = undefined;
    buildTestBank(&bank);
    buildTestSong(&song, true);
    putU32(&bank, BANK_HEADER_SIZE + 20, 12345);
    const t = Tune.create(48000) orelse return error.OutOfMemory;
    defer t.destroy();
    try std.testing.expect(t.setBank(&bank));
    try std.testing.expect(!t.loadMusic(&song));
    try std.testing.expect(std.mem.indexOf(u8, t.errorText(), "match") != null);
}

test "clearing the bank unloads the song" {
    var bank: [72]u8 = undefined;
    var song: [400]u8 = undefined;
    buildTestBank(&bank);
    buildTestSong(&song, true);
    const t = Tune.create(48000) orelse return error.OutOfMemory;
    defer t.destroy();
    try std.testing.expect(t.setBank(&bank));
    try std.testing.expect(t.loadMusic(&song));
    t.clearBank();
    var out: [256]f32 = @splat(1);
    t.render(&out);
    for (out) |s| try std.testing.expectEqual(@as(f32, 0), s);
}

test "a banked song may not carry PCM" {
    var bank: [72]u8 = undefined;
    var song: [400]u8 = undefined;
    buildTestBank(&bank);
    buildTestSong(&song, false);
    putU16(&song, 22, FLAG_LOOP | FLAG_BANK);
    const t = Tune.create(48000) orelse return error.OutOfMemory;
    defer t.destroy();
    try std.testing.expect(t.setBank(&bank));
    try std.testing.expect(!t.loadMusic(&song));
    try std.testing.expect(std.mem.indexOf(u8, t.errorText(), "carries PCM") != null);
}

test "reset keeps the sample bank" {
    var bank: [72]u8 = undefined;
    var song: [400]u8 = undefined;
    buildTestBank(&bank);
    buildTestSong(&song, true);
    const t = Tune.create(48000) orelse return error.OutOfMemory;
    defer t.destroy();
    try std.testing.expect(t.setBank(&bank));
    try std.testing.expect(t.loadMusic(&song));
    try std.testing.expect(t.reset());
}

// ---------------------------------------------------------------------------
// C ABI

export fn tune_create(sample_rate: i32) callconv(.c) ?*Tune {
    if (sample_rate < 8000 or sample_rate > 192000) return null;
    return Tune.create(@intCast(sample_rate));
}

export fn tune_destroy(tune: ?*Tune) callconv(.c) void {
    if (tune) |t| t.destroy();
}

export fn tune_load_music(tune: ?*Tune, data: ?*const anyopaque, size: usize) callconv(.c) i32 {
    const t = tune orelse return -1;
    const raw = data orelse {
        t.setError("null data");
        return -1;
    };
    const bytes: [*]const u8 = @ptrCast(raw);
    return if (t.loadMusic(bytes[0..size])) 0 else -1;
}

export fn tune_set_bank(tune: ?*Tune, data: ?*const anyopaque, size: usize) callconv(.c) i32 {
    const t = tune orelse return -1;
    const raw = data orelse {
        t.setError("null data");
        return -1;
    };
    const bytes: [*]const u8 = @ptrCast(raw);
    return if (t.setBank(bytes[0..size])) 0 else -1;
}

export fn tune_clear_bank(tune: ?*Tune) callconv(.c) void {
    if (tune) |t| t.clearBank();
}

export fn tune_set_intensity(tune: ?*Tune, value: f32) callconv(.c) void {
    if (tune) |t| t.setIntensity(value);
}

export fn tune_set_filter(tune: ?*Tune, lowpass_hz: f32, highpass_hz: f32) callconv(.c) void {
    if (tune) |t| t.setFilter(lowpass_hz, highpass_hz);
}

export fn tune_render(tune: ?*Tune, out: ?[*]f32, frames: u32) callconv(.c) void {
    const t = tune orelse return;
    const o = out orelse return;
    t.render(o[0 .. @as(usize, frames) * 2]);
}

export fn tune_render_add(tune: ?*Tune, out: ?[*]f32, frames: u32) callconv(.c) void {
    const t = tune orelse return;
    const o = out orelse return;
    t.renderAdd(o[0 .. @as(usize, frames) * 2]);
}

export fn tune_active_voices(tune: ?*const Tune) callconv(.c) u32 {
    return if (tune) |t| t.activeVoices() else 0;
}

export fn tune_sample_rate(tune: ?*const Tune) callconv(.c) i32 {
    return if (tune) |t| @intCast(t.sampleRate()) else 0;
}

export fn tune_loop_frames(tune: ?*const Tune) callconv(.c) u32 {
    return if (tune) |t| t.loopFrames() else 0;
}

export fn tune_tail_frames(tune: ?*const Tune) callconv(.c) u32 {
    return if (tune) |t| t.tailFrames() else 0;
}

export fn tune_is_looping(tune: ?*const Tune) callconv(.c) i32 {
    return if (tune) |t| @intFromBool(t.isLooping()) else 0;
}

export fn tune_reset(tune: ?*Tune) callconv(.c) i32 {
    if (tune) |t| return if (t.reset()) 0 else -1;
    return -1;
}

export fn tune_is_finished(tune: ?*const Tune) callconv(.c) i32 {
    return if (tune) |t| @intFromBool(t.finished_flag.load(.acquire)) else 1;
}

export fn tune_last_error(tune: ?*const Tune) callconv(.c) [*:0]const u8 {
    const t = tune orelse return "no engine";
    return @ptrCast(&t.error_buf);
}
