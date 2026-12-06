// Exercise the exact JavaScript shipped in the keyboard, without a microphone.
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const source = fs.readFileSync('ScribeKeyboard/WebAudioCapture.swift', 'utf8');
const script = source.match(/<body><script>([\s\S]*?)<\/script>/)[1]
  .replace('\\(Int(sampleRate))', '16000');

function fixture({ delayedPermission = false, delayedResume = false } = {}) {
  const messages = [], tracks = [], processors = [], intervals = new Map(), listeners = {};
  let now = 0, serial = 0, resolvePermission, resolveResume;
  const stream = () => {
    const track = { stopped: false, stop() { this.stopped = true; } };
    tracks.push(track);
    return { getTracks: () => [track], getAudioTracks: () => [track] };
  };
  const context = {
    performance: { now: () => now },
    setInterval(fn) { intervals.set(++serial, fn); return serial; },
    clearInterval(id) { intervals.delete(id); },
    btoa: s => Buffer.from(s, 'binary').toString('base64'),
    navigator: {
      audioSession: { type: 'auto', state: 'active' },
      mediaDevices: { getUserMedia: () => delayedPermission
        ? new Promise(r => { resolvePermission = () => r(stream()); }) : Promise.resolve(stream()) },
    },
    AudioContext: class {
      sampleRate = 48000;
      state = 'running';
      resume() { return delayedResume ? new Promise(r => { resolveResume = r; }) : Promise.resolve(); }
      close() { this.state = 'closed'; return Promise.resolve(); }
      createScriptProcessor() { const p = { connect() {}, disconnect() {} }; processors.push(p); return p; }
      createGain() { return { gain: {}, connect() {}, disconnect() {} }; }
      createMediaStreamSource() { return { connect() {}, disconnect() {} }; }
    },
    webkit: { messageHandlers: { capture: { postMessage: m => messages.push(m) } } },
    addEventListener: (name, callback) => { listeners[name] = callback; },
  };
  context.window = context;
  vm.createContext(context);
  vm.runInContext(script, context);
  return {
    context, messages, tracks, processors, intervals, listeners,
    resolvePermission: () => resolvePermission(), resolveResume: () => resolveResume(),
    advance(ms) { now += ms; for (const fn of [...intervals.values()]) fn(); },
  };
}

test('capture begins only on request; PCM is 16 kHz mono and stops before acknowledgement', async () => {
  const f = fixture();
  assert.equal(f.tracks.length, 0);
  await f.context.startCapture('one');
  const processor = f.processors[0];
  processor.onaudioprocess({ inputBuffer: { getChannelData: () => new Float32Array(960).fill(0.5) } });
  const audio = f.messages.find(m => m.type === 'audio');
  assert.equal(Buffer.from(audio.data, 'base64').length, 640);
  assert.equal(audio.token, 'one');
  assert.equal(audio.rms, 0.5);
  f.context.stopCapture();
  assert.ok(f.tracks.every(t => t.stopped));
  assert.equal(processor.onaudioprocess, null);
  assert.equal(f.messages.at(-1).type, 'stopped');
  assert.equal(f.context.navigator.audioSession.type, 'auto');
  assert.equal(f.intervals.size, 0);
});

test('cancel during permission wait stops the late stream without starting audio', async () => {
  const f = fixture({ delayedPermission: true });
  const pending = f.context.startCapture('cancelled');
  f.context.stopCapture();
  f.resolvePermission();
  await pending;
  assert.ok(f.tracks[0].stopped);
  assert.equal(f.processors.length, 0);
  assert.equal(f.messages.filter(m => m.type === 'started').length, 0);
});

test('cancel during AudioContext resume cannot install a late processor', async () => {
  const f = fixture({ delayedResume: true });
  const pending = f.context.startCapture('cancelled');
  await new Promise(setImmediate);
  f.context.stopCapture();
  f.resolveResume();
  await pending;
  assert.ok(f.tracks[0].stopped);
  assert.equal(f.processors.length, 0);
});

test('lost native heartbeat shuts down capture', async () => {
  const f = fixture();
  await f.context.startCapture('suspended');
  f.advance(2000);
  assert.equal(f.tracks[0].stopped, false);
  f.advance(1500);
  assert.ok(f.tracks[0].stopped);
  assert.equal(f.messages.at(-1).reason, 'native-heartbeat-expired');
});

test('page dismissal shuts down capture', async () => {
  const f = fixture();
  await f.context.startCapture('dismissed');
  f.listeners.pagehide();
  assert.ok(f.tracks[0].stopped);
  assert.equal(f.intervals.size, 0);
});

test('new capture stops the prior stream and tags callbacks by generation', async () => {
  const f = fixture();
  await f.context.startCapture('old');
  await f.context.startCapture('new');
  assert.ok(f.tracks[0].stopped);
  assert.equal(f.tracks[1].stopped, false);
  assert.equal(f.messages.at(-1).token, 'new');
  f.context.stopCapture();
});
