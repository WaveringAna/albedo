import type { Terminal } from '@xterm/xterm';

const MAX_PENDING = 64;
const RESPONSE_TIMEOUT = 1200;
const IDLE_TIMEOUT = 5000;

interface Step {
  text: string;
  sent: number;
}

interface Line {
  row: number;
  start: number;
  confirmed: string;
  pending: Step[];
}

/** A temporary cover for the cells that differ from xterm's buffer. */
interface Preview {
  column: number;
  row: number;
  text: string;
  width: number;
}

// Measure the path through the shell, including an ssh nested in a local PTY.
// The first character of each run always waits for a real, unmasked echo.
export class TerminalEcho {
  #line?: Line;
  #delay?: number;
  #slow = false;
  #timer?: ReturnType<typeof setTimeout>;
  #expires = 0;
  #terminal: Terminal;
  #paint: (preview?: Preview) => void;

  constructor(terminal: Terminal, paint: (preview?: Preview) => void) {
    this.#terminal = terminal;
    this.#paint = paint;
    terminal.onWriteParsed(() => this.#reconcile());
    terminal.onLineFeed(this.reset);
    terminal.onResize(this.reset);
    terminal.onScroll(this.reset);
    terminal.onSelectionChange(this.reset);
  }

  reset = () => {
    if (!this.#line) return;
    this.#line = undefined;
    clearTimeout(this.#timer);
    this.#paint();
  };

  #screen() {
    const { buffer, modes } = this.#terminal;
    const screen = buffer.active;
    if (
      screen.type !== 'normal' ||
      screen.viewportY !== screen.baseY ||
      !modes.bracketedPasteMode ||
      modes.mouseTrackingMode !== 'none'
    )
      return;
    return screen;
  }

  input(key: string) {
    if (this.#line && performance.now() >= this.#expires) this.reset();
    const erase = key === '\x7f' || key === '\b';
    if (!erase && !/^[ -~]$/.test(key)) return this.reset();
    const screen = this.#screen();
    if (!screen) return this.reset();
    const row = screen.baseY + screen.cursorY;
    if (!this.#line) {
      // In the middle of a line only the shell knows which cells to shift.
      const cell = screen.getLine(row)?.getCell(screen.cursorX);
      if (erase || key === '*' || key === ' ' || !cell || cell.getChars())
        return;
      this.#line = { row, start: screen.cursorX, confirmed: '', pending: [] };
    }
    const { start, confirmed, pending } = this.#line;
    const before = pending.at(-1)?.text ?? confirmed;
    if (
      row !== this.#line.row ||
      pending.length >= MAX_PENDING ||
      (erase ? !before : start + before.length >= this.#terminal.cols - 1)
    ) {
      return this.reset();
    }
    const text = erase ? before.slice(0, -1) : before + key;
    pending.push({ text, sent: performance.now() });
    this.#update(this.#line);
  }

  #reconcile() {
    if (!this.#line) return;
    if (performance.now() >= this.#expires) return this.reset();
    const { row, start, confirmed, pending } = this.#line;
    const screen = this.#screen();
    if (
      !screen ||
      screen.baseY + screen.cursorY !== row ||
      screen.cursorX < start
    ) {
      return this.reset();
    }
    const text = screen
      .getLine(row)
      ?.translateToString(false, start, screen.cursorX);
    if (text === confirmed) return;
    // A single parse can contain several echoes, or a whole prompt redraw.
    const index = pending.findIndex((step) => step.text === text);
    if (index < 0 || !text || (!confirmed && /^[* ]+$/.test(text)))
      return this.reset();
    const elapsed = performance.now() - pending[index].sent;
    this.#delay =
      this.#delay === undefined ? elapsed : (3 * this.#delay + elapsed) / 4;
    this.#slow = this.#delay > (this.#slow ? 20 : 30);
    this.#line.confirmed = text;
    pending.splice(0, index + 1);
    this.#update(this.#line);
  }

  #update({ start, confirmed, pending }: Line) {
    clearTimeout(this.#timer);
    // Never let more typing extend the lifetime of an unanswered prediction.
    const now = performance.now();
    this.#expires = pending.length
      ? pending[0].sent + RESPONSE_TIMEOUT
      : now + IDLE_TIMEOUT;
    this.#timer = setTimeout(this.reset, this.#expires - now);
    const next = pending.at(-1)?.text;
    if (!this.#slow || !confirmed || next === undefined || next === confirmed) {
      return this.#paint();
    }
    let same = 0;
    while (same < confirmed.length && confirmed[same] === next[same]) same++;
    this.#paint({
      column: start + same,
      row: this.#terminal.buffer.active.cursorY,
      text: next.slice(same),
      width: Math.max(confirmed.length, next.length) - same,
    });
  }
}
