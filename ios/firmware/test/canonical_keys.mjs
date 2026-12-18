// Cross-check that the three lists of editor keys are the same list:
//
//   kernel/runtime/skydive/commands.mjs  what upstream can actually emit
//   Joyride/Hands/HandsInput.swift       what the client is willing to send
//   firmware/joyride-hands/editor_keys.h      what the dongle will translate
//
// The C++ test in this directory pins the chord translation. This one pins the
// list itself, by running the real `editorKey` decoder rather than a copy of it.
//
//   node ios/firmware/test/canonical_keys.mjs
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import {fileURLToPath} from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const repo = path.join(here, '..', '..', '..');
const commands = await import(path.join(repo, 'kernel', 'runtime', 'skydive', 'commands.mjs'));

const emitted = new Set();
const note = result => { if (result?.key) emitted.add(result.key); };
const press = (key, held = []) => {
  try { note(commands.editorKey({type: 'computer.press', key}, held)); } catch { /* refused upstream */ }
};
const hotkey = name => {
  try { note(commands.editorKey({type: 'computer.hotkey', name}, [])); } catch { /* refused upstream */ }
};
const hold = key => {
  try { return commands.editorKey({type: 'computer.hold', key}, [])?.held ?? []; } catch { return []; }
};

// Everything a peer can name, in both the one-shot and the split-modifier form.
for (const letter of 'abcdefghijklmnopqrstuvwxyz') press(letter);
for (const letter of 'acxyzv') press('cmd+' + letter);
for (const chord of ['ctrl+z', 'cmd+z', 'ctrl+y', 'cmd+shift+z', 'ctrl+shift+z']) press(chord);
for (const arrow of ['Left', 'Right', 'Up', 'Down']) {
  for (const prefix of ['', 'shift+', 'cmd+', 'cmd+shift+', 'option+', 'option+shift+', 'alt+']) {
    press(prefix + arrow);
  }
}
for (const edge of ['Home', 'End']) {
  for (const prefix of ['', 'shift+', 'cmd+', 'cmd+shift+', 'option+']) press(prefix + edge);
}
for (const key of ['backspace', 'delete', 'BackSpace', 'Delete', 'forward_delete']) press(key);
for (const name of ['select_all', 'undo', 'redo', 'copy', 'cut', 'paste', 'back']) hotkey(name);
for (const held of [hold('cmd'), hold('command'), hold('ctrl')]) {
  if (!held.length) continue;
  for (const key of ['a', 'z', 'c', 'x', 'v', 'shift+z', 'y']) press(key, held);
}

// The iPhone client advertises no symbolic hotkeys, so this is the whole contract:
// exactly what the kernel's editor decoder emits.
const canonical = new Set([...emitted].sort());

const header = fs.readFileSync(path.join(here, '..', 'joyride-hands', 'editor_keys.h'), 'utf8');
const firmware = new Set([...header.matchAll(/^\s*\{"([^"]+)",/gm)].map(match => match[1]));

const swift = fs.readFileSync(path.join(repo, 'ios', 'Joyride', 'Hands', 'HandsInput.swift'), 'utf8');
const block = /\bstatic let keys: Set<String> = \[(.*?)\]/s.exec(swift);
assert.ok(block, 'HandsInput.keys is gone or renamed');
const client = new Set([...block[1].matchAll(/"([^"]+)"/g)].map(match => match[1]));

const same = (a, b, what) =>
  assert.deepEqual([...a].sort(), [...b].sort(), `${what}: only in one side: ${
    JSON.stringify([...a].filter(x => !b.has(x)).concat([...b].filter(x => !a.has(x))))}`);

same(canonical, firmware, 'commands.mjs vs firmware allowlist');
same(canonical, client, 'commands.mjs vs the iOS client');
assert.equal(firmware.size, canonical.size, 'duplicate names in editor_keys.h');

console.log(`canonical_keys: ${canonical.size} keys agree across commands.mjs, the client and the firmware`);
