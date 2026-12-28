/** Distance from the bottom (px) within which scrolling down re-pins. */
export const PIN_THRESHOLD = 40;

/** Subpixel and zoom tolerance (px) for recognizing the bottom edge and upward motion. */
export const SCROLL_TOLERANCE = 2;

export interface ScrollSample {
  readonly scrollTop: number;
  readonly scrollHeight: number;
  readonly clientHeight: number;
}

export interface ScrollDecision {
  readonly automatic: boolean;
  readonly pinned: boolean;
  readonly snapToBottom: boolean;
  readonly farFromBottom: boolean;
}

function bottomGap(sample: ScrollSample): { maxScroll: number; gap: number } {
  const maxScroll = Math.max(0, sample.scrollHeight - sample.clientHeight);
  return { maxScroll, gap: Math.max(0, maxScroll - sample.scrollTop) };
}

/**
 * Tracks whether a chat scroller follows the end of the thread.
 *
 * Only the reader moving upward away from the bottom unpins: small precision
 * trackpad steps accumulate against `pinnedTop` instead of ratcheting it down,
 * while a composer or queue growing beneath a pinned thread widens the gap
 * without lowering `scrollTop` and stays pinned.
 */
export class ScrollPin {
  pinned = true;
  autoScrollTop: number | null = null;
  pinnedTop = 0;
  lastTop = 0;

  isFar(sample: ScrollSample): boolean {
    return bottomGap(sample).gap >= PIN_THRESHOLD;
  }

  /** True when `scrollTop` has moved above the last pinned position and left the bottom edge. */
  scrolledUp(sample: ScrollSample): boolean {
    const { gap } = bottomGap(sample);
    return (
      sample.scrollTop < this.pinnedTop - SCROLL_TOLERANCE &&
      gap > SCROLL_TOLERANCE
    );
  }

  /** Records a programmatic `scrollTop` write so its echoed `scroll` event is ignored. */
  noteWrite(before: number, after: number): void {
    if (after !== before) this.autoScrollTop = after;
    this.lastTop = after;
    if (this.pinned) this.pinnedTop = after;
  }

  /**
   * Keeps a pinned chat following when a layout clamp lowered `scrollTop`
   * during an update. A reader already scrolled up before it stays unpinned.
   */
  layoutClamp(before: ScrollSample, after: ScrollSample): boolean {
    if (!this.pinned || this.scrolledUp(before)) return false;
    if (after.scrollTop >= before.scrollTop - SCROLL_TOLERANCE) return false;
    const { maxScroll } = bottomGap(after);
    this.pinnedTop = Math.min(after.scrollTop, maxScroll);
    this.lastTop = after.scrollTop;
    return true;
  }

  /** Programmatically pins the chat (e.g. after sending a message or clicking latest). */
  pin(scrollTop: number): void {
    this.pinned = true;
    this.pinnedTop = scrollTop;
    this.lastTop = scrollTop;
  }

  /** Programmatically unpins the chat (e.g. while jumping to an earlier row). */
  unpin(): void {
    this.pinned = false;
  }

  /** Updates pinned state after restoring or settling onto a target row. */
  settle(sample: ScrollSample): boolean {
    const { maxScroll, gap } = bottomGap(sample);
    this.pinned = gap < PIN_THRESHOLD;
    this.lastTop = sample.scrollTop;
    if (this.pinned) this.pinnedTop = Math.min(sample.scrollTop, maxScroll);
    return this.pinned;
  }

  /** Processes a browser `scroll` event and decides whether the thread stays pinned. */
  onScroll(sample: ScrollSample): ScrollDecision {
    const at = sample.scrollTop;
    const { maxScroll, gap } = bottomGap(sample);
    const automatic =
      this.autoScrollTop !== null && Math.abs(at - this.autoScrollTop) < 1;
    this.autoScrollTop = null;
    const prevTop = this.lastTop;
    this.lastTop = at;
    if (automatic) {
      if (this.pinned) {
        this.pinnedTop = Math.min(Math.max(this.pinnedTop, at), maxScroll);
      }
      return {
        automatic: true,
        pinned: this.pinned,
        snapToBottom: false,
        farFromBottom: gap >= PIN_THRESHOLD,
      };
    }

    if (this.pinned) {
      if (this.scrolledUp(sample)) {
        this.pinned = false;
      } else {
        this.pinnedTop = Math.min(Math.max(this.pinnedTop, at), maxScroll);
      }
    } else {
      const movedDown = at > prevTop + 1;
      if (gap <= SCROLL_TOLERANCE || (movedDown && gap < PIN_THRESHOLD)) {
        this.pinned = true;
        this.pinnedTop = Math.min(at, maxScroll);
      }
    }

    return {
      automatic: false,
      pinned: this.pinned,
      snapToBottom: this.pinned && gap >= PIN_THRESHOLD,
      farFromBottom: gap >= PIN_THRESHOLD,
    };
  }
}
