// Compile one walzer song to a self-contained Score v2 JSON.
// This is a build-time tool. It uses the walzer compiler from references/walzer.
// Run it with the walzer install's tsx:
//   references/walzer/node_modules/.bin/tsx tools/compile-walzer.mts song.music.js out.json
import { readFile, writeFile } from "node:fs/promises";
import { compileCode, nodePrepared, skippedText } from "../references/walzer/scripts/program.ts";
import { packedScore } from "../references/walzer/src/backends/assets.ts";

const [input, output] = process.argv.slice(2);
if (!input || !output) {
  console.error("usage: compile-walzer.mts <song.music.js> <out.json>");
  process.exit(2);
}

const compiled = compileCode(await readFile(input, "utf8"));
for (const warning of compiled.warnings) console.warn(`warning: ${warning}`);
const prepared = await nodePrepared(compiled);
const skipped = skippedText(prepared);
if (skipped) console.warn(`warning: ${skipped}`);
await writeFile(output, packedScore(prepared));

const score = prepared.score;
console.log(
  `${score.title ?? input}: ${score.tracks.length} tracks, ` +
    `${score.events.length} events, ${score.bars} bars, ` +
    `${score.seconds.toFixed(3)} s -> ${output}`,
);
