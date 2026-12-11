//! The `.tune` and `.tunebank` binary formats: sizes, limits, record readers
//! and every check a blob must pass before the engine plays it. See
//! docs/tune-format.md. Nothing here allocates or keeps state; bank.zig
//! decodes a bank file into the PCM that `Bank` describes.
const std = @import("std");

pub const VERSION: u16 = 9;
pub const HEADER_SIZE: usize = 128;
pub const TRACK_SIZE: usize = 8;
pub const BUS_SIZE: usize = 40;
pub const BUS_CHANGE_SIZE: usize = 36;
pub const DUCK_SIZE: usize = 16;
pub const EVENT_SIZE: usize = 284;
pub const ASSET_SIZE: usize = 32;

pub const FLAG_LOOP: u16 = 1;
pub const FLAG_SOFT_LIMIT: u16 = 2;
pub const FLAG_COMPRESSOR: u16 = 4;
pub const FLAG_BANK: u16 = 8;
pub const EVENT_GATED: u8 = 1;
pub const ASSET_IN_BANK: u8 = 1;

/// Walzer's limit. A song's voice slots are allocated at load, as many as
/// its header asks for.
pub const MAX_VOICES: usize = 256;
pub const MAX_TRACKS: usize = 32;
pub const MAX_ASSETS: usize = 256;
pub const MAX_EVENTS: usize = 100_000;
// Walzer's bus limits.
pub const MAX_BUSES: usize = 16;
pub const MAX_BUS_CHANGES: usize = 1024;
pub const MAX_DUCK_TARGETS: usize = 16;
/// Seconds; the longest bus delay.
pub const MAX_DELAY_TIME: f32 = 4;

pub const NO_SAMPLE: u16 = 0xffff;
/// How many `distort_curve` values there are; dsp.Curve names them.
pub const DISTORT_CURVES: u8 = 9;
pub const KIND_SUPERSAW: u8 = 4;
pub const KIND_SAMPLE: u8 = 5;
pub const KIND_PINK: u8 = 6;
pub const KIND_PULSE: u8 = 7;
pub const KIND_WHITE: u8 = 8;
/// An event outside every cut group.
pub const NO_CUT: u16 = 0;

pub const BANK_HEADER_SIZE: usize = 32;
pub const BANK_ASSET_SIZE: usize = 32;
pub const BANK_VERSION: u16 = 2;
pub const MAX_BANK_ASSETS: usize = 4096;
pub const CODEC_PCM16: u8 = 0;
pub const CODEC_VORBIS: u8 = 1;

/// Byte offsets of the event fields the loader, the tests and the reader
/// share. The full table is in docs/tune-format.md.
pub const event_field = struct {
    pub const start = 0;
    pub const dur = 4;
    pub const track = 8;
    pub const kind = 10;
    pub const flags = 11;
    pub const note = 12;
    pub const gain = 16;
    pub const pan = 20;
    pub const attack = 24;
    pub const decay = 28;
    pub const sustain = 32;
    pub const release = 36;
    pub const cutoff = 40;
    pub const highpass = 44;
    pub const lp_env = 48;
    pub const lp_attack = 52;
    pub const lp_decay = 56;
    pub const lp_sustain = 60;
    pub const lp_release = 64;
    pub const fm_amount = 68;
    pub const fm_ratio = 72;
    pub const fm_attack = 76;
    pub const fm_decay = 80;
    pub const fm_sustain = 84;
    pub const fm_release = 88;
    pub const pitch_env = 92;
    pub const pitch_attack = 96;
    pub const pitch_decay = 100;
    pub const pitch_sustain = 104;
    pub const pitch_release = 108;
    pub const shape = 112;
    pub const chorus = 116;
    pub const room_send = 120;
    pub const delay_send = 124;
    pub const sample_index = 128;
    pub const unison = 130;
    pub const detune = 132;
    pub const spread = 136;
    pub const root = 140;
    pub const pitch_anchor = 144;
    pub const speed = 148;
    pub const vib_hz = 152;
    pub const vib_depth = 156;
    pub const triode = 160;
    pub const begin = 164;
    pub const end = 168;
    pub const loop_start = 172;
    pub const loop_end = 176;
    pub const phaser_center = 180;
    pub const phaser_rate = 184;
    pub const phaser_depth = 188;
    pub const phaser_sweep = 192;
    pub const tremolo_hz = 196;
    pub const tremolo_depth = 200;
    pub const filter_kind = 204;
    pub const pitch_curve = 208;
    pub const bus = 212;
    pub const duck_count = 214;
    pub const first_duck = 216;
    pub const postgain = 220;
    pub const pulse_width = 224;
    pub const pulse_rate = 228;
    pub const pulse_sweep = 232;
    pub const noise = 236;
    pub const drive = 240;
    pub const lp_resonance = 244;
    pub const lp_lfo_rate = 248;
    pub const lp_lfo_depth = 252;
    pub const distort = 256;
    pub const distort_gain = 260;
    pub const krush = 264;
    pub const krush_cutoff = 268;
    pub const transient_attack = 272;
    pub const transient_sustain = 276;
    pub const cut = 280;
    pub const distort_curve = 282;
};

