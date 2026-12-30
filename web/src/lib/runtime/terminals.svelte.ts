import { apiClient, atHome } from '../api/client';
import { apiHome, sessionTarget, type ApiSocket } from '../api/transport';

// Interactive pseudo-terminal client connecting to the daemon's PTY service.

export interface TerminalReady {
  id: string;
  cwd: string;
  shell: string;
  cols: number;
  rows: number;
  state: 'running' | 'exited';
  exit_code: number | null;
}

export interface TerminalOptions {
  cwd?: string;
  sessionId?: string;
  cols?: number;
  rows?: number;
  restart?: boolean;
}

type OutputHandler = (
  data: Uint8Array | string,
  replay: boolean,
  parsed?: () => void,
) => void;

// Acknowledge a batch of live writes, not each individual keystroke.
const RECEIPT_STEP = 16 * 1024;

export class PtyClient {
  readonly id: string;
  connected = $state(false);
  ready = $state<TerminalReady | null>(null);
  error = $state<string | null>(null);
  exitCode = $state<number | null>(null);

  #ws: ApiSocket | null = null;
  #options: TerminalOptions;
  #onOutput: OutputHandler | null = null;
  #onExit: ((code: number) => void) | null = null;
  #disposed = false;
  #reconnectTimer: ReturnType<typeof setTimeout> | undefined;
  /**
   * Whether the next attach replaces the shell. One attach uses it: a later
   * automatic reconnect must reach the same shell, not start another.
   */
  #restartNext: boolean;

  constructor(id: string, options: TerminalOptions = {}) {
    this.id = id;
    this.#options = options;
    this.#restartNext = options.restart ?? false;
  }

  /** Pass `parsed` to xterm's write callback. Replay never earns credit. */
  onOutput(callback: OutputHandler) {
    this.#onOutput = callback;
  }

  onExit(callback: (code: number) => void) {
    this.#onExit = callback;
  }

  #attach() {
    const { machine, id } = sessionTarget(this.id);
    const { cwd, sessionId, cols, rows } = this.#options;
    const params = new URLSearchParams();
    if (sessionId) {
      const session = sessionTarget(sessionId);
      if (session.machine !== machine)
        throw new Error('terminal and session belong to different machines');
      params.set('session_id', session.id);
    }
    // A peer resolves its workspace by session id, never from a saved path.
    if (cwd && !machine) params.set('cwd', cwd);
    if (cols) params.set('cols', String(cols));
    if (rows) params.set('rows', String(rows));
    if (this.#restartNext) params.set('restart', 'true');
    this.#restartNext = false;

    const query = params.size ? `?${params}` : '';
    return apiHome(machine).openApiSocket(
      `/terminals/${encodeURIComponent(id)}${query}`,
    );
  }

