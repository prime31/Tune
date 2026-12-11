#!/usr/bin/env node
// Pack every song into assets/songs/, all sharing music.tunebank:
//   - the walzer examples, vendor/walzer/examples/*.music.js (scores cached
//     in vendor/walzer/artifacts/, which verify-examples also reads)
//   - our own songs, assets/song_src/*.js (scores cached in .build/scores/)
// Run from anywhere:
//
//   node tools/pack-songs.mjs            compile and pack what changed
//   node tools/pack-songs.mjs --force    compile and pack everything
//
// A score is recompiled when its source or the compiler is newer than it.
// When any score or the packer changed, every song and the bank are packed
// again from nothing, in name order, so the same scores always give the same
// bank. Otherwise nothing is written. The songs and the bank are generated,
// not committed. Any compiler or packer error stops the run.
import { spawnSync } from "node:child_process";
import { existsSync, mkdirSync, readdirSync, rmSync, statSync } from "node:fs";
import { basename, dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const root = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const out = join(root, "assets/songs");
const bank = join(out, "music.tunebank");
const tsx = join(root, "vendor/walzer/node_modules/.bin/tsx");
const compiler = join(root, "tools/compile-walzer.mts");
const packer = [join(root, "tools/tunepack.mjs"), join(root, "tools/ogg-vorbis.mjs")];
const collections = [
  { sources: join(root, "vendor/walzer/examples"), suffix: ".music.js", scores: join(root, "vendor/walzer/artifacts") },
  { sources: join(root, "assets/song_src"), suffix: ".js", scores: join(root, ".build/scores") },
];

const args = process.argv.slice(2);
const force = args.includes("--force");
const unknown = args.filter((arg) => arg !== "--force");
if (unknown.length) {
  console.error(`usage: pack-songs.mjs [--force]\nunknown argument: ${unknown[0]}`);
  process.exit(2);
}

function run(command, commandArgs, what) {
  const result = spawnSync(command, commandArgs, { cwd: root, encoding: "utf8" });
  if (result.error || result.status !== 0) {
    console.error(`pack-songs: ${what} failed`);
    console.error(result.error?.message ?? `${result.stdout}${result.stderr}`);
    process.exit(1);
  }
  return result.stdout;
}

const mtime = (path) => (existsSync(path) ? statSync(path).mtimeMs : 0);

// Every song by name: its source and its compiled score.
const songs = new Map();
for (const { sources, suffix, scores } of collections) {
  if (!existsSync(sources)) continue;
  for (const file of readdirSync(sources).filter((f) => f.endsWith(suffix))) {
    const name = basename(file, suffix);
    const source = join(sources, file);
    if (songs.has(name)) {
      console.error(`pack-songs: ${source} has the same name as ${songs.get(name).source}`);
      process.exit(1);
    }
    songs.set(name, { source, score: join(scores, `${name}.json`) });
  }
}
const names = [...songs.keys()].sort();
if (names.length === 0) {
  console.error("pack-songs: no song sources; run `git submodule update --init`");
  process.exit(1);
}

const compilerTime = mtime(compiler);
for (const name of names) {
  const { source, score } = songs.get(name);
  if (!force && mtime(score) >= Math.max(mtime(source), compilerTime)) continue;
  mkdirSync(dirname(score), { recursive: true });
  console.log(run(tsx, [compiler, source, score], `compiling ${name}`).trim());
}

// The bank was packed after every score and the packer, and every song is
// there: nothing to do.
const bankTime = mtime(bank);
const newest = Math.max(...names.map((name) => mtime(songs.get(name).score)), ...packer.map(mtime));
const packed = existsSync(out) ? readdirSync(out).filter((f) => f.endsWith(".tune")).sort() : [];
const current = packed.length === names.length && names.every((name, i) => packed[i] === `${name}.tune`);
if (!force && current && bankTime > newest) {
  console.log(`pack-songs: ${names.length} songs up to date`);
  process.exit(0);
}

mkdirSync(out, { recursive: true });
// Songs of an older pack point into the old bank; neither may survive.
for (const file of readdirSync(out).filter((f) => f.endsWith(".tune") || f.endsWith(".tunebank"))) {
  rmSync(join(out, file));
}

let songBytes = 0;
for (const name of names) {
  const song = join(out, `${name}.tune`);
  run(process.execPath, [packer[0], songs.get(name).score, song, "--bank", bank], `packing ${name}`);
  const bytes = statSync(song).size;
  songBytes += bytes;
  console.log(`${name.padEnd(24)} ${String(bytes).padStart(8)} bytes`);
}
console.log(`${names.length} songs, ${songBytes} bytes; ${basename(bank)} ${statSync(bank).size} bytes`);
