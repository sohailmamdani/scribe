// Runs the exact bundled engine against whisper.cpp's public JFK fixture.
// Usage: node scripts/test-keyboard-whisper.cjs MODEL.bin JFK.wav
const fs = require('node:fs');
const assert = require('node:assert/strict');
const path = require('node:path');
const [model, wavPath] = process.argv.slice(2);
if (!model || !wavPath) throw new Error('Provide the pinned Base model and 16 kHz mono JFK WAV.');
const wav = fs.readFileSync(wavPath);
assert.equal(wav.toString('ascii', 0, 4), 'RIFF');
assert.equal(wav.toString('ascii', 8, 12), 'WAVE');
let pcm;
for (let offset = 12; offset + 8 <= wav.length;) {
  const length = wav.readUInt32LE(offset + 4);
  const kind = wav.toString('ascii', offset, offset + 4);
  if (kind === 'fmt ') {
    assert.equal(wav.readUInt16LE(offset + 8), 1);
    assert.equal(wav.readUInt16LE(offset + 10), 1);
    assert.equal(wav.readUInt32LE(offset + 12), 16000);
    assert.equal(wav.readUInt16LE(offset + 22), 16);
  }
  if (kind === 'data') pcm = wav.subarray(offset + 8, offset + 8 + length);
  offset += 8 + length + (length % 2);
}
assert(pcm?.length);
const engine = require(path.resolve(__dirname, '../ScribeKeyboard/WhisperWeb/whisper.js'));
engine.onRuntimeInitialized = () => {
  try {
    engine.FS.writeFile('/model.bin', fs.readFileSync(model));
    assert.equal(engine.loadModel(), true);
    engine.FS.unlink('/model.bin');
    engine.FS.writeFile('/audio.pcm', pcm);
    const text = engine.transcribe('en');
    assert.match(text, /ask not what your country can do for you/i);
    assert.match(text, /ask what you can do for your country/i);
    engine.FS.writeFile('/audio.pcm', new Uint8Array());
    assert.match(engine.transcribe('en'), /^ERROR: invalid recording$/);
    engine.FS.writeFile('/audio.pcm', new Uint8Array(16_000 * 2 * 62));
    assert.match(engine.transcribe('en'), /^ERROR: invalid recording$/);
    console.log('PASS: bundled Whisper transcription and recording bounds');
  } catch (error) { console.error(error); process.exitCode = 1; }
};
