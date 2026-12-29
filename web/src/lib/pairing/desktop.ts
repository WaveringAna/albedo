import type { IrohClient } from '#albedo-iroh-web';

type Bytes = Uint8Array<ArrayBuffer>;
type Headers = [string, string][];
type Reply = { type: 'response'; id: number; status: number; headers: Headers };
type Chunk = { type: 'chunk'; id: number; data: Bytes; text?: boolean };
type Event =
  | { type: 'sign'; data: Bytes }
  | { type: 'connected' | 'closed' }
  | { type: 'error'; id?: number; name: string; message: string }
  | { type: 'upload' | 'sent' | 'end'; id: number }
  | Reply
  | Chunk;

type Open =
  | { type: 'socket'; path: string }
  | {
      type: 'request';
      method: string;
      path: string;
      headers: Headers;
      body_bytes: number;
    };
type Command =
  | { type: 'proof'; data: Bytes }
  | (Open & { id: number })
  | { type: 'read' | 'cancel'; id: number }
  | { type: 'body'; id: number; data: Uint8Array }
  | { type: 'send'; id: number; data: Uint8Array; text: boolean };

type Port = { send(frame: Command): void; close(): void };
declare global {
  interface Window {
    albedoIroh?: (
      host: string,
      signer: string,
      receive: (event: Event) => void,
    ) => Port;
  }
}

function failure(message: string, name = 'IrohTransportError') {
  return Object.assign(new Error(message), { name });
}

type Wait<T> = { resolve(value: T): void; reject(error: Error): void };

class Exchange {
  id = 0;
  head?: Wait<Reply>;
  reader?: Wait<Chunk | undefined>;
  writer?: Wait<void>;
  error?: Error;
  offset = 0;

  constructor(
    readonly client: DesktopClient,
    readonly open: Open,
    public body?: Uint8Array,
  ) {}

  response(): Promise<Reply> {
    return new Promise((resolve, reject) => {
      if (this.error) return reject(this.error);
      if (this.head || this.id)
        return reject(failure('Response already taken.'));
      this.head = { resolve, reject };
      this.client.start(this);
    });
  }

  upload() {
    if (!this.body) return;
    // Transfer only this slice across context isolation, not its backing buffer.
    const data = this.body.slice(this.offset, this.offset + 64 * 1024);
    this.offset += data.length;
    if (this.offset === this.body.length) this.body = undefined;
    this.client.port.send({ type: 'body', id: this.id, data });
  }

  read(): Promise<Chunk | undefined> {
    return new Promise((resolve, reject) => {
      if (this.error) return reject(this.error);
      if (!this.id || this.head || this.reader)
        return reject(failure('Stream is not ready for a read.'));
      this.reader = { resolve, reject };
      this.client.port.send({ type: 'read', id: this.id });
    });
  }

  send(message: string | Uint8Array): Promise<void> {
    return new Promise((resolve, reject) => {
      if (this.error) return reject(this.error);
      if (!this.id || this.head || this.writer)
        return reject(failure('Socket is not ready for a write.'));
      const data =
        typeof message === 'string'
          ? new TextEncoder().encode(message)
          : message;
      if (data.byteLength > 1024 * 1024)
        return reject(failure('Albedo socket message is too large.'));
      this.writer = { resolve, reject };
      this.client.port.send({
        type: 'send',
        id: this.id,
        text: typeof message === 'string',
        data,
      });
    });
  }

  stop(error = failure('The Albedo request was canceled.', 'AbortError')) {
    if (this.error) return;
    this.error = error;
    this.body = undefined;
    this.head?.reject(error);
    this.reader?.reject(error);
    this.writer?.reject(error);
    this.client.release(this);
  }

  cancel() {
    if (!this.error && this.id)
      this.client.port.send({ type: 'cancel', id: this.id });
    this.stop();
  }
}

// Leave room in the helper's 128 slots for sockets and retiring streams.
const requestWatermark = 96;

class DesktopClient implements IrohClient {
  #next = 0;
  #streams = new Map<number, Exchange>();
  #waiting = new Set<Exchange>();
  // A fetch caller can drop a Response without reading or canceling its body.
  #abandoned = new FinalizationRegistry<Exchange>((stream) => stream.cancel());
  #error?: Error;
  #finish!: () => void;
  #closed = new Promise<void>((resolve) => (this.#finish = resolve));

  constructor(readonly port: Port) {}

  closed() {
    return this.#closed;
  }

