import type { IrohClient, LocalSocket } from '#albedo-iroh-web';

// Only encrypted iroh packets cross this socket. The listener on the port
// need not be trusted: iroh checks the saved endpoint before calling sign.
export function connectLocal(
  link: LocalSocket,
  ...credentials: Parameters<LocalSocket['connect']>
): Promise<IrohClient> {
  return new Promise((resolve, reject) => {
    const socket = new WebSocket('ws://127.0.0.1:4319/iroh');
    socket.binaryType = 'arraybuffer';
    let stopped = false;
    let client: IrohClient | undefined;
    // Permission prompts, an unrelated listener and a silent peer must not
    // hold up relay fallback. Never replay an API request across transports.
    const timer = setTimeout(stop, 750);
    function stop() {
      if (stopped) return;
      stopped = true;
      clearTimeout(timer);
      link.close();
      socket.close();
      if (client) client.close();
      else reject(new Error('Loopback unavailable'));
    }
    socket.onerror = socket.onclose = stop;
    socket.onmessage = ({ data }) => {
      if (stopped) return;
      if (!(data instanceof ArrayBuffer)) return stop();
      link.receive(new Uint8Array(data));
    };
    async function forward() {
      while (!stopped) {
        const packet = await link.next();
        if (stopped || !packet) return;
        if (socket.bufferedAmount < 1024 * 1024) socket.send(packet);
      }
    }
    socket.onopen = () => {
      if (stopped) return;
      void forward().catch(stop);
      void link.connect(...credentials).then(
        (peer) => {
          if (stopped) return peer.close();
          clearTimeout(timer);
          client = peer;
          void peer.closed().then(stop);
          resolve(peer);
        },
        (error: unknown) => {
          reject(error);
          stop();
        },
      );
    };
  });
}
