#!/usr/bin/env node
// Score v2 JSON -> tune binary v9.
//
// The runtime reads no JSON and no strings. Every value it needs is a fixed
// field at a fixed offset. Asset IDs, track names and song titles stay in the
// build log; they never reach the audio path.
//
// By default the song carries its own PCM. With `--bank shared.tunebank` the
// samples go into one shared bank instead, as Ogg Vorbis, so 100 songs that
// use the same samples store them once; the song keeps only a reference to
// each.
//
// Supported:
//   waves: sine, triangle, sawtooth, square, pulse (pw, pwrate, pwsweep),
//   supersaw, white and pink noise; a noise share in any oscillator
//   samples: mono/stereo inline PCM, root, gated, begin/end, loop, reverse
//   up to 16 buses, each with a delay and walzer's generated room (size,
//   low-pass, damping, pre-delay, fade, seed), timed bus changes, and
//   ducking of up to 16 buses per event
//   12 dB or ladder low-pass with resonance, drive, an envelope and an LFO,
//   high-pass, pitch envelope with pcurve, vibrato, FM
//   shape, distort, triode, krush, chorus, transient, tremolo, phaser
//   cut groups
//   master DC, compressor and soft clip
// Everything else is a build error. No silent drops.
import { readFileSync, writeFileSync } from "node:fs";
import { encodeVorbis } from "./ogg-vorbis.mjs";

const positional = [];
let bankPath = null;
const argv = process.argv.slice(2);
for (let i = 0; i < argv.length; i++) {
  if (argv[i] === "--bank") {
    bankPath = argv[++i];
    if (!bankPath) {
      console.error("tunepack: --bank needs a path");
      process.exit(2);
    }
  } else {
    positional.push(argv[i]);
  }
}
const [scorePath, outPath] = positional;
if (!scorePath || !outPath || positional.length > 2) {
  console.error("usage: tunepack.mjs <score.json> <out.tune> [--bank <bank.tunebank>]");
  process.exit(2);
}

const HEADER = 128;
const TRACK = 8;
const BUS = 40;
const BUS_CHANGE = 36;
const DUCK = 16;
const EVENT = 284;
const ASSET = 32;
const MAGIC = "TUNE";
const VERSION = 9;
const MAX_BUSES = 16;
const MAX_BUS_CHANGES = 1024;
// Walzer's budget for the distinct rooms of a score.
const MAX_ROOMS = 16;
const MAX_ROOM_SECONDS = 40;
const MAX_DUCK_TARGETS = 16;
const RATE = 48000;
const FLAG_LOOP = 1;
const FLAG_SOFT = 2;
const FLAG_COMPRESSOR = 4;
const FLAG_BANK = 8;
const ASSET_IN_BANK = 1;
const BANK_MAGIC = "TUNB";
const BANK_VERSION = 2;
const BANK_HEADER = 32;
const BANK_ASSET = 32;
const CODEC_VORBIS = 1;
// libvorbis VBR quality for bank samples, about 160 kbit/s for 44.1 kHz stereo.
const BANK_VORBIS_QUALITY = 5;

// FNV-1a of the PCM bytes. The engine checks it against the bank, so a song
// packed against one bank fails on another instead of playing noise.
function contentId(bytes) {
  let h = 2166136261;
  for (let i = 0; i < bytes.length; i++) {
    h ^= bytes[i];
    h = Math.imul(h, 16777619) >>> 0;
  }
  return h >>> 0;
}

// A bank holds each sample as an Ogg Vorbis stream (or as PCM16, which the
// engine also reads). Its records describe the decoded PCM: `pcmOffset` is
// where the sample starts in the PCM image the engine builds when it loads
// the bank, the sum of the PCM sizes of the records before it.
function readBank(path) {
  let bytes;
  try {
    bytes = readFileSync(path);
  } catch (error) {
    if (error.code !== "ENOENT") throw error;
    return { records: [], pcmBytes: 0 };
  }
  if (bytes.length < BANK_HEADER || bytes.toString("ascii", 0, 4) !== BANK_MAGIC) {
    console.error(`tunepack: ${path}: not a sample bank`);
    process.exit(1);
  }
  if (bytes.readUInt16LE(4) !== BANK_VERSION) {
    console.error(
      `tunepack: ${path}: bank version ${bytes.readUInt16LE(4)} is not ${BANK_VERSION}; ` +
        "delete the bank and pack its songs again",
    );
    process.exit(1);
  }
  const count = bytes.readUInt32LE(8);
  const tableOffset = bytes.readUInt32LE(12);
  const dataOffset = bytes.readUInt32LE(16);
  const dataBytes = bytes.readUInt32LE(20);
  const total = bytes.readUInt32LE(24);
  if (
    tableOffset < BANK_HEADER ||
    dataOffset < tableOffset + count * BANK_ASSET ||
    tableOffset + count * BANK_ASSET > bytes.length ||
    dataOffset + dataBytes > bytes.length ||
    total > bytes.length
  ) {
    console.error(`tunepack: ${path}: sample bank tables are outside the file`);
    process.exit(1);
  }
  const records = [];
  let pcmBytes = 0;
  for (let i = 0; i < count; i++) {
    const at = tableOffset + i * BANK_ASSET;
    const record = {
      sampleRate: bytes.readUInt32LE(at),
      frames: bytes.readUInt32LE(at + 4),
      channels: bytes.readUInt16LE(at + 8),
      codec: bytes.readUInt8(at + 10),
      pcmOffset: bytes.readUInt32LE(at + 12),
      pcmBytes: bytes.readUInt32LE(at + 16),
      contentId: bytes.readUInt32LE(at + 20),
    };
    const offset = bytes.readUInt32LE(at + 24);
    const size = bytes.readUInt32LE(at + 28);
    if (record.pcmOffset !== pcmBytes || offset + size > dataBytes) {
      console.error(`tunepack: ${path}: sample ${i} of the bank is outside its data`);
      process.exit(1);
    }
    record.data = bytes.subarray(dataOffset + offset, dataOffset + offset + size);
    pcmBytes += record.pcmBytes;
    records.push(record);
  }
  return { records, pcmBytes };
}

