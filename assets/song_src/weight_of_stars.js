import { chord, note, sound, song } from "walzerjs";

// ==================================================
// THE WEIGHT OF STARS
// 32 bars | 72 BPM | D minor
// Cinematic ambient / progressive atmospheric
// ==================================================

const harmony = "<Dm9 Bbmaj7 Fadd9 Csus2 Am7 Gm9 Dm9 A7sus4>";

// --------------------------------------------------
// INTENSITY 0.0 — THE FOUNDATION
// --------------------------------------------------

// Wide, warm, slowly evolving harmonic bed.
const foundation = chord(harmony)
  .voicing("rootless")
  .sound("warmPad")
  .gain(0.16)
  .lpf(1800)
  .attack(4)
  .release(5)
  .room(0.65);

// Deep sub drone.
const subDrone = note("<d2 d2 f2 c2 a1 g1 d2 a1>")
  .sound("sine")
  .gain(0.16)
  .attack(3)
  .release(4)
  .lpf(100);

// Very distant atmospheric texture.
const atmosphere = note("<d4 ~ a4 ~ f4 ~ c5 ~>")
  .sound("voxOo")
  .gain(0.035)
  .attack(3)
  .release(5)
  .room(0.9);

// --------------------------------------------------
// INTENSITY 0.15 — DEPTH
// --------------------------------------------------

const upperAtmosphere = chord(harmony)
  .voicing("close")
  .anchor("c5")
  .sound("pad")
  .gain(0.045)
  .attack(4)
  .release(5)
  .lpf(2800)
  .room(0.9);

const distantStrings = chord(harmony)
  .voicing("close")
  .anchor("e5")
  .sound("warmPad")
  .gain(0.045)
  .attack(5)
  .release(5)
  .lpf(3500)
  .room(0.8);

// --------------------------------------------------
// INTENSITY 0.28 — MELODIC ELEMENTS
// --------------------------------------------------

const piano = note(
  "<d5 ~ ~ a4> <~ c5 ~ f5> <a4 ~ ~ e5> <~ d5 ~ c5>"
)
  .sound("grand")
  .gain(0.10)
  .release(4)
  .room(0.8)
  .delay(0.3, 0.75, 0.5);

const distantBells = note(
  "<~ ~ a5 ~> <~ f6 ~ ~> <~ ~ c6 ~> <~ e6 ~ ~>"
)
  .sound("bell")
  .gain(0.045)
  .release(4)
  .room(0.9)
  .delay(0.4, 0.8, 0.6);

// --------------------------------------------------
// INTENSITY 0.40 — MOTION
// --------------------------------------------------

const arpeggio = chord(harmony)
  .voicing("close")
  .anchor("e5")
  .arp("0 ~ 1 2 ~ 3 2 1")
  .sound("pluck")
  .gain(0.055)
  .release(2)
  .room(0.55)
  .delay(0.25, 0.5, 0.45);

const pulse = note("<d3 ~ d3 ~ a2 ~ a2 ~>")
  .sound("triangle")
  .gain(0.075)
  .attack(0.15)
  .release(1)
  .lpf(450);

const vocalLayer = chord(harmony)
  .voicing("close")
  .anchor("c5")
  .sound("voxAh")
  .gain(0.035)
  .attack(2)
  .release(4)
  .room(0.9);

// --------------------------------------------------
// INTENSITY 0.52 — BUILDING ENERGY
// --------------------------------------------------

// A more pronounced low-end pulse.
const bass = chord(harmony)
  .rootNotes(2)
  .struct("x ~ x ~")
  .sound("bass")
  .gain(0.22)
  .lpf(500)
  .attack(0.02)
  .release(0.5);

const rhythmicPulse = sound("kickSoft ~ ~ kickSoft")
  .gain(0.24)
  .room(0.2)
  .during("8-32");

const tickingPercussion = sound("~ ~ hh ~")
  .gain(0.12)
  .room(0.3)
  .during("8-32");

// --------------------------------------------------
// INTENSITY 0.64 — THE RHYTHM ARRIVES
// --------------------------------------------------

// A real kick pattern, with weight.
const kick = sound("bd ~ bd ~")
  .gain(0.65)
  .during("8-32");

const snare = sound("~ ~ sd ~")
  .gain(0.35)
  .room(0.25)
  .during("8-32");

const hats = sound("hh*4")
  .gain(0.10)
  .room(0.2)
  .during("8-32");

// More aggressive bass.
const drivingBass = chord(harmony)
  .rootNotes(1)
  .struct("x ~ x x ~ x ~ x")
  .sound("sawtooth")
  .gain(0.17)
  .lpf(350)
  .drive(0.3)
  .duck(0.35)
  .during("8-32");

