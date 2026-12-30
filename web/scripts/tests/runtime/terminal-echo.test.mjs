import assert from 'node:assert/strict';
import test from 'node:test';
import xterm from '@xterm/xterm';
import { TerminalEcho } from '../../../src/lib/runtime/terminal-echo.ts';

const prompt = '\x1b[?2004h$ ';

async function shell(t) {
  let now = 0;
  t.mock.method(performance, 'now', () => now);
  const terminal = new xterm.Terminal({ cols: 20, rows: 4 });
  let preview;
  const echo = new TerminalEcho(terminal, (value) => (preview = value));
  t.after(() => {
    echo.reset();
    terminal.dispose();
  });
  function wait(ms) {
    now += ms;
  }
  async function output(data, delay = 150) {
    wait(delay);
    await new Promise((resolve) => terminal.write(data, resolve));
  }
  await output(prompt);
  terminal.onData((text) => echo.input(text));
  return {
    key: (text) => terminal.input(text, true),
    output,
    wait,
    preview: () => preview,
  };
}

test('only the unconfirmed suffix covers the shell, even across repaints and backspaces', async (t) => {
  const { key, output, preview } = await shell(t);
  key('e');
  key('c');
  assert.equal(preview(), undefined);
  await output('e');
  assert.deepEqual(preview(), { column: 3, row: 0, text: 'c', width: 1 });
  key('h');
  key('o');
  await output('\r$ \x1b[32mech\x1b[0m');
  assert.deepEqual(preview(), { column: 5, row: 0, text: 'o', width: 1 });
  await output('o');
  assert.equal(preview(), undefined);
  key('\x7f');
  assert.deepEqual(preview(), { column: 5, row: 0, text: '', width: 1 });
  key('x');
  assert.equal(preview().text, 'x');
  await output('\bX');
  assert.equal(preview(), undefined);
  key('y');
  assert.equal(preview(), undefined);
});

test('fast echoes and unconfirmed or masked input never draw a preview', async (t) => {
  const { key, output, preview } = await shell(t);
  key('a');
  await output('a', 5);
  key('b');
  assert.equal(preview(), undefined);
  await output('b', 200);
  key('c');
  assert.equal(preview().text, 'c');
  key('\r');
  assert.equal(preview(), undefined);
  await output('c\r\nPassword: ');
  key('*');
  await output('*');
  key('a');
  key('b');
  assert.equal(preview(), undefined);
  await output('**');
  key('c');
  assert.equal(preview(), undefined);
});

test('neither a suggestion nor a disabled line editor confirms echo', async (t) => {
  const { key, output, preview } = await shell(t);
  await output('go\b\b');
  key('g');
  await output('\x1b[C');
  key('o');
  assert.equal(preview(), undefined);
  await output('\r\n' + prompt);
  key('x');
  await output('x');
  key('y');
  assert.equal(preview().text, 'y');
  await output('\x1b[?2004l');
  assert.equal(preview(), undefined);
  key('a');
  await output('a');
  key('b');
  assert.equal(preview(), undefined);
});

test('inserting before existing text does not preview an overwrite', async (t) => {
  const { key, output, preview } = await shell(t);
  await output('world\x1b[5D');
  key('a');
  await output('aworld\x1b[5D');
  key('b');
  assert.equal(preview(), undefined);
});

test('typing more does not extend a stalled preview', async (t) => {
  const { key, output, preview, wait } = await shell(t);
  t.mock.timers.enable({ apis: ['setTimeout'] });
  key('a');
  await output('a');
  key('b');
  assert.equal(preview().text, 'b');
  wait(1000);
  key('c');
  t.mock.timers.tick(250);
  assert.equal(preview(), undefined);
});

test('paste, alternate screen and leaving the line discard predictions', async (t) => {
  const { key, output, preview } = await shell(t);
  key('d');
  await output('d');
  key('e');
  assert.equal(preview().text, 'e');
  key('\x1b[200~paste\x1b[201~');
  assert.equal(preview(), undefined);
  await output('\r\n' + prompt);
  key('x');
  await output('x');
  key('y');
  assert.equal(preview().text, 'y');
  await output('\r\n');
  assert.equal(preview(), undefined);
  await output('\x1b[?1049h');
  key('a');
  await output('a');
  key('b');
  assert.equal(preview(), undefined);
});