function writeBank(path, bank) {
  const tableOffset = BANK_HEADER;
  const dataOffset = tableOffset + bank.records.length * BANK_ASSET;
  const dataBytes = bank.records.reduce((sum, r) => sum + r.data.length, 0);
  const total = dataOffset + dataBytes;
  if (total > 0xffffffff || bank.pcmBytes > 0xffffffff) {
    console.error("tunepack: the sample bank is larger than 4 GiB");
    process.exit(1);
  }
  const out = Buffer.alloc(total);
  out.write(BANK_MAGIC, 0, "ascii");
  out.writeUInt16LE(BANK_VERSION, 4);
  out.writeUInt16LE(BANK_HEADER, 6);
  out.writeUInt32LE(bank.records.length, 8);
  out.writeUInt32LE(tableOffset, 12);
  out.writeUInt32LE(dataOffset, 16);
  out.writeUInt32LE(dataBytes, 20);
  out.writeUInt32LE(total, 24);
  let offset = 0;
  bank.records.forEach((r, i) => {
    const at = tableOffset + i * BANK_ASSET;
    out.writeUInt32LE(r.sampleRate, at);
    out.writeUInt32LE(r.frames, at + 4);
    out.writeUInt16LE(r.channels, at + 8);
    out.writeUInt8(r.codec, at + 10);
    out.writeUInt32LE(r.pcmOffset, at + 12);
    out.writeUInt32LE(r.pcmBytes, at + 16);
    out.writeUInt32LE(r.contentId, at + 20);
    out.writeUInt32LE(offset, at + 24);
    out.writeUInt32LE(r.data.length, at + 28);
    r.data.copy(out, dataOffset + offset);
    offset += r.data.length;
  });
  writeFileSync(path, out);
}

// One copy of each distinct sample. The bank keeps no PCM to compare with,
// so a sample is the same when its content id and its shape are. A new
// sample goes after the others: songs packed earlier keep their offsets.
async function addToBank(bank, bytes, sampleRate, frames, channels) {
  const id = contentId(bytes);
  const found = bank.records.find(
    (r) =>
      r.contentId === id &&
      r.sampleRate === sampleRate &&
      r.frames === frames &&
      r.channels === channels &&
      r.pcmBytes === bytes.length,
  );
  if (found) return { pcmOffset: found.pcmOffset, added: false };
  let data;
  try {
    data = await encodeVorbis(bytes, channels, sampleRate, BANK_VORBIS_QUALITY);
  } catch (error) {
    console.error(`tunepack: ${error.message}`);
    process.exit(1);
  }
  const pcmOffset = bank.pcmBytes;
  bank.records.push({
    sampleRate,
    frames,
    channels,
    codec: CODEC_VORBIS,
    pcmOffset,
    pcmBytes: bytes.length,
    contentId: id,
    data,
  });
  bank.pcmBytes += bytes.length;
  return { pcmOffset, added: true };
}

const KIND_SAMPLE = 5;
const WAVES = { sine: 0, triangle: 1, sawtooth: 2, square: 3, supersaw: 4, pink: 6, pulse: 7, white: 8 };
const NOISE_KINDS = new Set([WAVES.pink, WAVES.white]);
// Walzer's `distorttype` names, in the order of the engine's curves.
const DISTORT_CURVES = ["scurve", "soft", "hard", "cubic", "diode", "asym", "fold", "sinefold", "chebyshev"];
const PARAMS = new Set([
  "gain", "postgain", "pan",
  "attack", "decay", "sustain", "release",
  "lpf", "hpf",
  "lpenv", "lpattack", "lpdecay", "lpsustain", "lprelease",
  "fmi", "fmh", "fmattack", "fmdecay", "fmsustain", "fmrelease",
  "penv", "pattack", "pdecay", "psustain", "prelease", "panchor",
  "shape", "chorus", "room", "delay",
  "unison", "detune", "spread",
  "velocity", "speed", "vib", "vibmod", "triode",
  "begin", "end",
  "phasercenter", "phaserrate", "phaserdepth", "phasersweep",
  "tremolo", "tremolodepth",
  "ftype", "pcurve",
  "lpq", "drive", "lpdepth", "lprate",
  "pw", "pwrate", "pwsweep", "noise",
  "distort", "distortvol", "distorttype", "krush", "kcutoff",
  "transient", "cut",
]);
// Controls that may be an array: `transient` is one value or [attack, sustain].
const ARRAY_PARAMS = new Set(["transient"]);
// The duck controls take one value or one value per target bus.
const DUCK_PARAMS = new Set(["duckbus", "duckdepth", "duckattack", "duckonset"]);

const errors = [];
const fail = (message) => errors.push(message);
const isNum = (v) => typeof v === "number" && Number.isFinite(v);
const value = (v, fallback) => (v === undefined ? fallback : v);
const check = (path, v, lo, hi) => {
  if (!isNum(v)) {
    fail(`${path}: not a finite number (${JSON.stringify(v)})`);
    return 0;
  }
  if (v < lo || v > hi) {
    fail(`${path}: ${v} outside ${lo}..${hi}`);
    return 0;
  }
  return v;
};
const param = (path, p, key, fallback, lo, hi) =>
  p[key] === undefined ? fallback : check(`${path}.p.${key}`, p[key], lo, hi);

const score = JSON.parse(readFileSync(scorePath, "utf8"));
if (score.version !== 2) fail(`version: must be 2, got ${score.version}`);
const seconds = check("seconds", score.seconds, 0.0001, 2048);
const loop = score.loop !== false;
const loopFrames = Math.max(1, Math.round(seconds * RATE));
// Walzer seeds each voice's random stream from the score seed.
const seed = value(score.seed, 1);
if (!Number.isInteger(seed) || seed < 0 || seed > 0xffffffff) fail(`seed: ${seed} is not a 32-bit integer`);
const tailFrames = loop ? 0 : Math.max(0, Math.round(value(score.tail, 0) * RATE));
if (tailFrames > 15 * RATE) fail(`tail: ${score.tail} is longer than 15 s`);

const tracks = score.tracks;
if (!Array.isArray(tracks) || tracks.length < 1 || tracks.length > 32) {
  fail("tracks: needs 1..32 entries");
}
const trackCount = Array.isArray(tracks) ? tracks.length : 0;

