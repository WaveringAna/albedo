// Two pages with one board open. Whatever one opens, moves or closes, the other
// keeps, and neither loses a window of its own to the other's save.
import assert from 'node:assert/strict';
import test from 'node:test';
import { hear, kept, mockTimers, pages } from './pages-fixture.mjs';

let made = 0;
function sameBoard(t, tiled = false) {
  mockTimers(t);
  const id = `shared-${++made}`;
  const settle = () => {
    let rounds = 0;
    do {
      for (const page of pages) page.do(() => page.flush());
      t.mock.timers.tick(300);
      assert.ok(++rounds < 10, 'the pages never stop saving');
    } while (hear());
    return rounds;
  };
  const boards = [];
  // The second page opens the board once the first has saved it.
  for (const page of pages) {
    boards.push(page.do(() => new page.Board(id)));
    if (tiled && boards.length === 1) page.do(() => boards[0].startTiled());
    settle();
  }
  const [one, two] = boards;
  const on = (at, work) =>
    pages[at].do(() => {
      const done = work(boards[at]);
      pages[at].flush();
      return done;
    });
  const saved = () => kept(`albedo.board.v3:${id}`);
  const windows = () => Object.keys(saved().windows).sort();
  /** Both pages and the saved record hold these windows, and each once. */
  const all = (...ids) => {
    assert.deepEqual(windows(), ids.sort());
    for (const board of boards) {
      assert.deepEqual(Object.keys(board.windows).sort(), ids);
      assert.deepEqual(placed(board.root).sort(), ids);
    }
  };
  return { one, two, on, settle, saved, all };
}
const placed = (tile) =>
  tile.kind === 'leaf'
    ? [tile.window]
    : tile.children.flatMap((child) => placed(child.tile ?? child));
const spot = (board, id) => {
  const { x, y } = board.placedOf(id);
  return { x, y };
};

for (const tiled of [false, true]) {
  const where = tiled ? 'in the tiles' : 'on a canvas';

  test(`windows opened at the same moment both stay, ${where}`, (t) => {
    const { on, settle, all } = sameBoard(t, tiled);
    on(0, (board) => board.openSession('hers'));
    on(1, (board) => board.openSession('his'));
    settle();
    all('session:hers', 'session:his');
  });

  test(`windows opened one after the other both stay, ${where}`, (t) => {
    const { on, settle, all } = sameBoard(t, tiled);
    on(0, (board) => board.openSession('hers'));
    settle();
    on(1, (board) => board.openSession('his'));
    settle();
    all('session:hers', 'session:his');
  });
}

test('a page that saved twice before the other heard keeps both windows', (t) => {
  const { on, settle, all } = sameBoard(t);
  on(0, (board) => board.openSession('one'));
  t.mock.timers.tick(300);
  on(0, (board) => board.openSession('two'));
  on(1, (board) => board.openSession('his'));
  t.mock.timers.tick(300);
  settle();
  all('session:one', 'session:two', 'session:his');
});

test('a window one page closes is gone from both, and what the other did meanwhile stays', (t) => {
  const { one, two, on, settle, all } = sameBoard(t);
  for (const id of ['closed', 'moved']) on(0, (board) => board.openSession(id));
  settle();
  on(0, (board) => board.remove('session:closed'));
  on(1, (board) => {
    board.place('session:moved', { x: 1234, y: 567 });
    board.openSession('new');
  });
  settle();
  all('session:moved', 'session:new');
  for (const board of [one, two])
    assert.deepEqual(spot(board, 'session:moved'), { x: 1234, y: 567 });
});

test('each page moves a window, and both moves stay', (t) => {
  const { one, two, on, settle } = sameBoard(t);
  for (const id of ['a', 'b']) on(0, (board) => board.openSession(id));
  settle();
  // One saves while the other's move is not saved yet.
  on(0, (board) => board.place('session:a', { x: -900, y: 0 }));
  t.mock.timers.tick(100);
  on(1, (board) => board.place('session:b', { x: 900, y: 40 }));
  t.mock.timers.tick(160);
  hear();
  settle();
  for (const board of [one, two]) {
    assert.deepEqual(spot(board, 'session:a'), { x: -900, y: 0 });
    assert.deepEqual(spot(board, 'session:b'), { x: 900, y: 40 });
  }
});

test('a note being written is not lost to the page that closes it', (t) => {
  const { on, settle, all, saved } = sameBoard(t);
  const id = on(0, (board) => board.addNote({ x: 0, y: 0 }, undefined, 'a'));
  settle();
  on(0, (board) => board.remove(id));
  on(1, (board) => board.updateNote(id, { text: 'a longer thought' }));
  settle();
  all(id);
  assert.equal(saved().windows[id].data.text, 'a longer thought');
});

test('taking in the other page leaves this one its view and its windows as they were', (t) => {
  const { one, two, on, settle } = sameBoard(t);
  on(0, (board) => board.openSession('hers'));
  settle();
  const canvas = two.root.id;
  on(1, (board) => board.moved(canvas, { x: 11, y: 22, zoom: 0.5 }));
  settle();
  const before = two.windows['session:hers'];
  on(0, (board) => board.openSession('new'));
  settle();
  // The same object, so the chat in it does not load again.
  assert.equal(two.windows['session:hers'], before);
  assert.deepEqual(two.viewOf(canvas), { x: 11, y: 22, zoom: 0.5 });
  assert.notDeepEqual(one.viewOf(canvas), two.viewOf(canvas));
});

test('a window carried over the board is not dropped by the other page saving', (t) => {
  const { on, settle, all } = sameBoard(t, true);
  for (const id of ['a', 'b']) on(0, (board) => board.openSession(id));
  settle();
  on(0, (board) => board.lift('session:a'));
  on(1, (board) => board.openSession('his'));
  settle();
  on(0, (board) => board.unlift());
  settle();
  all('session:a', 'session:b', 'session:his');
});

test('a window saved over by a page that then closes for good is written back', (t) => {
  const { one, on, settle, saved } = sameBoard(t);
  on(0, (board) => board.openSession('hers'));
  on(1, (board) => board.openSession('his'));
  t.mock.timers.tick(300);
  // The second page is shut before it hears of the first one's save.
  const [shut] = pages.splice(1, 1);
  try {
    hear();
    settle();
  } finally {
    pages.push(shut);
  }
  assert.deepEqual(Object.keys(saved().windows).sort(), [
    'session:hers',
    'session:his',
  ]);
  assert.ok(one.windows['session:his']);
});
