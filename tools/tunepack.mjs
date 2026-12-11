#!/usr/bin/env node
// Score v2 JSON -> tune binary v6.
//
// The runtime reads no JSON and no strings. Every value it needs is a fixed
// field at a fixed offset. Asset IDs, track names and song titles stay in the
// build log; they never reach the audio path.
//
// By default the song carries its own PCM. With `--bank shared.tunebank` the
// PCM goes into one shared bank instead, so 100 songs that use the same
// samples store them once; the song keeps only a reference to each.
//
// Supported:
//   waves: sine, triangle, sawtooth, square, supersaw, pink noise
//   samples: mono/stereo inline PCM, root, gated, begin/end, loop, reverse
//   one music bus with delay, a Freeverb-style room and a room fade
//   filter envelope, 12 dB or ladder filter, pitch envelope with pcurve,
//   FM on sine, shape, chorus, phaser, tremolo, bus room fade
//   master DC, compressor and soft clip
// Everything else is a build error. No silent drops.
import { readFileSync, writeFileSync } from "node:fs";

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
const EVENT = 212;
const ASSET = 32;
const MAGIC = "TUNE";
const VERSION = 6;
const RATE = 48000;
const FLAG_LOOP = 1;
const FLAG_SOFT = 2;
const FLAG_COMPRESSOR = 4;
const FLAG_BANK = 8;
const ASSET_IN_BANK = 1;
const BANK_MAGIC = "TUNB";
const BANK_VERSION = 1;
const BANK_HEADER = 32;
const BANK_ASSET = 32;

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

function readBank(path) {
  let bytes;
  try {
    bytes = readFileSync(path);
  } catch (error) {
    if (error.code !== "ENOENT") throw error;
    return { records: [], pcm: Buffer.alloc(0) };
  }
  if (bytes.length < BANK_HEADER || bytes.toString("ascii", 0, 4) !== BANK_MAGIC) {
    console.error(`tunepack: ${path}: not a sample bank`);
    process.exit(1);
  }
  if (bytes.readUInt16LE(4) !== BANK_VERSION) {
    console.error(`tunepack: ${path}: bank version ${bytes.readUInt16LE(4)} is not ${BANK_VERSION}`);
    process.exit(1);
  }
  const count = bytes.readUInt32LE(8);
  const tableOffset = bytes.readUInt32LE(12);
  const pcmOffset = bytes.readUInt32LE(16);
  const pcmBytes = bytes.readUInt32LE(20);
  const total = bytes.readUInt32LE(24);
  if (
    tableOffset < BANK_HEADER ||
    pcmOffset < tableOffset + count * BANK_ASSET ||
    tableOffset + count * BANK_ASSET > bytes.length ||
    pcmOffset + pcmBytes > bytes.length ||
    total > bytes.length
  ) {
    console.error(`tunepack: ${path}: sample bank tables are outside the file`);
    process.exit(1);
  }
  const records = [];
  for (let i = 0; i < count; i++) {
    const at = tableOffset + i * BANK_ASSET;
    records.push({
      sampleRate: bytes.readUInt32LE(at),
      frames: bytes.readUInt32LE(at + 4),
      channels: bytes.readUInt16LE(at + 8),
      pcmOffset: bytes.readUInt32LE(at + 12),
      pcmBytes: bytes.readUInt32LE(at + 16),
      contentId: bytes.readUInt32LE(at + 20),
    });
  }
  return { records, pcm: bytes.subarray(pcmOffset, pcmOffset + pcmBytes) };
}