const maxPolyphony = value(score.maxPolyphony, 64);
if (!Number.isInteger(maxPolyphony) || maxPolyphony < 1 || maxPolyphony > 256) {
  fail(`maxPolyphony: ${maxPolyphony} is outside 1..256`);
}

const master = score.master ?? {};
if (master.limiter === "hard") fail('master.limiter: "hard" is not in this slice');
if (master.limiter && !["soft", "none"].includes(master.limiter)) {
  fail(`master.limiter: unknown value ${JSON.stringify(master.limiter)}`);
}
const masterGain = check("master.gain", value(master.gain, 1), 0, 4);
const masterDc = check("master.dc", value(master.dc, 5), 0, 100);
const ceilingDb = check("master.ceiling", value(master.ceiling, 0), -24, 0);
const comp = master.compressor;
const compressor = comp
  ? {
      threshold: check("master.compressor.threshold", comp.threshold, -60, 0),
      ratio: check("master.compressor.ratio", comp.ratio, 1, 20),
      knee: check("master.compressor.knee", comp.knee, 0, 40),
      attack: check("master.compressor.attack", comp.attack, 0, 1),
      release: check("master.compressor.release", comp.release, 0, 5),
      makeup: check("master.compressor.makeup", value(comp.makeup, 0), -24, 24),
    }
  : { threshold: 0, ratio: 1, knee: 0, attack: 0.01, release: 0.1, makeup: 0 };

// Bus fields with walzer's ranges and defaults: a 0.25 s delay with 0.5
// feedback, so a delay send is never silently dropped, and default_room:
// 1.8 s, 15 kHz, 1 kHz damping, 0.1 s fade, and the score's seed for the
// noise of its impulse response. Only walzer's generated room is supported:
// the algorithmic room (`roomtype`) and a room from a recorded impulse
// response (`ir`, `irbegin`, `irspeed`) are errors.
const BUS_FIELDS = {
  delaytime: { fallback: 0.25, lo: 0.001, hi: 4 },
  delayfeedback: { fallback: 0.5, lo: 0, hi: 0.98 },
  roomsize: { fallback: 1.8, lo: 0.1, hi: 10 },
  roomlp: { fallback: 15000, lo: 30, hi: 20000 },
  roomdim: { fallback: 1000, lo: 30, hi: 20000 },
  roompredelay: { fallback: 0, lo: 0, hi: 1 },
  roomfade: { fallback: 0.1, lo: 0, hi: 5 },
  roomseed: { fallback: seed, lo: 0, hi: 0xffffffff, integer: true },
};
const BUS_FIELD_NAMES = Object.keys(BUS_FIELDS);
const UNSUPPORTED_ROOM_FIELDS = new Set(["roomtype", "ir", "irbegin", "irspeed"]);

// The state of a bus after `fields` are set over `base`. A key outside
// `also` and the bus fields is an error.
function busState(path, base, fields, also) {
  const state = { ...base };
  for (const [key, v] of Object.entries(fields)) {
    if (also.includes(key)) continue;
    const field = BUS_FIELDS[key];
    if (!field) {
      fail(
        UNSUPPORTED_ROOM_FIELDS.has(key)
          ? `${path}.${key}: only walzer's generated room is supported, not the algorithmic room or an impulse-response sample`
          : `${path}.${key}: not supported`,
      );
      continue;
    }
    state[key] = check(`${path}.${key}`, v, field.lo, field.hi);
    if (field.integer && !Number.isInteger(v)) fail(`${path}.${key}: ${v} is not an integer`);
  }
  return state;
}

const buses = score.buses;
if (!Array.isArray(buses) || buses.length < 1 || buses.length > MAX_BUSES) {
  fail(`buses: needs 1..${MAX_BUSES} entries, got ${buses?.length ?? "none"}`);
}
const busDefaults = Object.fromEntries(BUS_FIELD_NAMES.map((key) => [key, BUS_FIELDS[key].fallback]));
// Per bus: the state at t = 0 and the changes in time order, each holding
// the full state from its frame on. Changes of all buses share one table.
const busRecords = [];
const busChangeRecords = [];
for (let i = 0; i < (Array.isArray(buses) ? buses.length : 0); i++) {
  const bus = buses[i] ?? {};
  const path = `buses[${i}]`;
  const initial = busState(path, busDefaults, bus, ["label", "changes"]);
  const changes = value(bus.changes, []);
  const record = { state: initial, firstChange: busChangeRecords.length, changeCount: 0 };
  busRecords.push(record);
  if (!Array.isArray(changes)) {
    fail(`${path}.changes: not an array`);
    continue;
  }
  if (changes.length > MAX_BUS_CHANGES) {
    fail(`${path}.changes: ${changes.length} is more than ${MAX_BUS_CHANGES}`);
    continue;
  }
  // Walzer applies changes in time order, and same-time changes in the
  // order written; sort() is stable.
  const timed = changes.map((change, index) => ({
    change: change ?? {},
    path: `${path}.changes[${index}]`,
    t: check(`${path}.changes[${index}].t`, change?.t, 0, Math.max(0, seconds - 1e-9)),
  }));
  timed.sort((a, b) => a.t - b.t);
  let state = initial;
  for (const { change, path: changePath, t } of timed) {
    state = busState(changePath, state, change, ["t"]);
    // A change that rounds to the loop end lands on the last frame instead:
    // the wrap would undo it before it could sound.
    busChangeRecords.push({ frame: Math.min(Math.round(t * RATE), loopFrames - 1), state });
  }
  record.changeCount = timed.length;
}
// Which buses an audible event feeds a room send; filled by the event loop.
const busRoomSends = new Set();