/// Byte offsets in a bus record. A bus change is a frame, then the same
/// eight state fields.
pub const bus_field = struct {
    pub const delay_time = 0;
    pub const delay_feedback = 4;
    pub const room_size = 8;
    pub const room_lowpass = 12;
    pub const room_damping = 16;
    pub const room_predelay = 20;
    pub const room_fade = 24;
    pub const room_seed = 28;
    pub const first_change = 32;
    pub const change_count = 36;
};

pub const change_field = struct {
    pub const frame = 0;
    pub const state = 4;
};

pub const duck_field = struct {
    pub const bus = 0;
    pub const depth = 4;
    pub const attack = 8;
    pub const onset = 12;
};

pub const Event = struct {
    start: u32,
    dur: u32,
    track: u16,
    bus: u16,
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
    /// The event's duck triggers: a run in the duck table.
    first_duck: u32,
    duck_count: u16,
    /// Gain after the shapers; `gain` is the level into them.
    postgain: f32,
    /// Walzer's `pw` (0 a square, 1 silent), its LFO rate in Hz and depth.
    pulse_width: f32,
    pulse_rate: f32,
    pulse_sweep: f32,
    /// How much of an oscillator is replaced by pink noise, 0..1.
    noise: f32,
    /// Saturation of the ladder filter's input.
    drive: f32,
    /// Resonance of the low-pass in dB.
    lp_resonance: f32,
    /// A sine LFO on the low-pass cutoff: Hz, and depth in octaves.
    lp_lfo_rate: f32,
    lp_lfo_depth: f32,
    distort: f32,
    distort_gain: f32,
    distort_curve: u8,
    krush: f32,
    krush_cutoff: f32,
    transient_attack: f32,
    transient_sustain: f32,
    /// The cut group, or NO_CUT. A new event closes the gate of every
    /// sounding voice of its group.
    cut: u16,

    /// Walzer starts no voice for an event that cannot be heard; it still
    /// triggers its ducks and chokes its cut group.
    pub fn audible(self: Event) bool {
        return self.gain * self.postgain > 0;
    }

    pub fn isOscillator(self: Event) bool {
        return self.kind <= KIND_SUPERSAW or self.kind == KIND_PULSE;
    }
};

pub const Asset = struct {
    sample_rate: u32,
    frames: u32,
    channels: u16,
    flags: u8,
    pcm_offset: u32,
    pcm_bytes: u32,
    content_id: u32,
};

/// A room's settings. Two bus states with equal settings share one room.
pub const RoomConfig = struct {
    /// RT60 in seconds.
    size: f32,
    lowpass: f32,
    damping: f32,
    predelay: f32,
    fade: f32,
    /// Seeds the noise the room's impulse response is made of.
    seed: u32,

    pub fn eql(a: RoomConfig, b: RoomConfig) bool {
        return a.size == b.size and a.lowpass == b.lowpass and a.damping == b.damping and
            a.predelay == b.predelay and a.fade == b.fade and a.seed == b.seed;
    }
};

/// Every setting of a bus at one point of the loop.
pub const BusState = struct {
    delay_time: f32,
    delay_feedback: f32,
    room: RoomConfig,
};

pub const BusRecord = struct {
    state: BusState,
    first_change: u32,
    change_count: u16,
};

/// The full state of a bus from `frame` of the loop on.
pub const BusChange = struct {
    frame: u32,
    state: BusState,
};

/// One duck trigger: dip `bus` to `1 - depth` over `onset` seconds, then
/// recover over `attack` seconds.
pub const Duck = struct {
    bus: u16,
    depth: f32,
    attack: f32,
    onset: f32,
};

