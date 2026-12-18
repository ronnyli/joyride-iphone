// Pre-flight for Scripts/bundle-kernel.sh, runnable without Xcode:
//
//   node ios/Scripts/preflight.mjs
//
// It applies the same transform the build phase applies to
// kernel/runtime/skydive/*.mjs, evaluates the result in a V8 context with the
// same globals KernelHost injects into JavaScriptCore, and replays one Live Voice
// turn. Use it to check an upstream kernel bump before touching the app.
import fs from 'node:fs';
import path from 'node:path';
import vm from 'node:vm';
import assert from 'node:assert/strict';
import {fileURLToPath} from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const kernel = path.join(here, '..', '..', 'kernel', 'runtime', 'skydive');

function bundle() {
  const timing = fs.readFileSync(path.join(kernel, 'timing.json'), 'utf8').replace(/\n/g, '');
  const parts = [`const timing = ${timing};`];
  for (const name of ['commands', 'android', 'session', 'peer']) {
    const source = fs.readFileSync(path.join(kernel, name + '.mjs'), 'utf8')
      .split('\n').filter(line => !line.startsWith('import '))
      .map(line => line.replace(/^export /, '')).join('\n');
    parts.push(source);
  }
  return parts.join('\n');
}

const log = [];
let current = '';
const sandbox = {
  randomUUID: () => crypto.randomUUID(),
  utf8Size: text => Buffer.byteLength(text),
  takeMessage: () => current,
  activate: () => log.push(['activate']),
  endCall: (failed, denied) => log.push(['endCall', failed, denied]),
  sendMessage: text => log.push(['send', JSON.parse(text)]),
  alarm: () => {},
  cancelAlarm: () => {},
  dispatch: (id, method, params) => {
    log.push(['call', method, JSON.parse(params)]);
    setTimeout(() => post({type: 'reply', value: true, id}, false), 0);
  },
};
sandbox.globalThis = sandbox;
vm.createContext(sandbox);
vm.runInContext(bundle(), sandbox);

async function post(message, settle = true) {
  current = JSON.stringify(message);
  vm.runInContext('pump()', sandbox);
  current = '';
  if (settle) await new Promise(resolve => setTimeout(resolve, 30));
}

const calls = () => log.filter(entry => entry[0] === 'call').map(entry => ({method: entry[1], params: entry[2]}));
const receipts = () => log.filter(entry => entry[0] === 'send').map(entry => entry[1])
  .filter(message => message.type === 'computer.command.results').flatMap(message => message.results);
const frame = {input_window: 1, frame_id: 1000, input_video_capture_ntp_ms: 1000, width: 540, height: 1170};
const ready = (id, command, stamp = 1000) => [
  {command_id: id, op: 'begin', command_type: command.type},
  {command_id: id, op: 'ready', command, input_video_capture_ntp_ms: stamp}];
const batch = (seq, ...updates) => JSON.stringify({type: 'computer.commands', batch_seq: seq, updates});

await post({type: 'start', value: {id: 'session-1', task: '', ink: true}});
assert.deepEqual(log.map(entry => entry[0]), [], 'nothing is captured before the service confirms');

await post({type: 'event', value: JSON.stringify({type: 'session.created', session: {id: 'session-1'}})});
assert.deepEqual(log.map(entry => entry[0]), ['activate'], 'a live voice session starts capture');

await post({type: 'frame', value: frame});

await post({type: 'event', value: batch(0,
  ...ready('m1', {type: 'computer.move', x: {absolute: 100}, y: {absolute: 200}}),
  ...ready('m2', {type: 'computer.click', button: 'left'}))});
const stream_id = calls()[0].params.stream_id, app = 'phone';
assert.deepEqual(calls().map(call => [call.method, call.params]), [
  ['skydive_cursor', {x: 100, y: 200, stream_id, input_window: 1, app}],
  ['click', {x: 100, y: 200, mouse_button: 'left', stream_id, input_window: 1, app}],
]);
assert.deepEqual(receipts().map(r => [r.command_id, r.status]),
  [['m1', 'succeeded'], ['m2', 'succeeded']]);

await post({type: 'frame', value: {...frame, frame_id: 2000, input_video_capture_ntp_ms: 2000}});
await post({type: 'event', value: JSON.stringify({type: 'computer.commands', batch_seq: 1, updates: [
  ...ready('h1', {type: 'computer.hold', key: 'cmd'}, 2000),
  ...ready('p1', {type: 'computer.press', key: 'a'}, 2000),
  ...ready('r1', {type: 'computer.release', key: 'cmd'}, 2000),
]})});
await post({type: 'event', value: batch(2, ...ready('t1', {type: 'computer.text', text: 'hello'}, 2000))});
assert.deepEqual(calls().slice(2).map(call => call.params.key ?? call.params.text), ['ctrl+a', 'hello']);

const before = calls().length;
await post({type: 'event', value: JSON.stringify({type: 'computer.commands', batch_seq: 3, updates: [
  {command_id: 's1', op: 'begin', command_type: 'computer.click'},
  {command_id: 's1', op: 'ready', command: {type: 'computer.click', button: 'left'},
   input_video_capture_ntp_ms: 7}]})});
assert.equal(calls().length, before, 'a stale picture never becomes input');
assert.deepEqual(receipts().slice(-1).map(r => [r.command_id, r.status, r.code]),
  [['s1', 'skipped', 'stale_context']]);

await post({type: 'event', value: JSON.stringify({type: 'closed', reason: 'server_closed'})});
assert.deepEqual(log.filter(entry => entry[0] === 'endCall'), [['endCall', false, false]]);
console.log('preflight OK: upstream kernel bundles and runs unchanged');