const assets = score.assets ?? {};
const assetIds = Object.keys(assets);
if (assetIds.length > 256) fail(`assets: ${assetIds.length} is more than 256`);
const assetIndex = new Map(assetIds.map((id, i) => [id, i]));
const bank = bankPath ? readBank(bankPath) : null;
let bankChanged = false;
const pcmParts = [];
const assetRecords = [];
let pcmBytes = 0;
for (const [id, asset] of Object.entries(assets)) {
  const data = asset.data;
  if (!Array.isArray(data) || data.length < 2) {
    fail(`assets.${id}.data: the score must carry inline PCM arrays`);
    continue;
  }
  const frames = value(asset.frames, data.length);
  if (frames !== data.length) fail(`assets.${id}.frames: ${frames} does not match ${data.length} samples`);
  const right = asset.right;
  if (right !== undefined && (!Array.isArray(right) || right.length !== data.length)) {
    fail(`assets.${id}.right: expected ${data.length} samples`);
    continue;
  }
  const channels = right ? 2 : value(asset.channels, 1);
  if (channels !== 1 && channels !== 2) fail(`assets.${id}.channels: must be 1 or 2`);
  if (channels === 2 && !right) {
    fail(`assets.${id}: stereo needs a right array`);
    continue;
  }
  const assetRate = check(`assets.${id}.sampleRate`, asset.sampleRate, 8000, 192000);
  const bytes = Buffer.alloc(data.length * channels * 2);
  for (let i = 0; i < data.length; i++) {
    const l = Math.max(-1, Math.min(1, isNum(data[i]) ? data[i] : 0));
    bytes.writeInt16LE(Math.round(l * 32767), i * channels * 2);
    if (channels === 2) {
      const r = Math.max(-1, Math.min(1, isNum(right[i]) ? right[i] : 0));
      bytes.writeInt16LE(Math.round(r * 32767), i * channels * 2 + 2);
    }
  }
  const pcmId = contentId(bytes);
  let pcmOffset;
  let flags = 0;
  if (bank) {
    const added = await addToBank(bank, bytes, assetRate, frames, channels);
    if (added.added) bankChanged = true;
    pcmOffset = added.pcmOffset;
    flags = ASSET_IN_BANK;
  } else {
    pcmOffset = pcmBytes;
    pcmParts.push(bytes);
    pcmBytes += bytes.length;
  }
  assetRecords.push({
    sampleRate: assetRate,
    frames,
    channels,
    flags,
    pcmOffset,
    pcmBytes: bytes.length,
    contentId: pcmId,
  });
}

// The duck targets of one event. `duckbus` names the buses; each of the other
// three gives one value for all targets or one per target, and a short array
// repeats its last value, as in walzer. Defaults are walzer's: full depth,
// a 0.1 s recovery and a 3 ms onset.
function duckTargets(path, p) {
  const list = (key) => (p[key] === undefined ? undefined : [].concat(p[key]));
  const targets = list("duckbus");
  if (!targets) {
    for (const key of ["duckdepth", "duckattack", "duckonset"]) {
      if (p[key] !== undefined) fail(`${path}.p.${key}: has no effect without duckbus`);
    }
    return [];
  }
  if (targets.length > MAX_DUCK_TARGETS) {
    fail(`${path}.p.duckbus: ${targets.length} targets is more than ${MAX_DUCK_TARGETS}`);
    return [];
  }
  const depths = list("duckdepth");
  const attacks = list("duckattack");
  const onsets = list("duckonset");
  for (const [key, values] of [["duckdepth", depths], ["duckattack", attacks], ["duckonset", onsets]]) {
    if (values && values.length === 0) fail(`${path}.p.${key}: an empty array`);
  }
  const pick = (key, values, i, fallback, lo, hi) => {
    if (!values || values.length === 0) return fallback;
    const at = Math.min(i, values.length - 1);
    return check(`${path}.p.${key}[${at}]`, values[at], lo, hi);
  };
  return targets.map((target, i) => {
    if (!Number.isInteger(target) || target < 0 || target >= busCount) {
      fail(`${path}.p.duckbus[${i}]: ${JSON.stringify(target)} is not a bus index`);
    }
    return {
      bus: Number.isInteger(target) ? target : 0,
      depth: pick("duckdepth", depths, i, 1, 0, 1),
      attack: pick("duckattack", attacks, i, 0.1, 0, 10),
      onset: pick("duckonset", onsets, i, 0.003, 0, 10),
    };
  });
}