pub const Header = struct {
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
    bus_count: u16,
    bus_offset: u32,
    bus_change_count: u32,
    bus_change_offset: u32,
    duck_count: u32,
    duck_offset: u32,
    seed: u32,
};

/// Why a load failed, as fixed text. The engine keeps one and the C ABI
/// returns it zero-terminated.
pub const Diagnostic = struct {
    buf: [192]u8 = @splat(0),
    len: usize = 0,

    pub fn clear(self: *Diagnostic) void {
        self.len = 0;
        self.buf[0] = 0;
    }

    pub fn set(self: *Diagnostic, message: []const u8) void {
        const n = @min(message.len, self.buf.len - 1);
        @memcpy(self.buf[0..n], message[0..n]);
        self.buf[n] = 0;
        self.len = n;
    }

    pub fn print(self: *Diagnostic, comptime fmt: []const u8, args: anytype) void {
        const written = std.fmt.bufPrint(self.buf[0 .. self.buf.len - 1], fmt, args) catch {
            self.set("load error");
            return;
        };
        self.buf[written.len] = 0;
        self.len = written.len;
    }

    pub fn text(self: *const Diagnostic) []const u8 {
        return self.buf[0..self.len];
    }

    pub fn textZ(self: *const Diagnostic) [*:0]const u8 {
        return @ptrCast(&self.buf);
    }
};

/// A loaded sample bank: its asset table and the decoded PCM of every
/// sample. bank.zig builds one from a .tunebank file.
pub const Bank = struct {
    table: []const u8 = &.{},
    pcm: []const u8 = &.{},

    pub fn present(self: Bank) bool {
        return self.table.len != 0 and self.pcm.len != 0;
    }

    // A song that reads the bank holds a record of each sample it uses. The
    // record must be in the bank the caller set, or the offsets mean nothing.
    fn has(self: Bank, a: Asset) bool {
        var at: usize = 0;
        while (at + BANK_ASSET_SIZE <= self.table.len) : (at += BANK_ASSET_SIZE) {
            if (readU32(self.table, at) == a.sample_rate and
                readU32(self.table, at + 4) == a.frames and
                readU16(self.table, at + 8) == a.channels and
                readU32(self.table, at + 12) == a.pcm_offset and
                readU32(self.table, at + 16) == a.pcm_bytes and
                readU32(self.table, at + 20) == a.content_id)
            {
                return true;
            }
        }
        return false;
    }
};

pub const BankFileError = error{ NotABank, WrongBankVersion, BadBankTable, BadBankSample, BadBankCodec };

/// One sample of a .tunebank: what it decodes to, and its bytes in the file.
pub const BankSample = struct {
    sample_rate: u32,
    frames: u32,
    channels: u16,
    codec: u8,
    /// Where its PCM goes in the decoded image, and how much.
    pcm_offset: u32,
    pcm_bytes: u32,
    data: []const u8,
};