  connect() {
    if (this.#disposed || this.#ws) return;
    clearTimeout(this.#reconnectTimer);

    try {
      const ws = this.#attach();
      this.#ws = ws;

      ws.onopen = () => {
        if (this.#ws !== ws) return;
        this.connected = true;
        this.error = null;
      };

      let replay = false;
      let flow: number | undefined;
      let received = 0;
      let scheduled = 0;
      const receipt = (id: number, bytes: number) => {
        if (this.#ws === ws && flow === id && ws.readyState === WebSocket.OPEN)
          ws.send(JSON.stringify({ type: 'parsed', flow: id, bytes }));
      };

      ws.onmessage = (event: MessageEvent) => {
        if (this.#ws !== ws) return;
        if (event.data instanceof ArrayBuffer) {
          const bytes = new Uint8Array(event.data);
          let parsed;
          if (!replay && flow !== undefined) {
            received += bytes.byteLength;
            if (received - scheduled >= RECEIPT_STEP) {
              scheduled = received;
              const id = flow;
              const through = received;
              parsed = () => receipt(id, through);
            }
          }
          this.#onOutput?.(bytes, replay, parsed);
          replay = false;
        } else if (typeof event.data === 'string') {
          try {
            const msg = JSON.parse(event.data);
            if (msg.type === 'ready') {
              this.ready = {
                id: this.id,
                cwd: msg.cwd,
                shell: msg.shell,
                cols: msg.cols,
                rows: msg.rows,
                state: msg.state,
                exit_code: msg.exit_code ?? null,
              };
              // The view can measure itself after this socket asked for a size, and
              // resize() drops what it gets before the socket opens.
              const { cols, rows } = this.#options;
              if (cols && rows && (cols !== msg.cols || rows !== msg.rows)) {
                ws.send(JSON.stringify({ type: 'resize', cols, rows }));
              }
              replay = msg.history > 0;
              received = scheduled = 0;
              flow =
                this.#onOutput &&
                Number.isSafeInteger(msg.flow) &&
                msg.state === 'running'
                  ? msg.flow
                  : undefined;
              if (flow !== undefined) receipt(flow, 0);
              if (msg.state === 'exited' && typeof msg.exit_code === 'number') {
                this.exitCode = msg.exit_code;
                this.#onExit?.(msg.exit_code);
              }
            } else if (msg.type === 'exit') {
              const code =
                typeof msg.exit_code === 'number' ? msg.exit_code : 0;
              this.exitCode = code;
              if (this.ready) this.ready.state = 'exited';
              this.#onExit?.(code);
            } else if (msg.type === 'error') {
              this.error = msg.detail || 'terminal connection failed';
            }
          } catch {
            // raw text output
            this.#onOutput?.(event.data, false);
          }
        }
      };

      ws.onerror = () => {
        if (this.#ws !== ws) return;
        this.error = 'terminal connection failed';
      };

      ws.onclose = () => {
        if (this.#ws !== ws) return;
        this.#ws = null;
        this.connected = false;
        if (!this.#disposed && this.ready?.state === 'running') {
          this.#reconnectTimer = setTimeout(() => this.connect(), 2000);
        }
      };
    } catch (err) {
      this.error = String((err as Error).message ?? err);
    }
  }

  sendInput(data: string | Uint8Array) {
    if (!this.#ws || this.#ws.readyState !== WebSocket.OPEN) return;
    if (typeof data === 'string') {
      this.#ws.send(new TextEncoder().encode(data));
    } else {
      const bytes = data as Uint8Array;
      this.#ws.send(
        bytes.buffer.slice(
          bytes.byteOffset,
          bytes.byteOffset + bytes.byteLength,
        ) as ArrayBuffer,
      );
    }
  }

  resize(cols: number, rows: number) {
    this.#options.cols = cols;
    this.#options.rows = rows;
    if (!this.#ws || this.#ws.readyState !== WebSocket.OPEN) return;
    this.#ws.send(JSON.stringify({ type: 'resize', cols, rows }));
  }

  restart(cols?: number, rows?: number) {
    if (this.#ws && this.#ws.readyState === WebSocket.OPEN) {
      this.exitCode = null;
      if (this.ready) this.ready.state = 'running';
      this.#ws.send(
        JSON.stringify({
          type: 'restart',
          cols: cols ?? this.#options.cols ?? 80,
          rows: rows ?? this.#options.rows ?? 24,
        }),
      );
    } else {
      this.#reattach(true);
    }
  }

  /** Attaches to the same shell again after a failed or dropped connection. */
  reconnect() {
    this.#reattach(false);
  }

  #reattach(restart: boolean) {
    if (this.#disposed) return;
    this.disconnect();
    this.error = null;
    this.#restartNext = restart;
    this.connect();
  }

  signal(sigName: 'SIGINT' | 'SIGTERM' | 'SIGKILL' | 'SIGHUP' | 'SIGQUIT') {
    if (!this.#ws || this.#ws.readyState !== WebSocket.OPEN) return;
    this.#ws.send(JSON.stringify({ type: 'signal', signal: sigName }));
  }

  disconnect() {
    clearTimeout(this.#reconnectTimer);
    if (this.#ws) {
      const ws = this.#ws;
      this.#ws = null;
      ws.close();
    }
    this.connected = false;
  }

  dispose() {
    this.#disposed = true;
    this.disconnect();
  }
}

export async function deleteTerminal(key: string): Promise<void> {
  const { machine, id } = sessionTarget(key);
  await apiClient
    .DELETE('/terminals/{terminal_id}', {
      ...atHome(machine),
      params: { path: { terminal_id: id } },
      parseAs: 'stream',
    })
    .then(({ data }) => data?.cancel())
    .catch(() => {});
}