const events = score.events;
if (!Array.isArray(events)) fail("events: not an array");
if (events.length > 100000) fail(`events: ${events.length} is more than 100000`);
const eventRecords = [];
// Cut group numbers of the score, renumbered from 1; 0 is "no group".
const cutGroups = new Map();
// Duck targets of all events, in event order; an event holds a run of them.
const duckRecords = [];
const busCount = Array.isArray(buses) ? buses.length : 0;
let lastT = -Infinity;
for (let i = 0; i < (Array.isArray(events) ? events.length : 0); i++) {
  const e = events[i];
  const path = `events[${i}]`;
  const t = check(`${path}.t`, e.t, 0, Math.max(0, seconds - 1e-9));
  const d = check(`${path}.d`, e.d, 0.0001, 2048);
  if (t < lastT) fail(`${path}.t: events are not sorted`);
  lastT = t;
  if (!Number.isInteger(e.track) || e.track < 0 || e.track >= trackCount) {
    fail(`${path}.track: ${e.track} is not a track index`);
    continue;
  }
  // A missing bus is bus 0, as in walzer.
  const busIndex = value(e.bus, 0);
  if (!Number.isInteger(busIndex) || busIndex < 0 || busIndex >= busCount) {
    fail(`${path}.bus: ${JSON.stringify(e.bus)} is not a bus index`);
    continue;
  }
  const src = e.src ?? {};
  let kind;
  let sampleIndex = 0xffff;
  let root = 48;
  let gated = false;
  let note = -1;
  let loopStart = 0;
  let loopEnd = 0;
  if (src.sample !== undefined) {
    if (src.wavetable !== undefined) fail(`${path}.src.wavetable: not in this slice`);
    if (src.loop !== undefined) {
      if (!Array.isArray(src.loop) || src.loop.length !== 2) {
        fail(`${path}.src.loop: expected [start, end] in seconds`);
      } else {
        loopStart = check(`${path}.src.loop[0]`, src.loop[0], 0, 3600);
        loopEnd = check(`${path}.src.loop[1]`, src.loop[1], loopStart, 3600);
      }
    }
    const index = assetIndex.get(src.sample);
    if (index === undefined) {
      fail(`${path}.src.sample: unknown asset ${JSON.stringify(src.sample)}`);
      continue;
    }
    kind = KIND_SAMPLE;
    sampleIndex = index;
    root = check(`${path}.src.root`, value(src.root, 48), -24, 151);
    // Walzer gates a looping sample even when the score leaves `gated` out.
    gated = src.gated === true || src.loop !== undefined;
    note = e.note === undefined ? -1 : check(`${path}.note`, e.note, 0, 127);
  } else if (src.wave !== undefined) {
    kind = Object.hasOwn(WAVES, src.wave) ? WAVES[src.wave] : undefined;
    if (kind === undefined) {
      fail(`${path}.src.wave: ${JSON.stringify(src.wave)} is not in this slice`);
      continue;
    }
    note = check(`${path}.note`, value(e.note, 36), 0, 127);
    gated = true;
  } else {
    fail(`${path}.src: needs wave or sample`);
    continue;
  }

  const p = e.p ?? {};
  for (const key of Object.keys(p)) {
    if (DUCK_PARAMS.has(key)) continue;
    if (!PARAMS.has(key)) fail(`${path}.p.${key}: not in this slice`);
    else if (Array.isArray(p[key]) && !ARRAY_PARAMS.has(key)) fail(`${path}.p.${key}: arrays are not in this slice`);
  }
  const firstDuck = duckRecords.length;
  duckRecords.push(...duckTargets(path, p));
  const sample = kind === KIND_SAMPLE;
  const oscillator = !sample && !NOISE_KINDS.has(kind);
  if (!oscillator) {
    // Walzer gives these to oscillators only; elsewhere they would do nothing.
    for (const key of ["unison", "detune", "spread", "pw", "pwrate", "pwsweep", "noise"]) {
      if (p[key] !== undefined) fail(`${path}.p.${key}: only an oscillator can use ${key}`);
    }
  }
  if (sample) {
    if (!gated) {
      for (const key of ["attack", "decay", "sustain", "release"]) {
        if (p[key] !== undefined) fail(`${path}.p.${key}: an ungated sample plays to its natural end`);
      }
    }
  }
  if (NOISE_KINDS.has(kind) && (p.fmi !== undefined || p.penv !== undefined || p.vib !== undefined)) {
    fail(`${path}.p: a noise source has no pitch to modulate`);
  }

  // Velocity is a per-note level; walzer multiplies the gain by it. The
  // postgain comes after the shapers, so it stays its own field.
  const gain = param(path, p, "gain", 0.8, 0, 4) * param(path, p, "velocity", 1, 0, 1);
  const postgain = param(path, p, "postgain", 1, 0, 4);
  const pan = param(path, p, "pan", 0.5, 0, 1) * 2 - 1;
  // Walzer's defaults: a synth wave sustains at 0.6 unless the event shapes its
  // own envelope, a looped sample releases over 0.1 s, and all others decay for
  // 0.05 s to a sustain of 1.
  const shaped = ["attack", "decay", "sustain", "release"].some((k) => p[k] !== undefined);
  const sustainDefault = !sample && !shaped ? 0.6 : 1;
  const releaseDefault = sample && loopEnd > loopStart ? 0.1 : 0.01;
  const attack = param(path, p, "attack", 0.001, 0, 60);
  const decay = param(path, p, "decay", 0.05, 0, 60);
  const sustain = param(path, p, "sustain", sustainDefault, 0, 1);
  const release = param(path, p, "release", releaseDefault, 0, 60);
  const cutoff = param(path, p, "lpf", 0, 0, RATE / 2);
  // The format cannot tell "no low-pass" from "low-pass at 0 Hz", and walzer
  // silences a 0 Hz low-pass. Reject it instead of playing something else.
  if (p.lpf === 0) fail(`${path}.p.lpf: a 0 Hz low-pass is silent; omit it instead`);
  const highpass = param(path, p, "hpf", 0, 0, RATE / 2);
  // Walzer's filter envelope defaults: 5 ms up, 0.1 s down to nothing. A
  // negative depth sweeps the same range the other way.
  const lpEnv = param(path, p, "lpenv", 0, -16, 16);
  const lpAttack = param(path, p, "lpattack", 0.005, 0, 60);
  const lpDecay = param(path, p, "lpdecay", 0.1, 0, 60);
  const lpSustain = param(path, p, "lpsustain", 0, 0, 1);
  const lpRelease = param(path, p, "lprelease", 0.01, 0, 60);
  // Resonance in dB, the ladder's input drive, and a sine LFO on the cutoff
  // (`lpdepth` octaves at `lprate` Hz).
  const lpResonance = param(path, p, "lpq", 1, 0, 50);
  const drive = param(path, p, "drive", 0, 0, 10);
  const lpLfoRate = param(path, p, "lprate", 0, 0, 100);
  const lpLfoDepth = param(path, p, "lpdepth", 0, -8, 8);
  for (const key of ["lpenv", "lpq", "drive", "lprate", "lpdepth"]) {
    if (p[key] !== undefined && p.lpf === undefined) fail(`${path}.p.${key}: has no effect without lpf`);
  }
  const fmAmount = param(path, p, "fmi", 0, 0, 100);
  const fmRatio = param(path, p, "fmh", 1, 0.001, 100);
  const fmAttack = param(path, p, "fmattack", 0, 0, 60);
  const fmDecay = param(path, p, "fmdecay", 0, 0, 60);
  const fmSustain = param(path, p, "fmsustain", 1, 0, 1);
  const fmRelease = param(path, p, "fmrelease", 0, 0, 60);
  const pitchEnv = param(path, p, "penv", 0, -96, 96);
  // Walzer's pitch envelope defaults: a lone attack scoops for 0.2 s; any other
  // envelope control means the event sets its own shape.
  const pitchOthers = p.pdecay !== undefined || p.psustain !== undefined || p.prelease !== undefined;
  const pitchAttack = param(path, p, "pattack", pitchOthers ? 0 : 0.2, 0, 60);
  const pitchDecay = param(path, p, "pdecay", 0, 0, 60);
  const pitchSustain = param(path, p, "psustain", p.pdecay !== undefined ? 0 : 1, 0, 1);
  const pitchRelease = param(path, p, "prelease", 0, 0, 60);
  const pitchAnchor = param(path, p, "panchor", pitchSustain, 0, 1);
  // Walzer's filter types: 0 = 12 dB state-variable, 1 = ladder. Its 24 dB
  // cascade is a second stage our engine does not have yet.
  const ftypeName = value(p.ftype, "12db");
  const filterKind = { "12db": 0, ladder: 1 }[ftypeName];
  if (filterKind === undefined) {
    fail(`${path}.p.ftype: ${JSON.stringify(ftypeName)} is not in this slice`);
  }
  const pitchCurve = param(path, p, "pcurve", 0, 0, 1);
  const shape = param(path, p, "shape", 0, 0, 0.999);
  const distort = param(path, p, "distort", 0, 0, 50);
  const distortGain = param(path, p, "distortvol", 1, 0, 10);
  const curveName = value(p.distorttype, "scurve");
  const distortCurve = DISTORT_CURVES.indexOf(curveName);
  if (distortCurve < 0) fail(`${path}.p.distorttype: unknown curve ${JSON.stringify(curveName)}`);
  const krush = param(path, p, "krush", 0, 0, 1);
  const krushCutoff = param(path, p, "kcutoff", 1000, 20, 20000);
  // `transient` is the attack amount, or [attack, sustain].
  const transient = [].concat(value(p.transient, 0));
  if (transient.length < 1 || transient.length > 2) fail(`${path}.p.transient: expected a number or [attack, sustain]`);
  const transientAttack = check(`${path}.p.transient[0]`, value(transient[0], 0), -1, 1);
  const transientSustain = check(`${path}.p.transient[1]`, value(transient[1], 0), -1, 1);
  // Walzer floors the group number; any number names a group.
  let cut = 0;
  if (p.cut !== undefined) {
    const group = Math.floor(check(`${path}.p.cut`, p.cut, -1e9, 1e9));
    if (!cutGroups.has(group)) cutGroups.set(group, cutGroups.size + 1);
    cut = cutGroups.get(group);
  }
  const chorus = param(path, p, "chorus", 0, 0, 1);
  const room = param(path, p, "room", 0, 0, 1);
  const delay = param(path, p, "delay", 0, 0, 1);
  // Walzer gives a supersaw five unison voices unless the event says otherwise.
  const unison = param(path, p, "unison", kind === WAVES.supersaw ? 5 : 1, 1, 8);
  if (!Number.isInteger(unison)) fail(`${path}.p.unison: must be an integer`);
  // Walzer's defaults for a stack: 0.2 semitones out, 0.6 of the way wide.
  const detune = param(path, p, "detune", 0.2, 0, 24);
  const spread = param(path, p, "spread", 0.6, 0, 1);
  // `pw` 0 is a square and 1 silent; `pwsweep` moves it at `pwrate` Hz.
  const pulseWidth = param(path, p, "pw", 0.5, 0, 1);
  const pulseRate = param(path, p, "pwrate", 0, 0, 100);
  const pulseSweep = param(path, p, "pwsweep", 0, 0, 1);
  const noise = param(path, p, "noise", 0, 0, 1);
  // A negative speed plays a sample backward; zero is not playable.
  const speed = param(path, p, "speed", 1, -32, 32);
  if (p.speed !== undefined && Math.abs(p.speed) < 0.05) {
    fail(`${path}.p.speed: ${p.speed} is below 0.05`);
  }
  const begin = param(path, p, "begin", 0, 0, 1);
  const end = param(path, p, "end", 1, 0, 1);
  if (end < begin) fail(`${path}.p.end: ${end} is before begin ${begin}`);
  // Walzer's phaser center defaults to 1000 Hz; the phaser switches on rate.
  const phaserCenter = param(path, p, "phasercenter", 1000, 20, 20000);
  const phaserRate = param(path, p, "phaserrate", 0, 0, 100);
  const phaserDepth = param(path, p, "phaserdepth", 0.75, 0, 1);
  const phaserSweep = param(path, p, "phasersweep", 2000, 0, RATE / 2);
  const tremolo = param(path, p, "tremolo", 0, 0, 1000);
  const tremoloDepth = param(path, p, "tremolodepth", 1, 0, 2);
  const vib = param(path, p, "vib", 0, 0, 100);
  const vibmod = param(path, p, "vibmod", 0.5, 0, 24);
  const triode = param(path, p, "triode", 0, 0, 10);

  if (gain * postgain > 0 && room > 0) busRoomSends.add(busIndex);

  const startFrames = Math.round(t * RATE);
  if (startFrames >= loopFrames) fail(`${path}.t: rounds to the end of the song`);
  eventRecords.push({
    start: startFrames,
    dur: Math.max(1, Math.round(d * RATE)),
    track: e.track,
    bus: busIndex,
    firstDuck,
    duckCount: duckRecords.length - firstDuck,
    kind,
    flags: gated ? 1 : 0,
    note,
    gain,
    pan,
    attack,
    decay,
    sustain,
    release,
    cutoff,
    highpass,
    lpEnv,
    lpAttack,
    lpDecay,
    lpSustain,
    lpRelease,
    fmAmount,
    fmRatio,
    fmAttack,
    fmDecay,
    fmSustain,
    fmRelease,
    pitchEnv,
    pitchAttack,
    pitchDecay,
    pitchSustain,
    pitchRelease,
    pitchAnchor,
    filterKind: filterKind ?? 0,
    pitchCurve,
    shape,
    chorus,
    room,
    delay,
    sampleIndex,
    unison: Math.round(unison),
    detune,
    spread,
    root,
    speed,
    vibHz: vib,
    vibDepth: vib > 0 ? vibmod : 0,
    triode,
    begin,
    end,
    loopStart: sample ? loopStart : 0,
    loopEnd: sample ? loopEnd : 0,
    phaserCenter,
    phaserRate,
    phaserDepth,
    phaserSweep,
    tremoloHz: tremolo,
    tremoloDepth,
    postgain,
    pulseWidth,
    pulseRate,
    pulseSweep,
    noise,
    drive,
    lpResonance,
    lpLfoRate,
    lpLfoDepth,
    distort,
    distortGain,
    distortCurve: Math.max(0, distortCurve),
    krush,
    krushCutoff,
    transientAttack,
    transientSustain,
    cut,
  });
}