/// A checked view of a .tunebank file. Every record is in range once `open`
/// returns: a known codec, PCM sizes that match the frames, and PCM offsets
/// that lay the samples end to end in table order.
pub const BankFile = struct {
    table: []const u8,
    data: []const u8,
    /// The size of the decoded PCM of all samples.
    pcm_bytes: u32,

    pub fn open(bytes: []const u8) BankFileError!BankFile {
        if (bytes.len < BANK_HEADER_SIZE) return error.NotABank;
        if (!std.mem.eql(u8, bytes[0..4], "TUNB")) return error.NotABank;
        if (readU16(bytes, 4) != BANK_VERSION) return error.WrongBankVersion;
        if (readU16(bytes, 6) < BANK_HEADER_SIZE) return error.BadBankTable;
        const count = readU32(bytes, 8);
        const table_offset = readU32(bytes, 12);
        const data_offset = readU32(bytes, 16);
        const data_bytes = readU32(bytes, 20);
        const total = readU32(bytes, 24);
        if (count > MAX_BANK_ASSETS) return error.BadBankTable;
        if (table_offset < BANK_HEADER_SIZE) return error.BadBankTable;
        const table_end = @as(usize, table_offset) + @as(usize, count) * BANK_ASSET_SIZE;
        const data_end = @as(usize, data_offset) + @as(usize, data_bytes);
        if (data_offset < table_end) return error.BadBankTable;
        if (table_end > bytes.len or data_end > bytes.len or total > bytes.len) return error.BadBankTable;
        const table = bytes[table_offset..table_end];
        var pcm_bytes: u64 = 0;
        for (0..count) |i| {
            const at = i * BANK_ASSET_SIZE;
            const frames = readU32(table, at + 4);
            const channels = readU16(table, at + 8);
            const codec = table[at + 10];
            const size = readU32(table, at + 16);
            const encoded_end = @as(u64, readU32(table, at + 24)) + readU32(table, at + 28);
            if (channels != 1 and channels != 2) return error.BadBankSample;
            if (codec != CODEC_PCM16 and codec != CODEC_VORBIS) return error.BadBankCodec;
            if (@as(u64, size) != @as(u64, frames) * @as(u64, channels) * 2) return error.BadBankSample;
            if (readU32(table, at + 12) != pcm_bytes) return error.BadBankSample;
            if (encoded_end > data_bytes) return error.BadBankSample;
            if (codec == CODEC_PCM16 and readU32(table, at + 28) != size) return error.BadBankSample;
            pcm_bytes += size;
            if (pcm_bytes > std.math.maxInt(u32)) return error.BadBankTable;
        }
        return .{ .table = table, .data = bytes[data_offset..data_end], .pcm_bytes = @intCast(pcm_bytes) };
    }

    pub fn sampleCount(self: BankFile) usize {
        return self.table.len / BANK_ASSET_SIZE;
    }

    pub fn sample(self: BankFile, index: usize) BankSample {
        const at = index * BANK_ASSET_SIZE;
        return .{
            .sample_rate = readU32(self.table, at),
            .frames = readU32(self.table, at + 4),
            .channels = readU16(self.table, at + 8),
            .codec = self.table[at + 10],
            .pcm_offset = readU32(self.table, at + 12),
            .pcm_bytes = readU32(self.table, at + 16),
            .data = self.data[readU32(self.table, at + 24)..][0..readU32(self.table, at + 28)],
        };
    }
};