  close(error = failure('The Albedo connection closed.')) {
    if (this.#error) return;
    this.#error = error;
    this.port.close();
    for (const stream of this.#streams.values()) stream.stop(error);
    for (const stream of this.#waiting) stream.stop(error);
    this.#finish();
  }

  start(stream: Exchange) {
    if (this.#error) return stream.stop(this.#error);
    if (
      stream.open.type === 'request' &&
      this.#streams.size >= requestWatermark
    ) {
      this.#waiting.add(stream);
      return;
    }
    stream.id = ++this.#next;
    this.#streams.set(stream.id, stream);
    this.port.send({ ...stream.open, id: stream.id });
  }

  release(stream: Exchange) {
    this.#abandoned.unregister(stream);
    this.#waiting.delete(stream);
    this.#streams.delete(stream.id);
    if (this.#error || this.#streams.size >= requestWatermark) return;
    const next = this.#waiting.values().next().value;
    if (next) {
      this.#waiting.delete(next);
      this.start(next);
    }
  }

  request(method: string, path: string, headers: string, body: Uint8Array) {
    if (method.length + path.length + headers.length > 32 * 1024)
      throw failure('Request headers exceed the transport limit.');
    if (body.length > 64 * 1024 * 1024)
      throw failure(
        'Request body exceeds the transport limit.',
        'IrohRequestTooLarge',
      );
    const stream = new Exchange(
      this,
      {
        type: 'request',
        method,
        path,
        headers: JSON.parse(headers),
        body_bytes: body.length,
      },
      body,
    );
    const request = {
      response: async () => {
        const { status, headers } = await stream.response();
        return JSON.stringify({ status, headers });
      },
      read: async () => (await stream.read())?.data,
      cancel: () => stream.cancel(),
    };
    this.#abandoned.register(request, stream, stream);
    return request;
  }

  socket(path: string) {
    if (path.length > 32 * 1024)
      throw failure('Socket path exceeds the transport limit.');
    const stream = new Exchange(this, { type: 'socket', path });
    return {
      ready: async () => {
        if ((await stream.response()).status !== 101) {
          stream.cancel();
          throw failure('The Albedo socket was refused.');
        }
      },
      read: async () => {
        const chunk = await stream.read();
        return chunk?.text
          ? new TextDecoder('utf-8', { ignoreBOM: true }).decode(chunk.data)
          : chunk?.data;
      },
      send: (data: string | Uint8Array) => stream.send(data),
      close: () => stream.cancel(),
    };
  }

  receive(event: Event) {
    const stream =
      'id' in event && event.id !== undefined && this.#streams.get(event.id);
    if (!stream) return;
    switch (event.type) {
      case 'upload':
        stream.upload();
        break;
      case 'response':
        stream.body = undefined;
        stream.head?.resolve(event);
        stream.head = undefined;
        break;
      case 'chunk':
        stream.reader?.resolve(event);
        stream.reader = undefined;
        break;
      case 'sent':
        stream.writer?.resolve();
        stream.writer = undefined;
        break;
      case 'end':
        stream.reader?.resolve(undefined);
        stream.reader = undefined;
        stream.stop();
        break;
      case 'error':
        stream.stop(failure(event.message, event.name));
        break;
    }
  }
}

/** Uses the isolated desktop preload only on the bundled workspace page. */
export function desktopConnect(
  host: string,
  id: string,
  sign: (message: Bytes) => Promise<Bytes>,
): Promise<IrohClient> | undefined {
  const open = typeof window !== 'undefined' && window.albedoIroh;
  if (
    !open ||
    location.protocol !== 'albedo:' ||
    location.host !== 'desktop' ||
    location.pathname !== '/'
  )
    return;
  return new Promise((resolve, reject) => {
    let signed = false;
    const client = new DesktopClient(open(host, id, receive));
    function stop(error: Error) {
      client.close(error);
      reject(error);
    }
    function receive(event: Event) {
      if (event.type === 'closed')
        return stop(failure('The Albedo connection closed.'));
      if (event.type === 'error' && event.id === undefined)
        return stop(failure(event.message, event.name));
      if (event.type === 'sign') {
        if (signed || event.data.length > 512)
          return stop(failure('Invalid pairing challenge.'));
        signed = true;
        void sign(event.data)
          .then((data) => client.port.send({ type: 'proof', data }))
          .catch(() =>
            stop(failure('Invalid saved pairing.', 'IrohCredentialInvalid')),
          );
      } else if (event.type === 'connected') resolve(client);
      else client.receive(event);
    }
  });
}