// The engine prepares one impulse response per distinct room setting among
// the states of the buses that have a room send. Walzer's budget for them
// is 16 rooms and 40 seconds of room size in total.
const ROOM_FIELD_NAMES = ["roomsize", "roomlp", "roomdim", "roompredelay", "roomfade", "roomseed"];
const roomSizes = new Map();
busRecords.forEach((record, i) => {
  if (!busRoomSends.has(i)) return;
  const states = [record.state].concat(
    busChangeRecords.slice(record.firstChange, record.firstChange + record.changeCount).map((c) => c.state),
  );
  for (const state of states) roomSizes.set(ROOM_FIELD_NAMES.map((key) => state[key]).join(" "), state.roomsize);
});
const roomSeconds = [...roomSizes.values()].reduce((sum, size) => sum + size, 0);
if (roomSizes.size > MAX_ROOMS || roomSeconds > MAX_ROOM_SECONDS) {
  fail(
    `buses: ${roomSizes.size} distinct room settings of ${roomSeconds.toFixed(1)} s in total ` +
      `is more than ${MAX_ROOMS} rooms or ${MAX_ROOM_SECONDS} s`,
  );
}

if (errors.length) {
  console.error(`tunepack: ${errors.length} error(s)`);
  for (const error of errors.slice(0, 30)) console.error(`  ${error}`);
  if (errors.length > 30) console.error(`  ... and ${errors.length - 30} more`);
  process.exit(1);
}

