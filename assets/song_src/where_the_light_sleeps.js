import { chord, note, sound, song } from "walzerjs";

// Eight-bar harmonic progression.
// D minor, with open extensions and suspended harmony.
const harmony = "<Dm9 Bbmaj7 Fadd9 Csus2 Am7 Gm9 Dm9 Csus2>";

// --------------------------------------------------
// INTENSITY 0.0 — FOUNDATION
// The music should already sound complete here.
// --------------------------------------------------

// Deep, warm harmonic bed.
const atmosphere = chord(harmony)
  .voicing("rootless")
  .sound("warmPad")
  .gain(0.20)
  .lpf(1600)
  .attack(3)
  .release(5)
  .room(0.8);

// Very low sub drone, almost felt rather than heard.
const drone = note("<d2 d2 f2 c2>")
  .sound("sine")
  .gain(0.12)
  .attack(4)
  .release(6)
  .lpf(180);

// --------------------------------------------------
// INTENSITY 0.20 — DEPTH
// Adds a second layer of harmonic movement.
// --------------------------------------------------

const softWaves = chord(harmony)
  .voicing("close")
  .anchor("c5")
  .sound("pad")
  .gain(0.055)
  .lpf(2200)
  .attack(4)
  .release(6)
  .room(0.9);

const lowTexture = note("<a3 f3 e3 g3>")
  .sound("triangle")
  .gain(0.035)
  .lpf(900)
  .attack(3)
  .release(5)
  .room(0.9);

// --------------------------------------------------
// INTENSITY 0.35 — DISTANT MELODIES
// Sparse, isolated notes with long tails.
// --------------------------------------------------

const distantPiano = note(
  "<~ ~ a4 ~> <~ c5 ~ ~> <~ ~ f5 ~> <~ e5 ~ ~>"
)
  .sound("grand")
  .gain(0.12)
  .attack(0.8)
  .release(5)
  .room(0.85)
  .delay(0.3, 0.75, 0.65);

const glassNotes = note(
  "<d6 ~ ~ ~> <~ ~ a5 ~> <~ f6 ~ ~> <~ ~ c6 ~>"
)
  .sound("bell")
  .gain(0.045)
  .release(4)
  .room(0.9)
  .delay(0.4, 0.8, 0.7);

// --------------------------------------------------
// INTENSITY 0.50 — MOVEMENT
// Gentle repeating figures.
// --------------------------------------------------

const arpeggio = chord(harmony)
  .voicing("close")
  .anchor("e5")
  .arp("0 ~ 2 ~ 1 ~ 3 ~")
  .sound("vibraphone")
  .gain(0.045)
  .release(2)
  .room(0.8)
  .delay(0.3, 0.6, 0.5);

const airyVoices = note("<d5 ~ a4 ~ f5 ~ a4 ~>")
  .sound("voxOo")
  .gain(0.045)
  .attack(2)
  .release(5)
  .room(0.9)
  .during("2-8");

// --------------------------------------------------
// INTENSITY 0.65 — EXPANSION
// Wider stereo impression and more melodic activity.
// --------------------------------------------------

const highPad = chord(harmony)
  .voicing("close")
  .anchor("c6")
  .sound("supersaw")
  .gain(0.025)
  .lpf(3200)
  .attack(4)
  .release(6)
  .room(0.9);

const pianoMovement = note(
  "<d5 f5 a5 ~> <c5 f5 a5 ~> <c5 f5 a5 ~> <d5 e5 g5 ~>"
)
  .sound("grand")
  .gain(0.065)
  .attack(0.4)
  .release(3)
  .room(0.7)
  .delay(0.2, 0.5, 0.45);

// --------------------------------------------------
// INTENSITY 0.78 — FILL ELEMENTS
// Occasional flourishes, not constant activity.
// --------------------------------------------------

const bellFills = note(
  "<~ d6 ~ a5 ~ f6 ~ a5> <~ ~ c6 ~ e6 ~ g6 ~>"
)
  .sound("tubularBells")
  .gain(0.065)
  .release(3)
  .room(0.9)
  .during("0-2 4-6");

const shimmeringTexture = note(
  "<a5 ~ ~ e6 ~ ~ d6 ~>"
)
  .sound("glass")
  .gain(0.035)
  .attack(1)
  .release(4)
  .room(0.9)
  .delay(0.4, 0.8, 0.7);

// --------------------------------------------------
// INTENSITY 0.90 — FULL ATMOSPHERE
// The richest version, but still ambient.
// --------------------------------------------------

const upperMelody = note(
  "<d5 ~ f5 a5 ~ c6 ~ a5> <~ f5 ~ a5 c6 ~ d6 ~>"
)
  .sound("warmPad")
  .gain(0.065)
  .attack(1.5)
  .release(4)
  .room(0.9);

const orchestralSwell = sound("cymbalSwell")
  .gain(0.045)
  .room(0.9)
  .during("6-8");

// --------------------------------------------------
// SONG
// --------------------------------------------------

export default song(
  {
    title: "Somewhere Beyond",
    bpm: 68,
    bars: 8,
    seed: 42,
  },
  {
    atmosphere,
    drone,

    0.20: {
      softWaves,
      lowTexture,
    },

    0.35: {
      distantPiano,
      glassNotes,
    },

    0.50: {
      arpeggio,
      airyVoices,
    },

    0.65: {
      highPad,
      pianoMovement,
    },

    0.78: {
      bellFills,
      shimmeringTexture,
    },

    0.90: {
      upperMelody,
      orchestralSwell,
    },
  }
);