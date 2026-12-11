// Ogg Vorbis encoding for the sample bank, with libvorbis compiled to wasm
// (the wasm-media-encoders package; run `npm ci` at the repo root once).
//
// libvorbis picks a random stream serial, so two runs of the encoder differ
// in each page's serial and checksum. `encodeVorbis` sets a fixed serial and
// recomputes the checksums: the same PCM always gives the same bytes.

const SERIAL = 0x656e7574; // "tune"
const PAGE_HEADER = 27;

let encoder = null;

async function oggEncoder() {
  if (encoder) return encoder;
  let createOggEncoder;
  try {
    ({ createOggEncoder } = await import("wasm-media-encoders"));
  } catch (error) {
    if (error.code !== "ERR_MODULE_NOT_FOUND") throw error;
    throw new Error("the Vorbis encoder is not installed; run `npm ci` at the repo root");
  }
  encoder = await createOggEncoder();
  return encoder;
}

// The Ogg checksum: CRC-32 with polynomial 0x04c11db7, no reflection, initial
// value 0, over the page with its checksum field zeroed.
const CRC_TABLE = new Uint32Array(256);
for (let i = 0; i < 256; i++) {
  let r = i << 24;
  for (let bit = 0; bit < 8; bit++) r = r & 0x80000000 ? (r << 1) ^ 0x04c11db7 : r << 1;
  CRC_TABLE[i] = r >>> 0;
}

function oggCrc(bytes) {
  let crc = 0;
  for (let i = 0; i < bytes.length; i++) crc = ((crc << 8) ^ CRC_TABLE[((crc >>> 24) ^ bytes[i]) & 0xff]) >>> 0;
  return crc;
}

// Rewrites every page of an Ogg stream, in place, with the fixed serial.
function normalizeOgg(ogg) {
  let at = 0;
  while (at < ogg.length) {
    if (at + PAGE_HEADER > ogg.length || ogg.toString("latin1", at, at + 4) !== "OggS") {
      throw new Error(`the Vorbis encoder wrote a broken Ogg page at byte ${at}`);
    }
    const segments = ogg[at + 26];
    let size = PAGE_HEADER + segments;
    for (let i = 0; i < segments; i++) size += ogg[at + PAGE_HEADER + i];
    if (at + size > ogg.length) throw new Error(`the Vorbis encoder wrote a short Ogg page at byte ${at}`);
    const page = ogg.subarray(at, at + size);
    page.writeUInt32LE(SERIAL, 14);
    page.writeUInt32LE(0, 22);
    page.writeUInt32LE(oggCrc(page), 22);
    at += size;
  }
  return ogg;
}

// Interleaved 16-bit PCM in, one Ogg Vorbis stream out. `quality` is
// libvorbis's VBR quality, -1 to 10.
export async function encodeVorbis(pcm16, channels, sampleRate, quality) {
  const frames = pcm16.length / (channels * 2);
  const planes = Array.from({ length: channels }, () => new Float32Array(frames));
  for (let i = 0; i < frames; i++) {
    for (let c = 0; c < channels; c++) planes[c][i] = pcm16.readInt16LE((i * channels + c) * 2) / 32768;
  }
  const e = await oggEncoder();
  e.configure({ channels, sampleRate, vbrQuality: quality });
  // The encoder reuses its output buffer, so copy each result.
  const parts = [Buffer.from(e.encode(planes)), Buffer.from(e.finalize())];
  return normalizeOgg(Buffer.concat(parts));
}