const trackOffset = HEADER;
const busOffset = trackOffset + trackCount * TRACK;
const busChangeOffset = busOffset + busRecords.length * BUS;
const duckOffset = busChangeOffset + busChangeRecords.length * BUS_CHANGE;
const eventOffset = duckOffset + duckRecords.length * DUCK;
const assetOffset = eventOffset + eventRecords.length * EVENT;
let pcmOffset = assetOffset + assetRecords.length * ASSET;
if (pcmOffset & 1) pcmOffset++;
const totalSize = pcmOffset + pcmBytes;
if (totalSize > 0xffffffff) fail("packed file is larger than 4 GiB");

const header = Buffer.alloc(HEADER);
header.write(MAGIC, 0, "ascii");
header.writeUInt16LE(VERSION, 4);
header.writeUInt16LE(HEADER, 6);
header.writeUInt32LE(RATE, 8);
header.writeUInt32LE(loopFrames, 12);
header.writeUInt32LE(tailFrames, 16);
header.writeUInt16LE(trackCount, 20);
header.writeUInt16LE(
  (loop ? FLAG_LOOP : 0) |
    (master.limiter !== "none" ? FLAG_SOFT : 0) |
    (comp ? FLAG_COMPRESSOR : 0) |
    (bank ? FLAG_BANK : 0),
  22,
);
header.writeUInt32LE(eventRecords.length, 24);
header.writeUInt16LE(assetRecords.length, 28);
header.writeUInt16LE(maxPolyphony, 30);
header.writeUInt32LE(pcmOffset, 32);
header.writeUInt32LE(pcmBytes, 36);
header.writeUInt32LE(trackOffset, 40);
header.writeUInt32LE(eventOffset, 44);
header.writeUInt32LE(assetOffset, 48);
header.writeUInt32LE(totalSize, 52);
header.writeFloatLE(masterGain, 56);
header.writeFloatLE(masterDc, 60);
header.writeFloatLE(ceilingDb, 64);
header.writeFloatLE(compressor.threshold, 68);
header.writeFloatLE(compressor.ratio, 72);
header.writeFloatLE(compressor.knee, 76);
header.writeFloatLE(compressor.attack, 80);
header.writeFloatLE(compressor.release, 84);
header.writeFloatLE(compressor.makeup, 88);
header.writeUInt16LE(busRecords.length, 92);
header.writeUInt16LE(0, 94);
header.writeUInt32LE(busOffset, 96);
header.writeUInt32LE(busChangeRecords.length, 100);
header.writeUInt32LE(busChangeOffset, 104);
header.writeUInt32LE(duckRecords.length, 108);
header.writeUInt32LE(duckOffset, 112);
header.writeUInt32LE(seed, 116);
header.writeUInt32LE(0, 120);
header.writeUInt32LE(0, 124);

