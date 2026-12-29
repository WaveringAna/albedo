// Runs in the isolated world of the workspace window. No Electron API is
// exported into the page or its artifact frames.
const { contextBridge, ipcRenderer } = require('electron');

window.addEventListener('DOMContentLoaded', () => {
  const root = document.documentElement;
  root.dataset.desktop = process.platform;
  if (process.platform === 'linux') {
    // CSS mixes the user's palette in OKLab. Sample the title strip in sRGB
    // for Electron, which accepts hex colours. Send both halves of the pair
    // together so the caption stays legible during a theme switch.
    const context = new OffscreenCanvas(1, 1).getContext('2d', {
      willReadFrequently: true,
    });
    const edge = document.querySelector('.top-edge');
    if (edge && context) {
      function appearance() {
        context.fillStyle = getComputedStyle(edge).backgroundColor;
        context.fillRect(0, 0, 1, 1);
        const rgb = context.getImageData(0, 0, 1, 1).data.slice(0, 3);
        const color =
          '#' +
          Array.from(rgb, (n) => n.toString(16).padStart(2, '0')).join('');
        const linear = Array.from(rgb, (byte) => {
          const channel = byte / 255;
          return channel <= 0.04045
            ? channel / 12.92
            : ((channel + 0.055) / 1.055) ** 2.4;
        });
        const light =
          linear[0] * 0.2126 + linear[1] * 0.7152 + linear[2] * 0.0722 > 0.179;
        ipcRenderer.send('appearance', color, light ? '#000000' : '#ffffff');
      }
      new MutationObserver(appearance).observe(root, {
        attributes: true,
        attributeFilter: ['data-theme', 'style'],
      });
      matchMedia('(max-width: 760px)').addEventListener('change', appearance);
      appearance();
    }
  }
  ipcRenderer.on('open-settings', () =>
    document.querySelector('[data-settings-toggle]')?.click(),
  );
});

if (
  process.isMainFrame &&
  location.protocol === 'albedo:' &&
  location.host === 'desktop' &&
  location.pathname === '/'
) {
  contextBridge.exposeInMainWorld('albedoIroh', (host, signer, receive) => {
    const { port1, port2 } = new MessageChannel();
    port1.onmessage = ({ data }) => receive(data);
    ipcRenderer.postMessage('iroh', { host, signer }, [port2]);
    return {
      send: (frame) => port1.postMessage(frame),
      close: () => port1.close(),
    };
  });

  document.addEventListener('submit', (event) => {
    if (event.isTrusted && event.target.matches('form[data-local-gateway]')) {
      event.preventDefault();
      ipcRenderer.send('open-local', new FormData(event.target).get('address'));
    }
  });
}
