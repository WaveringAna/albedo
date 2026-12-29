const { spawn } = require('node:child_process');
const path = require('node:path');

const mib = 1024 * 1024;
const helper = path.join(__dirname, 'albedo-iroh');

function disconnect(port) {
  port.postMessage({ type: 'closed' });
  port.close();
}

function installIroh(ipc, allowed, launch = spawn) {
  let children = 0;
  ipc.on('iroh', (event, pairing) => {
    const [port] = event.ports;
    if (!port) return;
    if (!allowed(event) || children >= 2) return disconnect(port);
    const { host, signer } = pairing ?? {};
    if (
      typeof host !== 'string' ||
      Buffer.byteLength(host) > 4096 ||
      typeof signer !== 'string' ||
      !/^[a-f0-9]{64}$/.test(signer)
    ) {
      port.postMessage({
        type: 'error',
        name: 'IrohCredentialInvalid',
        message: 'Invalid saved pairing.',
      });
      port.close();
      return;
    }
    let child;
    try {
      child = launch(helper, ['desktop'], {
        stdio: ['pipe', 'pipe', 'ignore'],
      });
    } catch {
      return disconnect(port);
    }
    children++;
    child.once('close', () => children--);
    bridge(event.sender, port, child, host, signer);
  });
}

// The helper checks the iroh request envelope and enforces stream limits.
// Never forward a second connect or a command outside the desktop protocol.
function command({ type, id, data, text, method, path, headers, body_bytes }) {
  if (type !== 'proof' && (!Number.isSafeInteger(id) || id <= 0)) return;
  switch (type) {
    case 'proof':
    case 'body':
    case 'send': {
      if (!(data instanceof Uint8Array) || data.length > mib) return;
      const encoded = Buffer.from(
        data.buffer,
        data.byteOffset,
        data.byteLength,
      ).toString('base64');
      if (type === 'proof')
        return data.length === 64 && { type, data: encoded };
      if (type === 'body')
        return data.length > 0 && { type, id, data: encoded };
      return typeof text === 'boolean' && { type, id, data: encoded, text };
    }
    case 'request':
      if (
        typeof method !== 'string' ||
        typeof path !== 'string' ||
        !Number.isInteger(body_bytes) ||
        body_bytes < 0 ||
        body_bytes > 64 * mib ||
        !Array.isArray(headers) ||
        !headers.every(
          (pair) =>
            Array.isArray(pair) &&
            pair.length === 2 &&
            pair.every((value) => typeof value === 'string'),
        )
      )
        return;
      return { type, id, method, path, headers, body_bytes };
    case 'socket':
      return typeof path === 'string' && { type, id, path };
    case 'read':
    case 'cancel':
      return { type, id };
  }
}

function bridge(contents, port, child, host, signer) {
  const deadline = setTimeout(close, 30_000);
  let closed = false;
  function close() {
    if (closed) return;
    closed = true;
    clearTimeout(deadline);
    contents.off('did-navigate', close);
    contents.off('render-process-gone', close);
    contents.off('destroyed', close);
    // EOF lets the helper close QUIC instead of leaving the companion to time out.
    child.stdin.destroy();
    if (child.pid && child.exitCode === null && child.signalCode === null) {
      const kill = setTimeout(() => child.kill('SIGKILL'), 1500);
      child.once('close', () => clearTimeout(kill));
    }
    disconnect(port);
  }
  contents.once('did-navigate', close);
  contents.once('render-process-gone', close);
  contents.once('destroyed', close);
  port.once('close', close);
  child.once('error', close);
  child.once('close', close);
  child.stdin.on('error', close);
  child.stdout.on('error', close);

  function write(frame) {
    if (closed) return;
    const line = frame && JSON.stringify(frame);
    if (
      !line ||
      Buffer.byteLength(line) > 2 * mib ||
      child.stdin.writableLength > 32 * mib
    )
      return close();
    child.stdin.write(line + '\n');
  }
  port.on('message', ({ data }) => {
    try {
      write(command(data));
    } catch {
      close();
    }
  });
  port.start();
  write({ type: 'connect', host, signer });

  let pending = '';
  let bytes = 0;
  child.stdout.setEncoding('utf8');
  child.stdout.on('data', (chunk) => {
    if (closed) return;
    try {
      const lines = chunk.split('\n');
      for (const [i, part] of lines.entries()) {
        bytes += Buffer.byteLength(part);
        if (bytes > 2 * mib) return close();
        pending += part;
        if (i === lines.length - 1) break;
        const frame = JSON.parse(pending);
        pending = '';
        bytes = 0;
        if (frame.type === 'connected') clearTimeout(deadline);
        if (frame.type === 'sign' || frame.type === 'chunk') {
          frame.data = Uint8Array.from(Buffer.from(frame.data, 'base64'));
        }
        port.postMessage(frame);
      }
    } catch {
      close();
    }
  });
}

module.exports = { installIroh };