function writeBank(path, bank) {
  const tableOffset = BANK_HEADER;
  const pcmOffset = tableOffset + bank.records.length * BANK_ASSET;
  const total = pcmOffset + bank.pcm.length;
  if (total > 0xffffffff) {
    console.error("tunepack: the sample bank is larger than 4 GiB");
    process.exit(1);
  }
  const out = Buffer.alloc(total);
  out.write(BANK_MAGIC, 0, "ascii");
  out.writeUInt16LE(BANK_VERSION, 4);
  out.writeUInt16LE(BANK_HEADER, 6);
  out.writeUInt32LE(bank.records.length, 8);
  out.writeUInt32LE(tableOffset, 12);
  out.writeUInt32LE(pcmOffset, 16);
  out.writeUInt32LE(bank.pcm.length, 20);
  out.writeUInt32LE(total, 24);
  bank.records.forEach((r, i) => {
    const at = tableOffset + i * BANK_ASSET;
    out.writeUInt32LE(r.sampleRate, at);
    out.writeUInt32LE(r.frames, at + 4);
    out.writeUInt16LE(r.channels, at + 8);
    out.writeUInt32LE(r.pcmOffset, at + 12);
    out.writeUInt32LE(r.pcmBytes, at + 16);
    out.writeUInt32LE(r.contentId, at + 20);
  });
  bank.pcm.copy(out, pcmOffset);
  writeFileSync(path, out);
}

// One copy of each distinct sample. A sample already in the bank keeps its
// offset, so songs packed earlier still point at the same bytes.
function addToBank(bank, bytes, sampleRate, frames, channels) {
  const id = contentId(bytes);
  const found = bank.records.find(
    (r) =>
      r.contentId === id &&
      r.sampleRate === sampleRate &&
      r.frames === frames &&
      r.channels === channels &&
      r.pcmBytes === bytes.length &&
      bank.pcm.subarray(r.pcmOffset, r.pcmOffset + r.pcmBytes).equals(bytes),
  );
  if (found) return { pcmOffset: found.pcmOffset, contentId: id, added: false };
  const pcmOffset = bank.pcm.length;
  bank.pcm = Buffer.concat([bank.pcm, bytes]);
  bank.records.push({
    sampleRate,
    frames,
    channels,
    pcmOffset,
    pcmBytes: bytes.length,
    contentId: id,
  });
  return { pcmOffset, contentId: id, added: true };
}

const WAVES = new Set(["sine", "triangle", "sawtooth", "square", "supersaw", "pink"]);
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
]);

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
const tailFrames = loop ? 0 : Math.max(0, Math.round(value(score.tail, 0) * RATE));
if (tailFrames > 15 * RATE) fail(`tail: ${score.tail} is longer than 15 s`);

const tracks = score.tracks;
if (!Array.isArray(tracks) || tracks.length < 1 || tracks.length > 32) {
  fail("tracks: needs 1..32 entries");
}
const trackCount = Array.isArray(tracks) ? tracks.length : 0;