const out = Buffer.alloc(totalSize);
header.copy(out, 0);
let at = trackOffset;
for (const track of tracks) {
  out.writeFloatLE(check(`tracks[${tracks.indexOf(track)}].intensity`, value(track.intensity, 0), 0, 1), at);
  out.writeFloatLE(check(`tracks[${tracks.indexOf(track)}].gain`, value(track.gain, 1), 0, 2), at + 4);
  at += TRACK;
}
const writeBusState = (state, offset) => {
  out.writeFloatLE(state.delaytime, offset);
  out.writeFloatLE(state.delayfeedback, offset + 4);
  out.writeFloatLE(state.roomsize, offset + 8);
  out.writeFloatLE(state.roomlp, offset + 12);
  out.writeFloatLE(state.roomdim, offset + 16);
  out.writeFloatLE(state.roompredelay, offset + 20);
  out.writeFloatLE(state.roomfade, offset + 24);
  out.writeUInt32LE(state.roomseed, offset + 28);
};
at = busOffset;
for (const b of busRecords) {
  writeBusState(b.state, at);
  out.writeUInt32LE(b.firstChange, at + 32);
  out.writeUInt16LE(b.changeCount, at + 36);
  at += BUS;
}
at = busChangeOffset;
for (const c of busChangeRecords) {
  out.writeUInt32LE(c.frame, at);
  writeBusState(c.state, at + 4);
  at += BUS_CHANGE;
}
at = duckOffset;
for (const d of duckRecords) {
  out.writeUInt16LE(d.bus, at);
  out.writeFloatLE(d.depth, at + 4);
  out.writeFloatLE(d.attack, at + 8);
  out.writeFloatLE(d.onset, at + 12);
  at += DUCK;
}
at = eventOffset;
for (const e of eventRecords) {
  out.writeUInt32LE(e.start, at);
  out.writeUInt32LE(e.dur, at + 4);
  out.writeUInt16LE(e.track, at + 8);
  out.writeUInt8(e.kind, at + 10);
  out.writeUInt8(e.flags, at + 11);
  out.writeFloatLE(e.note, at + 12);
  out.writeFloatLE(e.gain, at + 16);
  out.writeFloatLE(e.pan, at + 20);
  out.writeFloatLE(e.attack, at + 24);
  out.writeFloatLE(e.decay, at + 28);
  out.writeFloatLE(e.sustain, at + 32);
  out.writeFloatLE(e.release, at + 36);
  out.writeFloatLE(e.cutoff, at + 40);
  out.writeFloatLE(e.highpass, at + 44);
  out.writeFloatLE(e.lpEnv, at + 48);
  out.writeFloatLE(e.lpAttack, at + 52);
  out.writeFloatLE(e.lpDecay, at + 56);
  out.writeFloatLE(e.lpSustain, at + 60);
  out.writeFloatLE(e.lpRelease, at + 64);
  out.writeFloatLE(e.fmAmount, at + 68);
  out.writeFloatLE(e.fmRatio, at + 72);
  out.writeFloatLE(e.fmAttack, at + 76);
  out.writeFloatLE(e.fmDecay, at + 80);
  out.writeFloatLE(e.fmSustain, at + 84);
  out.writeFloatLE(e.fmRelease, at + 88);
  out.writeFloatLE(e.pitchEnv, at + 92);
  out.writeFloatLE(e.pitchAttack, at + 96);
  out.writeFloatLE(e.pitchDecay, at + 100);
  out.writeFloatLE(e.pitchSustain, at + 104);
  out.writeFloatLE(e.pitchRelease, at + 108);
  out.writeFloatLE(e.shape, at + 112);
  out.writeFloatLE(e.chorus, at + 116);
  out.writeFloatLE(e.room, at + 120);
  out.writeFloatLE(e.delay, at + 124);
  out.writeUInt16LE(e.sampleIndex, at + 128);
  out.writeUInt8(e.unison, at + 130);
  out.writeUInt8(0, at + 131);
  out.writeFloatLE(e.detune, at + 132);
  out.writeFloatLE(e.spread, at + 136);
  out.writeFloatLE(e.root, at + 140);
  out.writeFloatLE(e.pitchAnchor, at + 144);
  out.writeFloatLE(e.speed, at + 148);
  out.writeFloatLE(e.vibHz, at + 152);
  out.writeFloatLE(e.vibDepth, at + 156);
  out.writeFloatLE(e.triode, at + 160);
  out.writeFloatLE(e.begin, at + 164);
  out.writeFloatLE(e.end, at + 168);
  out.writeFloatLE(e.loopStart, at + 172);
  out.writeFloatLE(e.loopEnd, at + 176);
  out.writeFloatLE(e.phaserCenter, at + 180);
  out.writeFloatLE(e.phaserRate, at + 184);
  out.writeFloatLE(e.phaserDepth, at + 188);
  out.writeFloatLE(e.phaserSweep, at + 192);
  out.writeFloatLE(e.tremoloHz, at + 196);
  out.writeFloatLE(e.tremoloDepth, at + 200);
  out.writeUInt8(e.filterKind, at + 204);
  out.writeFloatLE(e.pitchCurve, at + 208);
  out.writeUInt16LE(e.bus, at + 212);
  out.writeUInt16LE(e.duckCount, at + 214);
  out.writeUInt32LE(e.firstDuck, at + 216);
  out.writeFloatLE(e.postgain, at + 220);
  out.writeFloatLE(e.pulseWidth, at + 224);
  out.writeFloatLE(e.pulseRate, at + 228);
  out.writeFloatLE(e.pulseSweep, at + 232);
  out.writeFloatLE(e.noise, at + 236);
  out.writeFloatLE(e.drive, at + 240);
  out.writeFloatLE(e.lpResonance, at + 244);
  out.writeFloatLE(e.lpLfoRate, at + 248);
  out.writeFloatLE(e.lpLfoDepth, at + 252);
  out.writeFloatLE(e.distort, at + 256);
  out.writeFloatLE(e.distortGain, at + 260);
  out.writeFloatLE(e.krush, at + 264);
  out.writeFloatLE(e.krushCutoff, at + 268);
  out.writeFloatLE(e.transientAttack, at + 272);
  out.writeFloatLE(e.transientSustain, at + 276);
  out.writeUInt16LE(e.cut, at + 280);
  out.writeUInt8(e.distortCurve, at + 282);
  out.writeUInt8(0, at + 283);
  at += EVENT;
}
at = assetOffset;
for (const a of assetRecords) {
  out.writeUInt32LE(a.sampleRate, at);
  out.writeUInt32LE(a.frames, at + 4);
  out.writeUInt16LE(a.channels, at + 8);
  out.writeUInt8(a.flags, at + 10);
  out.writeUInt8(0, at + 11);
  out.writeUInt32LE(a.pcmOffset, at + 12);
  out.writeUInt32LE(a.pcmBytes, at + 16);
  out.writeUInt32LE(a.contentId, at + 20);
  out.writeUInt32LE(0, at + 24);
  out.writeUInt32LE(0, at + 28);
  at += ASSET;
}
at = pcmOffset;
for (const part of pcmParts) {
  part.copy(out, at);
  at += part.length;
}
writeFileSync(outPath, out);
if (bank && bankChanged) writeBank(bankPath, bank);

console.log(
  `${score.title ?? scorePath}: ${trackCount} tracks, ${busRecords.length} buses ` +
    `(${busChangeRecords.length} changes, ${duckRecords.length} duck targets), ${eventRecords.length} events, ` +
    `${assetRecords.length} assets, ${loopFrames} frames/loop, ${loop ? "loop" : "one-shot"}`,
);
console.log(`tracks: ${tracks.map((t) => t.name).join(", ")}`);
console.log(`assets: ${assetIds.join(", ")}`);
console.log(
  `${outPath}: ${totalSize} bytes (${pcmBytes} PCM, ${eventRecords.length * EVENT} event bytes, ` +
    `${assetRecords.length * ASSET} asset bytes)`,
);
if (bank) {
  console.log(
    `samples: ${bankPath} (${bank.records.length} shared, ${bank.pcmBytes} PCM bytes when decoded)`,
  );
}