// --------------------------------------------------
// INTENSITY 0.75 — CINEMATIC POWER
// --------------------------------------------------

const heavyKick = sound("kick808 ~ ~ kick")
  .gain(0.38)
  .during("16-32");

const lowTom = sound("~ ~ ~ tom")
  .gain(0.32)
  .room(0.35)
  .during("16-32");

const orchestralHits = sound("~ ~ ~ bassDrum")
  .gain(0.28)
  .room(0.5)
  .during("16-32");

// Thick, wide synth chords.
const powerChords = chord(harmony)
  .voicing("full")
  .sound("supersaw")
  .gain(0.095)
  .unison(4)
  .spread(0.7)
  .detune(0.12)
  .lpf(2400)
  .attack(0.8)
  .release(2)
  .room(0.55)
  .during("16-32");

// A more prominent upper melody.
const cinematicLead = note(
  "<d5 f5 a5 ~> <c5 f5 a5 ~> <a4 c5 e5 ~> <g4 d5 f5 ~>"
)
  .sound("lead")
  .gain(0.10)
  .attack(0.2)
  .release(1.5)
  .delay(0.2, 0.4, 0.35)
  .during("16-32");

// --------------------------------------------------
// INTENSITY 0.85 — FULL MOMENTUM
// --------------------------------------------------

// Faster percussion.
const drivingHats = sound("hh*8")
  .gain(0.14)
  .during("20-32");

const extraPercussion = sound("~ cp ~ ~ cp ~ ~ ~")
  .gain(0.25)
  .room(0.3)
  .during("20-32");

// Distorted low synth layer.
const distortedBass = note(
  "<d2 d2 d2 a1> <bb1 bb1 f2 bb1> <f2 f2 c2 f2> <c2 c2 g1 c2>"
)
  .sound("sawtooth")
  .gain(0.19)
  .lpf(600)
  .drive(0.55)
  .duck(0.5)
  .during("20-32");

// More dramatic orchestral texture.
const brass = chord(harmony)
  .voicing("full")
  .sound("brassChord")
  .gain(0.09)
  .attack(0.5)
  .release(2)
  .room(0.45)
  .during("20-32");

// --------------------------------------------------
// INTENSITY 0.93 — THE PEAK
// --------------------------------------------------

const crash = sound("crash")
  .gain(0.30)
  .room(0.6)
  .during("24-32");

const bigImpacts = sound("~ ~ bassDrum ~")
  .gain(0.45)
  .room(0.65)
  .during("24-32");

const hugeStrings = chord(harmony)
  .voicing("full")
  .sound("warmPad")
  .gain(0.16)
  .attack(1)
  .release(3)
  .lpf(5000)
  .room(0.8)
  .during("24-32");

const upperSynth = chord(harmony)
  .voicing("close")
  .anchor("c6")
  .sound("supersaw")
  .gain(0.055)
  .unison(5)
  .spread(0.8)
  .detune(0.15)
  .attack(1)
  .release(3)
  .room(0.7)
  .during("24-32");

// --------------------------------------------------
// INTENSITY 0.98 — FINAL FLOURISHES
// --------------------------------------------------

const cymbalSwell = sound("cymbalSwell")
  .gain(0.16)
  .room(0.9)
  .during("28-32");

const finalBellLine = note(
  "<d6 ~ a5 c6> <f6 ~ e6 ~> <a5 c6 d6 ~> <f6 ~ a6 ~>"
)
  .sound("tubularBells")
  .gain(0.10)
  .release(4)
  .room(0.9)
  .delay(0.35, 0.7, 0.6)
  .during("28-32");

// ==================================================
// SONG
// ==================================================

export default song(
  {
    title: "The Weight of Stars",
    bpm: 72,
    bars: 32,
    seed: 42,
    polyphony: 128,
  },
  {
    foundation,
    subDrone,
    atmosphere,

    0.15: {
      upperAtmosphere,
      distantStrings,
    },

    0.28: {
      piano,
      distantBells,
    },

    0.40: {
      arpeggio,
      pulse,
      vocalLayer,
    },

    0.52: {
      bass,
      rhythmicPulse,
      tickingPercussion,
    },

    0.64: {
      kick,
      snare,
      hats,
      drivingBass,
    },

    0.75: {
      heavyKick,
      lowTom,
      orchestralHits,
      powerChords,
      cinematicLead,
    },

    0.85: {
      drivingHats,
      extraPercussion,
      distortedBass,
      brass,
    },

    0.93: {
      crash,
      bigImpacts,
      hugeStrings,
      upperSynth,
    },

    0.98: {
      cymbalSwell,
      finalBellLine,
    },
  }
);