const maxPolyphony = value(score.maxPolyphony, 64);
if (!Number.isInteger(maxPolyphony) || maxPolyphony < 1 || maxPolyphony > 64) {
  fail(`maxPolyphony: ${maxPolyphony} is outside 1..64 (the engine limit)`);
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

const buses = score.buses;
if (!Array.isArray(buses) || buses.length !== 1) {
  fail(`buses: this slice supports exactly one music bus, got ${buses?.length ?? "none"}`);
}
const bus = buses?.[0] ?? {};
for (const key of Object.keys(bus)) {
  if (!["label", "delaytime", "delayfeedback", "roomsize", "roomlp", "roomdim", "roompredelay", "roomfade"].includes(key)) {
    fail(`buses[0].${key}: not in this slice`);
  }
}
if (bus.changes) fail("buses[0].changes: not in this slice");
// Walzer's bus defaults: a 0.25 s delay with 0.5 feedback, so a delay send is
// never silently dropped.
const busDelayTime = check("buses[0].delaytime", value(bus.delaytime, 0.25), 0, 4);
const busDelayFeedback = check("buses[0].delayfeedback", value(bus.delayfeedback, 0.5), 0, 0.98);
// Walzer's default_room: 1.8 s, 15 kHz, 1 kHz damping, 0.1 s fade.
const busRoomSize = check("buses[0].roomsize", value(bus.roomsize, 1.8), 0.1, 10);
const busRoomLp = check("buses[0].roomlp", value(bus.roomlp, 15000), 30, 20000);
const busRoomDim = check("buses[0].roomdim", value(bus.roomdim, 1000), 30, 20000);
const busRoomPredelay = check("buses[0].roompredelay", value(bus.roompredelay, 0), 0, 1);
const busRoomFade = check("buses[0].roomfade", value(bus.roomfade, 0.1), 0, 5);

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
    const added = addToBank(bank, bytes, assetRate, frames, channels);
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

const events = score.events;
if (!Array.isArray(events)) fail("events: not an array");
if (events.length > 100000) fail(`events: ${events.length} is more than 100000`);
const eventRecords = [];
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
  if (e.bus !== undefined && e.bus !== 0) {
    fail(`${path}.bus: this slice has one bus; bus ${e.bus} is not supported`);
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
    kind = 5;
    sampleIndex = index;
    root = check(`${path}.src.root`, value(src.root, 48), -24, 151);
    // Walzer gates a looping sample even when the score leaves `gated` out.
    gated = src.gated === true || src.loop !== undefined;
    note = e.note === undefined ? -1 : check(`${path}.note`, e.note, 0, 127);
  } else if (src.wave !== undefined) {
    if (!WAVES.has(src.wave)) {
      fail(`${path}.src.wave: ${JSON.stringify(src.wave)} is not in this slice`);
      continue;
    }
    kind = { sine: 0, triangle: 1, sawtooth: 2, square: 3, supersaw: 4, pink: 6 }[src.wave];
    note = check(`${path}.note`, value(e.note, 36), 0, 127);
    gated = true;
  } else {
    fail(`${path}.src: needs wave or sample`);
    continue;
  }

  const p = e.p ?? {};
  for (const key of Object.keys(p)) {
    if (!PARAMS.has(key)) fail(`${path}.p.${key}: not in this slice`);
    else if (Array.isArray(p[key])) fail(`${path}.p.${key}: arrays are not in this slice`);
  }
  if (kind === 5) {
    for (const key of ["unison", "detune", "spread", "fmi", "fmh", "fmsustain", "penv"]) {
      if (p[key] !== undefined) fail(`${path}.p.${key}: a sample source cannot use ${key}`);
    }
    if (!gated) {
      for (const key of ["attack", "decay", "sustain", "release"]) {
        if (p[key] !== undefined) fail(`${path}.p.${key}: an ungated sample plays to its natural end`);
      }
    }
  }
  if (kind !== 0 && (p.fmi !== undefined || p.fmh !== undefined)) {
    fail(`${path}.p.fmi: FM is only implemented for a sine source`);
  }

  let gain = param(path, p, "gain", 0.8, 0, 4);
  if (p.postgain !== undefined) gain *= param(path, p, "postgain", 1, 0, 4);
  // Velocity is a per-note level; walzer multiplies the gain by it.
  gain *= param(path, p, "velocity", 1, 0, 1);
  const pan = param(path, p, "pan", 0.5, 0, 1) * 2 - 1;
  // Walzer's defaults: a synth wave sustains at 0.6 unless the event shapes its
  // own envelope, a looped sample releases over 0.1 s, and all others decay for
  // 0.05 s to a sustain of 1.
  const shaped = ["attack", "decay", "sustain", "release"].some((k) => p[k] !== undefined);
  const synth = kind !== 5;
  const sustainDefault = synth && !shaped ? 0.6 : 1;
  const releaseDefault = kind === 5 && loopEnd > loopStart ? 0.1 : 0.01;
  const attack = param(path, p, "attack", 0.001, 0.0001, 2048);
  const decay = param(path, p, "decay", 0.05, 0.0001, 2048);
  const sustain = param(path, p, "sustain", sustainDefault, 0, 1);
  const release = param(path, p, "release", releaseDefault, 0.0001, 2048);
  const cutoff = param(path, p, "lpf", 0, 0, RATE / 2);
  // The format cannot tell "no low-pass" from "low-pass at 0 Hz", and walzer
  // silences a 0 Hz low-pass. Reject it instead of playing something else.
  if (p.lpf === 0) fail(`${path}.p.lpf: a 0 Hz low-pass is silent; omit it instead`);
  const highpass = param(path, p, "hpf", 0, 0, RATE / 2);
  const lpEnv = param(path, p, "lpenv", 0, 0, 8);
  const lpAttack = param(path, p, "lpattack", 0.001, 0.0001, 2048);
  const lpDecay = param(path, p, "lpdecay", 0.001, 0.0001, 2048);
  const lpSustain = param(path, p, "lpsustain", 1, 0, 1);
  const lpRelease = param(path, p, "lprelease", 0.01, 0.0001, 2048);
  const fmAmount = param(path, p, "fmi", 0, 0, 20);
  const fmRatio = param(path, p, "fmh", 1, 0, 16);
  const fmAttack = param(path, p, "fmattack", 0.001, 0.0001, 2048);
  const fmDecay = param(path, p, "fmdecay", 0.001, 0.0001, 2048);
  const fmSustain = param(path, p, "fmsustain", 1, 0, 1);
  const fmRelease = param(path, p, "fmrelease", 0, 0, 2048);
  const pitchEnv = param(path, p, "penv", 0, -24, 24);
  // Walzer's pitch envelope defaults: a lone attack scoops for 0.2 s; any other
  // envelope control means the event sets its own shape.
  const pitchOthers = p.pdecay !== undefined || p.psustain !== undefined || p.prelease !== undefined;
  const pitchAttack = param(path, p, "pattack", pitchOthers ? 0 : 0.2, 0, 2048);
  const pitchDecay = param(path, p, "pdecay", 0, 0, 2048);
  const pitchSustain = param(path, p, "psustain", p.pdecay !== undefined ? 0 : 1, 0, 1);
  const pitchRelease = param(path, p, "prelease", 0, 0, 2048);
  const pitchAnchor = param(path, p, "panchor", pitchSustain, 0, 1);
  // Walzer's filter types: 0 = 12 dB state-variable, 1 = ladder. Its 24 dB
  // cascade is a second stage our engine does not have yet.
  const ftypeName = value(p.ftype, "12db");
  const filterKind = { "12db": 0, ladder: 1 }[ftypeName];
  if (filterKind === undefined) {
    fail(`${path}.p.ftype: ${JSON.stringify(ftypeName)} is not in this slice`);
  }
  const pitchCurve = param(path, p, "pcurve", 0, 0, 1);
  const shape = param(path, p, "shape", 0, 0, 1);
  const chorus = param(path, p, "chorus", 0, 0, 1);
  const room = param(path, p, "room", 0, 0, 1);
  const delay = param(path, p, "delay", 0, 0, 1);
  // Walzer gives a supersaw five unison voices unless the event says otherwise.
  const unison = param(path, p, "unison", kind === 4 ? 5 : 1, 1, 8);
  if (!Number.isInteger(unison)) fail(`${path}.p.unison: must be an integer`);
  const detune = param(path, p, "detune", 0, 0, 2);
  const spread = param(path, p, "spread", 0, 0, 1);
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
  const vib = param(path, p, "vib", 0, 0, 30);
  const vibmod = param(path, p, "vibmod", 0.5, 0, 24);
  const triode = param(path, p, "triode", 0, 0, 10);

  const startFrames = Math.round(t * RATE);
  if (startFrames >= loopFrames) fail(`${path}.t: rounds to the end of the song`);
  eventRecords.push({
    start: startFrames,
    dur: Math.max(1, Math.round(d * RATE)),
    track: e.track,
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
    loopStart: kind === 5 ? loopStart : 0,
    loopEnd: kind === 5 ? loopEnd : 0,
    phaserCenter,
    phaserRate,
    phaserDepth,
    phaserSweep,
    tremoloHz: tremolo,
    tremoloDepth,
  });
}

if (errors.length) {
  console.error(`tunepack: ${errors.length} error(s)`);
  for (const error of errors.slice(0, 30)) console.error(`  ${error}`);
  if (errors.length > 30) console.error(`  ... and ${errors.length - 30} more`);
  process.exit(1);
}

const trackOffset = HEADER;
const eventOffset = trackOffset + trackCount * TRACK;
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
header.writeFloatLE(busDelayTime, 92);
header.writeFloatLE(busDelayFeedback, 96);
header.writeFloatLE(busRoomSize, 100);
header.writeFloatLE(busRoomLp, 104);
header.writeFloatLE(busRoomDim, 108);
header.writeFloatLE(busRoomPredelay, 112);
header.writeFloatLE(busRoomFade, 116);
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
  `${score.title ?? scorePath}: ${trackCount} tracks, ${eventRecords.length} events, ` +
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
    `samples: ${bankPath} (${bank.records.length} shared, ${bank.pcm.length} PCM bytes)`,
  );
}

