#!/usr/bin/env node
// Measure how close our engine plays every song to walzer's own renderer.
// For every score that tools/pack-songs.mjs compiled (the examples in
// vendor/walzer/artifacts/, our own songs in .build/scores/) it renders
// assets/songs/<name>.tune with zig-out/bin/tune-render and the score
// with vendor/walzer/target/release/music-render, at the same rate, intensity
// and length, and prints:
//
//   rms    our RMS over walzer's
//   peak   our peak and walzer's, of full scale
//   env    correlation of the two 10 ms RMS envelopes
//
// It exits 1 when a song is outside the limits below, after printing the
// same numbers for each track of that song on its own.
//
//   node tools/verify-examples.mjs                 every song
//   node tools/verify-examples.mjs kanal-neon      some songs
//   node tools/verify-examples.mjs --stems         every song, with its tracks
//   node tools/verify-examples.mjs --dry           without room and delay sends,
//                                                  to tell a voice fault from
//                                                  a fault in those effects
//   node tools/verify-examples.mjs --intensity 0.5
//   node tools/verify-examples.mjs --keep DIR      keep the renders in DIR
//
// Build first: `zig build -Doptimize=ReleaseFast`, `node tools/pack-songs.mjs`
// and `bash scripts/cargo.sh build --release --bin music-render` in vendor/walzer.
import { spawnSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

// The limits. The room is walzer's own convolution of walzer's own impulse,
// so a song measures the same with its room and delay as without them
// (--dry). At intensity 1 and 0.5 the 20 songs are within 0.999..1.022 in RMS
// and 0.999 in envelope, and so is each of their 183 tracks alone
// (0.993..1.018 and 0.999). The limits leave about 2% beyond that for a new
// song and no more: a fault in a voice or an effect lands well outside. A
// room that is not walzer's, a comb tank of the same level, measured 0.83
// and 0.86 on a room-heavy song.
//
// The per-track rows are for finding a fault, not for passing: only whole
// songs count.
const RMS_LOW = 0.97;
const RMS_HIGH = 1.04;
const ENVELOPE_MIN = 0.99;

const RATE = 48000;
const root = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const scoreDirs = [join(root, "vendor/walzer/artifacts"), join(root, ".build/scores")];
const songs = join(root, "assets/songs");
const bank = join(songs, "music.tunebank");
const ours = join(root, "zig-out/bin/tune-render");
const theirs = join(root, "vendor/walzer/target/release/music-render");
const packer = join(root, "tools/tunepack.mjs");

let intensity = 1;
let stems = false;
let dry = false;
let keep = null;
const wanted = [];
const argv = process.argv.slice(2);
for (let i = 0; i < argv.length; i++) {
  if (argv[i] === "--stems") stems = true;
  else if (argv[i] === "--dry") dry = true;
  else if (argv[i] === "--intensity") intensity = Number(argv[++i]);
  else if (argv[i] === "--keep") keep = resolve(argv[++i] ?? "");
  else if (argv[i].startsWith("--")) usage(`unknown option ${argv[i]}`);
  else wanted.push(argv[i]);
}
if (!(intensity >= 0 && intensity <= 1)) usage("--intensity needs a number from 0 to 1");
if (keep === root) usage("--keep needs a directory");

function usage(message) {
  console.error(`verify-examples: ${message}`);
  console.error("usage: verify-examples.mjs [song ...] [--stems] [--dry] [--intensity N] [--keep DIR]");
  process.exit(2);
}

for (const [path, hint] of [
  [ours, "zig build -Doptimize=ReleaseFast"],
  [theirs, "bash scripts/cargo.sh build --release --bin music-render (in vendor/walzer)"],
  [bank, "node tools/pack-songs.mjs"],
]) {
  if (!existsSync(path)) {
    console.error(`verify-examples: ${path} is missing; run: ${hint}`);
    process.exit(2);
  }
}

const work = keep ?? mkdtempSync(join(tmpdir(), "verify-examples-"));
mkdirSync(work, { recursive: true });

function run(command, args) {
  const result = spawnSync(command, args, { cwd: root, encoding: "utf8" });
  if (result.error || result.status !== 0) {
    throw new Error(`${basename(command)} ${args.join(" ")}\n${result.error?.message ?? result.stdout + result.stderr}`);
  }
}

// The samples of a 16-bit WAV, interleaved, as floats.
function readWav(path) {
  const bytes = readFileSync(path);
  let at = 12;
  let channels = 2;
  while (at + 8 <= bytes.length) {
    const id = bytes.toString("ascii", at, at + 4);
    const size = bytes.readUInt32LE(at + 4);
    if (id === "fmt ") {
      channels = bytes.readUInt16LE(at + 10);
      const bits = bytes.readUInt16LE(at + 22);
      if (bytes.readUInt16LE(at + 8) !== 1 || bits !== 16) throw new Error(`${path}: not 16-bit PCM`);
      if (bytes.readUInt32LE(at + 12) !== RATE) throw new Error(`${path}: not ${RATE} Hz`);
    } else if (id === "data") {
      const count = Math.floor(Math.min(size, bytes.length - at - 8) / 2);
      const samples = new Float32Array(count);
      for (let i = 0; i < count; i++) samples[i] = bytes.readInt16LE(at + 8 + i * 2) / 32768;
      return { samples, channels };
    }
    at += 8 + size + (size & 1);
  }
  throw new Error(`${path}: no data chunk`);
}

// RMS of each 10 ms window.
function envelope({ samples, channels }) {
  const step = Math.round(RATE * 0.01) * channels;
  const out = [];
  for (let i = 0; i + step <= samples.length; i += step) {
    let sum = 0;
    for (let j = i; j < i + step; j++) sum += samples[j] * samples[j];
    out.push(Math.sqrt(sum / step));
  }
  return out;
}

function correlation(a, b) {
  const n = Math.min(a.length, b.length);
  let meanA = 0;
  let meanB = 0;
  for (let i = 0; i < n; i++) {
    meanA += a[i] / n;
    meanB += b[i] / n;
  }
  let ab = 0;
  let aa = 0;
  let bb = 0;
  for (let i = 0; i < n; i++) {
    ab += (a[i] - meanA) * (b[i] - meanB);
    aa += (a[i] - meanA) ** 2;
    bb += (b[i] - meanB) ** 2;
  }
  return aa > 0 && bb > 0 ? ab / Math.sqrt(aa * bb) : 0;
}

function level(samples) {
  let sum = 0;
  let peak = 0;
  for (const x of samples) {
    sum += x * x;
    peak = Math.max(peak, Math.abs(x));
  }
  return { rms: Math.sqrt(sum / Math.max(1, samples.length)), peak };
}

// Render a score with walzer and a packed song with our engine, for as long
// as walzer plays it (one pass of a loop, or a one-shot and its tail).
function measure(name, scorePath, songPath, bankArgs) {
  const reference = join(work, `${name}.walzer.wav`);
  const render = join(work, `${name}.tune.wav`);
  run(theirs, [scorePath, reference, String(RATE), String(intensity)]);
  const a = readWav(reference);
  const seconds = a.samples.length / a.channels / RATE;
  run(ours, [songPath, render, String(seconds), String(intensity), ...bankArgs]);
  const b = readWav(render);
  const n = Math.min(a.samples.length, b.samples.length);
  const theirLevel = level(a.samples.subarray(0, n));
  const ourLevel = level(b.samples.subarray(0, n));
  return {
    name,
    seconds,
    silent: theirLevel.rms < 1e-5 && ourLevel.rms < 1e-5,
    ratio: theirLevel.rms > 0 ? ourLevel.rms / theirLevel.rms : Infinity,
    peak: ourLevel.peak,
    theirPeak: theirLevel.peak,
    envelope: correlation(envelope(a), envelope(b)),
  };
}

const passes = (m) => m.silent || (m.ratio >= RMS_LOW && m.ratio <= RMS_HIGH && m.envelope >= ENVELOPE_MIN);

function row(m, indent = "") {
  if (m.silent) return `${indent}${m.name.padEnd(18 - indent.length)}  silent in both`;
  return (
    `${indent}${m.name.padEnd(18 - indent.length)} ${m.seconds.toFixed(1).padStart(6)} ` +
    `${m.ratio.toFixed(3).padStart(7)} ${m.peak.toFixed(3).padStart(7)} ${m.theirPeak.toFixed(3).padStart(7)} ` +
    `${m.envelope.toFixed(3).padStart(7)}${passes(m) ? "" : "  <-- outside the limits"}`
  );
}

// Measure a changed copy of a score, packed with its samples inline.
function measureVariant(label, score) {
  const scorePath = join(work, `${label}.json`);
  const songPath = join(work, `${label}.tune`);
  writeFileSync(scorePath, JSON.stringify(score));
  run(process.execPath, [packer, scorePath, songPath]);
  return measure(label, scorePath, songPath, []);
}

// A score without its room and delay sends.
function withoutSends(score) {
  const events = score.events.map((e) => {
    const { room, delay, ...p } = e.p ?? {};
    return { ...e, p };
  });
  return { ...score, events };
}

function measureSong(name, score) {
  if (dry) return { ...measureVariant(`${name}.dry`, score), name };
  return measure(name, scorePaths.get(name), join(songs, `${name}.tune`), ["--bank", bank]);
}

// The same measurement for each track alone: the score with only that
// track's events. Ducks triggered by other tracks are gone on both sides.
function measureTracks(name, score) {
  const rows = [];
  score.tracks.forEach((track, index) => {
    const events = score.events.filter((e) => e.track === index);
    if (events.length === 0) return;
    const trackName = String(track.name ?? index);
    rows.push({ ...measureVariant(`${name}.${trackName}`, { ...score, events }), name: trackName });
  });
  return rows;
}

const scorePaths = new Map();
for (const dir of scoreDirs.filter((d) => existsSync(d))) {
  for (const f of readdirSync(dir).filter((f) => f.endsWith(".json"))) scorePaths.set(basename(f, ".json"), join(dir, f));
}
const names = wanted.length ? wanted : [...scorePaths.keys()].sort();
for (const name of names) {
  if (!scorePaths.has(name)) usage(`no score named ${name}; run node tools/pack-songs.mjs`);
}

console.log(`intensity ${intensity}${dry ? ", no room or delay sends" : ""}; limits: rms ${RMS_LOW}..${RMS_HIGH}, env >= ${ENVELOPE_MIN}`);
console.log(`${"song".padEnd(18)} ${"s".padStart(6)} ${"rms".padStart(7)} ${"peak".padStart(7)} ${"walzer".padStart(7)} ${"env".padStart(7)}`);
let failed = 0;
try {
  for (const name of names) {
    const parsed = JSON.parse(readFileSync(scorePaths.get(name), "utf8"));
    const score = dry ? withoutSends(parsed) : parsed;
    const m = measureSong(name, score);
    console.log(row(m));
    if (!passes(m)) failed++;
    if (stems || !passes(m)) {
      for (const track of measureTracks(name, score)) console.log(row(track, "  "));
    }
  }
} catch (error) {
  console.error(`verify-examples: ${error.message}`);
  process.exitCode = 2;
} finally {
  if (!keep) rmSync(work, { recursive: true, force: true });
}
if (process.exitCode !== 2) {
  console.log(failed ? `${failed} of ${names.length} songs outside the limits` : `all ${names.length} songs within the limits`);
  process.exitCode = failed ? 1 : 0;
}