/// A checked view of a .tune blob: the header and one slice per table. Every
/// index and value a record holds is in range once `open` returns a song, so
/// the engine reads the tables without further checks.
pub const Song = struct {
    header: Header,
    tracks: []const u8,
    buses: []const u8,
    bus_changes: []const u8,
    ducks: []const u8,
    events: []const u8,
    assets: []const u8,
    pcm: []const u8,

    pub fn open(bytes: []const u8, bank: Bank, diag: *Diagnostic) ?Song {
        const h = parseHeader(bytes) orelse {
            diag.set(std.fmt.comptimePrint("not a tune v{d} file", .{VERSION}));
            return null;
        };
        if ((h.flags & FLAG_BANK) != 0) {
            if (!bank.present()) {
                diag.set("song needs a sample bank: set one before loading");
                return null;
            }
            if (h.pcm_bytes != 0) {
                diag.set("banked song carries PCM of its own");
                return null;
            }
        }
        const tracks_end = @as(usize, h.track_offset) + @as(usize, h.track_count) * TRACK_SIZE;
        const buses_end = @as(usize, h.bus_offset) + @as(usize, h.bus_count) * BUS_SIZE;
        const changes_end = @as(usize, h.bus_change_offset) + @as(usize, h.bus_change_count) * BUS_CHANGE_SIZE;
        const ducks_end = @as(usize, h.duck_offset) + @as(usize, h.duck_count) * DUCK_SIZE;
        const events_end = @as(usize, h.event_offset) + @as(usize, h.event_count) * EVENT_SIZE;
        const assets_end = @as(usize, h.asset_offset) + @as(usize, h.asset_count) * ASSET_SIZE;
        const pcm_end = @as(usize, h.pcm_offset) + @as(usize, h.pcm_bytes);
        if (tracks_end > bytes.len or buses_end > bytes.len or changes_end > bytes.len or
            ducks_end > bytes.len or events_end > bytes.len or assets_end > bytes.len or
            pcm_end > bytes.len or h.total_size > bytes.len)
        {
            diag.set("table or PCM outside the file");
            return null;
        }
        if (h.track_offset < HEADER_SIZE or h.bus_offset < tracks_end or
            h.bus_change_offset < buses_end or h.duck_offset < changes_end or
            h.event_offset < ducks_end or h.asset_offset < events_end or
            h.pcm_offset < assets_end)
        {
            diag.set("tables overlap or are out of order");
            return null;
        }
        const song: Song = .{
            .header = h,
            .tracks = bytes[h.track_offset..tracks_end],
            .buses = bytes[h.bus_offset..buses_end],
            .bus_changes = bytes[h.bus_change_offset..changes_end],
            .ducks = bytes[h.duck_offset..ducks_end],
            .events = bytes[h.event_offset..events_end],
            .assets = bytes[h.asset_offset..assets_end],
            .pcm = bytes[h.pcm_offset..pcm_end],
        };
        if (!std.math.isFinite(h.master_gain) or !std.math.isFinite(h.master_dc) or
            !std.math.isFinite(h.master_ceiling_db))
        {
            diag.set("non-finite master value");
            return null;
        }
        if (!song.checkAssets(bank, diag)) return null;
        if (!song.checkBuses(diag)) return null;
        for (0..h.duck_count) |i| {
            if (!validDuck(song.duck(i), h.bus_count)) {
                diag.print("duck {d} has a field outside its range", .{i});
                return null;
            }
        }
        for (0..h.event_count) |i| {
            if (!validEvent(song.event(i), h)) {
                diag.print("event {d} has a field outside its range", .{i});
                return null;
            }
        }
        return song;
    }

    fn checkAssets(self: Song, bank: Bank, diag: *Diagnostic) bool {
        for (0..self.header.asset_count) |i| {
            const a = self.asset(i);
            if (a.channels != 1 and a.channels != 2) {
                diag.set("asset channel count is not 1 or 2");
                return false;
            }
            if (@as(u64, a.pcm_bytes) != @as(u64, a.frames) * @as(u64, a.channels) * 2) {
                diag.set("asset PCM size does not match its frames");
                return false;
            }
            if ((a.flags & ASSET_IN_BANK) != 0) {
                if (!bank.present()) {
                    diag.set("song needs a sample bank: set one before loading");
                    return false;
                }
                if (@as(usize, a.pcm_offset) + @as(usize, a.pcm_bytes) > bank.pcm.len) {
                    diag.set("asset PCM outside the sample bank");
                    return false;
                }
                if (!bank.has(a)) {
                    diag.set("sample bank does not match the song");
                    return false;
                }
            } else if (@as(usize, a.pcm_offset) + @as(usize, a.pcm_bytes) > self.header.pcm_bytes) {
                diag.set("asset PCM outside the PCM block");
                return false;
            }
        }
        return true;
    }

    fn checkBuses(self: Song, diag: *Diagnostic) bool {
        const h = self.header;
        for (0..h.bus_count) |i| {
            const b = self.bus(i);
            if (!validBusState(b.state)) {
                diag.print("bus {d} has a field outside its range", .{i});
                return false;
            }
            if (b.change_count > MAX_BUS_CHANGES or
                @as(u64, b.first_change) + b.change_count > h.bus_change_count)
            {
                diag.print("bus {d} names changes outside the table", .{i});
                return false;
            }
            var last: u32 = 0;
            for (0..b.change_count) |c| {
                const change = self.busChange(b.first_change + c);
                if (change.frame < last or change.frame >= h.loop_frames or
                    !validBusState(change.state))
                {
                    diag.print("bus {d} change {d} is out of order or out of range", .{ i, c });
                    return false;
                }
                last = change.frame;
            }
        }
        return true;
    }

    pub fn event(self: Song, index: usize) Event {
        return eventAt(self.events, index);
    }

    pub fn asset(self: Song, index: usize) Asset {
        return assetAt(self.assets, index);
    }

    pub fn bus(self: Song, index: usize) BusRecord {
        const at = index * BUS_SIZE;
        return .{
            .state = busStateAt(self.buses, at),
            .first_change = readU32(self.buses, at + bus_field.first_change),
            .change_count = readU16(self.buses, at + bus_field.change_count),
        };
    }

    /// The change records of one bus, in time order.
    pub fn busChanges(self: Song, record: BusRecord) []const u8 {
        const from = @as(usize, record.first_change) * BUS_CHANGE_SIZE;
        return self.bus_changes[from..][0 .. @as(usize, record.change_count) * BUS_CHANGE_SIZE];
    }

    pub fn busChange(self: Song, index: usize) BusChange {
        return busChangeAt(self.bus_changes, index);
    }

    pub fn duck(self: Song, index: usize) Duck {
        return duckAt(self.ducks, index);
    }
};

pub fn busChangeAt(table: []const u8, index: usize) BusChange {
    const at = index * BUS_CHANGE_SIZE;
    return .{
        .frame = readU32(table, at + change_field.frame),
        .state = busStateAt(table, at + change_field.state),
    };
}

