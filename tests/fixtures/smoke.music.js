// A small walzer song for the first binary-playback slice.
// It uses only the features the first runtime supports:
// sample playback, sine/triangle, gain, pan, ADSR and a low-pass.
import { chord, note, song, sound } from "walzerjs";

const kick = sound("bd*4").gain(0.9);
const snare = sound("~ sd ~ sd").gain(0.5).pan(0.55);
const hats = sound("hh*8").gain(0.22).pan(0.65);
const bass = note("c2 c2 g1 g1").sound("triangle").gain(0.35)
  .lpf(700).attack(0.01).release(0.12);
const pad = chord("<Cmaj7 Abmaj7>").voicing().sound("sine").gain(0.06)
  .attack(0.4).release(0.8);
const bell = note("c6 e6 g6").sound("sine").gain(0.2)
  .attack(0.005).decay(0.25).sustain(0).release(0.4).pan(0.65);

export default song(
  { title: "Tune smoke", bpm: 110, bars: 4, loop: true },
  { kick, snare, hats, pad, 0.25: { bass }, 0.5: { bell } },
);