pub fn duckAt(table: []const u8, index: usize) Duck {
    const at = index * DUCK_SIZE;
    return .{
        .bus = readU16(table, at + duck_field.bus),
        .depth = readF32(table, at + duck_field.depth),
        .attack = readF32(table, at + duck_field.attack),
        .onset = readF32(table, at + duck_field.onset),
    };
}

fn busStateAt(bytes: []const u8, at: usize) BusState {
    return .{
        .delay_time = readF32(bytes, at + bus_field.delay_time),
        .delay_feedback = readF32(bytes, at + bus_field.delay_feedback),
        .room = .{
            .size = readF32(bytes, at + bus_field.room_size),
            .lowpass = readF32(bytes, at + bus_field.room_lowpass),
            .damping = readF32(bytes, at + bus_field.room_damping),
            .predelay = readF32(bytes, at + bus_field.room_predelay),
            .fade = readF32(bytes, at + bus_field.room_fade),
            .seed = readU32(bytes, at + bus_field.room_seed),
        },
    };
}

fn inRange(x: f32, lo: f32, hi: f32) bool {
    return finite(x) and x >= lo and x <= hi;
}

// Walzer's ranges for the bus fields.
fn validBusState(s: BusState) bool {
    return inRange(s.delay_time, 0.001, MAX_DELAY_TIME) and
        inRange(s.delay_feedback, 0, 0.98) and
        inRange(s.room.size, 0.1, 10) and
        inRange(s.room.lowpass, 30, 20000) and
        inRange(s.room.damping, 30, 20000) and
        inRange(s.room.predelay, 0, 1) and
        inRange(s.room.fade, 0, 5);
}

fn validDuck(d: Duck, bus_count: u16) bool {
    return d.bus < bus_count and inRange(d.depth, 0, 1) and
        inRange(d.attack, 0, 10) and inRange(d.onset, 0, 10);
}

fn validEvent(e: Event, h: Header) bool {
    if (e.track >= h.track_count) return false;
    if (e.bus >= h.bus_count) return false;
    if (e.duck_count > MAX_DUCK_TARGETS) return false;
    if (@as(u64, e.first_duck) + e.duck_count > h.duck_count) return false;
    if (e.start >= h.loop_frames) return false;
    if (e.dur == 0) return false;
    if (e.kind > KIND_WHITE) return false;
    if (e.kind == KIND_SAMPLE and e.sample_index >= h.asset_count) return false;
    if (e.unison < 1 or e.unison > 8) return false;
    if (!finite(e.gain) or e.gain < 0 or e.gain > 4) return false;
    if (!finite(e.pan) or e.pan < -1 or e.pan > 1) return false;
    // Envelope times may be zero, as in walzer.
    if (!inRange(e.attack, 0, 2048) or !inRange(e.decay, 0, 2048) or !inRange(e.release, 0, 2048)) return false;
    if (!finite(e.sustain) or e.sustain < 0 or e.sustain > 1) return false;
    const sr_hz: f32 = @floatFromInt(h.sample_rate);
    if (!finite(e.cutoff) or e.cutoff < 0 or e.cutoff > sr_hz / 2) return false;
    if (!finite(e.highpass) or e.highpass < 0 or e.highpass > sr_hz / 2) return false;
    if (!inRange(e.lp_attack, 0, 2048) or !inRange(e.lp_decay, 0, 2048) or !inRange(e.lp_release, 0, 2048)) return false;
    if (!inRange(e.lp_env, -16, 16)) return false;
    if (!finite(e.lp_sustain) or e.lp_sustain < 0 or e.lp_sustain > 1) return false;
    if (!inRange(e.fm_attack, 0, 60) or !inRange(e.fm_decay, 0, 60) or !inRange(e.fm_release, 0, 60)) return false;
    if (!inRange(e.fm_amount, 0, 100) or !inRange(e.fm_ratio, 0.001, 100)) return false;
    if (!inRange(e.pitch_env, -96, 96)) return false;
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
    if (!finite(e.detune) or e.detune < 0 or e.detune > 24) return false;
    if (!finite(e.spread) or e.spread < 0 or e.spread > 1) return false;
    if (!finite(e.speed) or @abs(e.speed) < 0.05 or @abs(e.speed) > 32) return false;
    if (!finite(e.begin) or e.begin < 0 or e.begin > 1) return false;
    if (!finite(e.end) or e.end < 0 or e.end > 1) return false;
    if (!finite(e.loop_start) or e.loop_start < 0 or e.loop_start > 3600) return false;
    if (!finite(e.loop_end) or e.loop_end < e.loop_start or e.loop_end > 3600) return false;
    if (!finite(e.phaser_center) or e.phaser_center < 0 or e.phaser_center > sr_hz / 2) return false;
    if (!finite(e.phaser_rate) or e.phaser_rate < 0 or e.phaser_rate > 100) return false;
    if (!finite(e.phaser_depth) or e.phaser_depth < 0 or e.phaser_depth > 1) return false;
    if (!finite(e.phaser_sweep) or e.phaser_sweep < 0 or e.phaser_sweep > sr_hz / 2) return false;
    if (!finite(e.tremolo_hz) or e.tremolo_hz < 0 or e.tremolo_hz > 1000) return false;
    if (!finite(e.tremolo_depth) or e.tremolo_depth < 0 or e.tremolo_depth > 2) return false;
    if (!finite(e.vib_hz) or e.vib_hz < 0 or e.vib_hz > 100) return false;
    if (!finite(e.vib_depth) or @abs(e.vib_depth) > 24) return false;
    if (!finite(e.triode) or e.triode < 0 or e.triode > 10) return false;
    if (!inRange(e.postgain, 0, 4)) return false;
    if (!inRange(e.pulse_width, 0, 1) or !inRange(e.pulse_rate, 0, 100) or
        !inRange(e.pulse_sweep, 0, 1)) return false;
    if (!inRange(e.noise, 0, 1) or !inRange(e.drive, 0, 10)) return false;
    if (!inRange(e.lp_resonance, 0, 50)) return false;
    if (!inRange(e.lp_lfo_rate, 0, 100) or !inRange(e.lp_lfo_depth, -8, 8)) return false;
    if (!inRange(e.distort, 0, 50) or !inRange(e.distort_gain, 0, 10)) return false;
    if (e.distort_curve >= DISTORT_CURVES) return false;
    if (!inRange(e.krush, 0, 1) or !inRange(e.krush_cutoff, 20, 20000)) return false;
    if (!inRange(e.transient_attack, -1, 1) or !inRange(e.transient_sustain, -1, 1)) return false;
    return true;
}

fn finite(x: f32) bool {
    return std.math.isFinite(x);
}

pub fn assetAt(table: []const u8, index: usize) Asset {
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

pub fn eventAt(table: []const u8, index: usize) Event {
    const f = event_field;
    const e = table[index * EVENT_SIZE ..][0..EVENT_SIZE];
    return .{
        .start = readU32(e, f.start),
        .dur = readU32(e, f.dur),
        .track = readU16(e, f.track),
        .kind = e[f.kind],
        .flags = e[f.flags],
        .note = readF32(e, f.note),
        .gain = readF32(e, f.gain),
        .pan = readF32(e, f.pan),
        .attack = readF32(e, f.attack),
        .decay = readF32(e, f.decay),
        .sustain = readF32(e, f.sustain),
        .release = readF32(e, f.release),
        .cutoff = readF32(e, f.cutoff),
        .highpass = readF32(e, f.highpass),
        .lp_env = readF32(e, f.lp_env),
        .lp_attack = readF32(e, f.lp_attack),
        .lp_decay = readF32(e, f.lp_decay),
        .lp_sustain = readF32(e, f.lp_sustain),
        .lp_release = readF32(e, f.lp_release),
        .fm_amount = readF32(e, f.fm_amount),
        .fm_ratio = readF32(e, f.fm_ratio),
        .fm_attack = readF32(e, f.fm_attack),
        .fm_decay = readF32(e, f.fm_decay),
        .fm_sustain = readF32(e, f.fm_sustain),
        .fm_release = readF32(e, f.fm_release),
        .pitch_env = readF32(e, f.pitch_env),
        .pitch_attack = readF32(e, f.pitch_attack),
        .pitch_decay = readF32(e, f.pitch_decay),
        .pitch_sustain = readF32(e, f.pitch_sustain),
        .pitch_release = readF32(e, f.pitch_release),
        .shape = readF32(e, f.shape),
        .chorus = readF32(e, f.chorus),
        .room_send = readF32(e, f.room_send),
        .delay_send = readF32(e, f.delay_send),
        .sample_index = readU16(e, f.sample_index),
        .unison = e[f.unison],
        .detune = readF32(e, f.detune),
        .spread = readF32(e, f.spread),
        .root = readF32(e, f.root),
        .pitch_anchor = readF32(e, f.pitch_anchor),
        .speed = readF32(e, f.speed),
        .vib_hz = readF32(e, f.vib_hz),
        .vib_depth = readF32(e, f.vib_depth),
        .triode = readF32(e, f.triode),
        .begin = readF32(e, f.begin),
        .end = readF32(e, f.end),
        .loop_start = readF32(e, f.loop_start),
        .loop_end = readF32(e, f.loop_end),
        .phaser_center = readF32(e, f.phaser_center),
        .phaser_rate = readF32(e, f.phaser_rate),
        .phaser_depth = readF32(e, f.phaser_depth),
        .phaser_sweep = readF32(e, f.phaser_sweep),
        .tremolo_hz = readF32(e, f.tremolo_hz),
        .tremolo_depth = readF32(e, f.tremolo_depth),
        .filter_kind = e[f.filter_kind],
        .pitch_curve = readF32(e, f.pitch_curve),
        .bus = readU16(e, f.bus),
        .duck_count = readU16(e, f.duck_count),
        .first_duck = readU32(e, f.first_duck),
        .postgain = readF32(e, f.postgain),
        .pulse_width = readF32(e, f.pulse_width),
        .pulse_rate = readF32(e, f.pulse_rate),
        .pulse_sweep = readF32(e, f.pulse_sweep),
        .noise = readF32(e, f.noise),
        .drive = readF32(e, f.drive),
        .lp_resonance = readF32(e, f.lp_resonance),
        .lp_lfo_rate = readF32(e, f.lp_lfo_rate),
        .lp_lfo_depth = readF32(e, f.lp_lfo_depth),
        .distort = readF32(e, f.distort),
        .distort_gain = readF32(e, f.distort_gain),
        .distort_curve = e[f.distort_curve],
        .krush = readF32(e, f.krush),
        .krush_cutoff = readF32(e, f.krush_cutoff),
        .transient_attack = readF32(e, f.transient_attack),
        .transient_sustain = readF32(e, f.transient_sustain),
        .cut = readU16(e, f.cut),
    };
}

pub fn parseHeader(bytes: []const u8) ?Header {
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
        .bus_count = readU16(bytes, 92),
        .bus_offset = readU32(bytes, 96),
        .bus_change_count = readU32(bytes, 100),
        .bus_change_offset = readU32(bytes, 104),
        .duck_count = readU32(bytes, 108),
        .duck_offset = readU32(bytes, 112),
        .seed = readU32(bytes, 116),
    };
    if (h.sample_rate < 8000 or h.sample_rate > 192000) return null;
    if (h.loop_frames == 0) return null;
    if (h.track_count == 0 or h.track_count > MAX_TRACKS) return null;
    if (h.bus_count == 0 or h.bus_count > MAX_BUSES) return null;
    if (h.bus_change_count > MAX_BUSES * MAX_BUS_CHANGES) return null;
    if (h.duck_count > MAX_EVENTS * MAX_DUCK_TARGETS) return null;
    if (h.asset_count > MAX_ASSETS) return null;
    if (h.event_count > MAX_EVENTS) return null;
    if (h.max_voices == 0 or h.max_voices > MAX_VOICES) return null;
    if (h.total_size < h.pcm_offset) return null;
    return h;
}

pub fn readU16(bytes: []const u8, at: usize) u16 {
    return @as(u16, bytes[at]) | (@as(u16, bytes[at + 1]) << 8);
}

pub fn readU32(bytes: []const u8, at: usize) u32 {
    return @as(u32, bytes[at]) |
        (@as(u32, bytes[at + 1]) << 8) |
        (@as(u32, bytes[at + 2]) << 16) |
        (@as(u32, bytes[at + 3]) << 24);
}

pub fn readF32(bytes: []const u8, at: usize) f32 {
    return @bitCast(readU32(bytes, at));
}

pub fn readSample(bytes: []const u8, at: usize) f32 {
    const raw: i16 = @bitCast(readU16(bytes, at));
    return @as(f32, @floatFromInt(raw)) / 32768;
}

test "a short blob is not a tune header" {
    var bytes: [8]u8 = @splat(0);
    try std.testing.expect(parseHeader(&bytes) == null);
}
