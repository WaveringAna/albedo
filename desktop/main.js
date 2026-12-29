const {
  app,
  BrowserWindow,
  dialog,
  ipcMain,
  Menu,
  nativeTheme,
  net,
  protocol,
  session,
  shell,
} = require('electron');
const fs = require('node:fs');
const path = require('node:path');
const { pathToFileURL } = require('node:url');
const { installIroh } = require('./iroh');

const mac = process.platform === 'darwin';
const icon = path.join(__dirname, 'icon.png');
const titlebar = fs.readFileSync(path.join(__dirname, 'titlebar.css'), 'utf8');
app.setName('Albedo Desktop');
app.enableSandbox();
if (process.env.ALBEDO_HOME) {
  app.setPath('userData', path.resolve(process.env.ALBEDO_HOME, 'desktop'));
}

// A stable, secure origin keeps the pairing key across app upgrades without
// opening a listening socket. Node reports "null" for custom URL origins.
const site = 'albedo://desktop/';
protocol.registerSchemesAsPrivileged([
  {
    scheme: 'albedo',
    privileges: {
      standard: true,
      secure: true,
      supportFetchAPI: true,
      corsEnabled: true,
    },
  },
]);

function bundled(url) {
  return (
    url.protocol === 'albedo:' &&
    url.host === 'desktop' &&
    !url.username &&
    !url.password
  );
}

function serveClient() {
  const root = path.join(__dirname, 'web');
  // Apply the web build's static host policy, including the separate sandbox
  // for the artifact document. A more specific rule can remove a header.
  const rules = new Map();
  let rule;
  for (const line of fs
    .readFileSync(path.join(root, '_headers'), 'utf8')
    .split('\n')) {
    if (!line) continue;
    if (!line.startsWith(' ')) {
      rule = [];
      rules.set(line, rule);
    } else {
      rule.push(line.trim());
    }
  }
  protocol.handle('albedo', async (request) => {
    const url = new URL(request.url);
    const route = url.pathname;
    if (
      !bundled(url) ||
      request.method !== 'GET' ||
      !/^\/(?:artifact-frame\/|assets\/[\w.-]+|[\w-]+\.(?:png|json))?$/.test(
        route,
      )
    )
      return new Response(null, { status: 404 });
    const file = route.endsWith('/') ? route + 'index.html' : route;
    const response = await net.fetch(pathToFileURL(path.join(root, file)).href);
    const headers = new Headers(response.headers);
    for (const line of [
      ...rules.get('/*'),
      ...(rules.get(route.startsWith('/assets/') ? '/assets/*' : route) ?? []),
    ]) {
      if (line.startsWith('! ')) headers.delete(line.slice(2));
      else {
        const colon = line.indexOf(':');
        headers.set(line.slice(0, colon), line.slice(colon + 1));
      }
    }
    return new Response(response.body, { headers, status: response.status });
  });
}

let workspace;
let opening;
let origin;
let quitting = false;

/** Leaves the open gateway or pairing for the screen that offers both. */
async function showConnect() {
  for (const win of BrowserWindow.getAllWindows()) {
    if (win !== workspace) win.close();
  }
  origin = undefined;
  await workspace.loadURL(site + '?connect');
}

// A replaced gateway answers on the same port within a few seconds, and its
// page reconnects by itself.
const gatewayGrace = 10_000;
let gatewayCheck;

async function gatewayRefuses(address) {
  try {
    const response = await net.fetch(address, {
      method: 'HEAD',
      signal: AbortSignal.timeout(2000),
    });
    await response.body?.cancel();
    return false;
  } catch (error) {
    // Only a refused connection proves nothing listens. A slow gateway may
    // still hold work.
    return /ERR_CONNECTION_REFUSED/.test(String(error));
  }
}

/**
 * The page of a stopped gateway cannot reach anything again, and it offers no
 * way to another connection. Return to the connection choices unless the
 * gateway comes back.
 */
async function checkGateway(address) {
  const until = Date.now() + gatewayGrace;
  do {
    await new Promise((resolve) => setTimeout(resolve, 1000));
    if (origin !== address || !workspace) return;
    if (!(await gatewayRefuses(address))) return;
  } while (Date.now() < until);
  if (origin !== address || !workspace) return;
  const win = workspace;
  await showConnect();
  if (win.isDestroyed()) return;
  await dialog.showMessageBox(win, {
    message: 'The local gateway stopped',
    detail:
      'Start it again with albedo web and open its address, or pair with a computer.',
  });
}

function watchGateway() {
  session.defaultSession.webRequest.onErrorOccurred((details) => {
    if (
      !origin ||
      gatewayCheck ||
      details.error !== 'net::ERR_CONNECTION_REFUSED' ||
      URL.parse(details.url)?.host !== new URL(origin).host ||
      !workspacePage(workspace?.webContents.getURL())
    )
      return;
    gatewayCheck = checkGateway(origin)
      .catch(() => {})
      .finally(() => (gatewayCheck = undefined));
  });
}

function workspacePage(address) {
  const url = URL.parse(address);
  return (
    url &&
    (origin ? url.origin === origin : bundled(url)) &&
    url.pathname === '/' &&
    !url.username &&
    !url.password
  );
}

function protect(contents) {
  function keepPage(event) {
    if (event.isMainFrame && !workspacePage(event.url)) event.preventDefault();
  }
  contents.on('will-frame-navigate', keepPage);
  contents.on('will-redirect', keepPage);
  contents.setWindowOpenHandler(({ url, frameName }) => {
    const target = URL.parse(url);
    if (
      origin &&
      workspacePage(url) &&
      target.searchParams.has('pop') &&
      frameName.startsWith('albedo:')
    ) {
      return {
        action: 'allow',
        overrideBrowserWindowOptions: {
          titleBarStyle: 'default',
          frame: true,
          autoHideMenuBar: true,
          icon,
          webPreferences: {
            sandbox: true,
            contextIsolation: true,
            nodeIntegration: false,
            preload: undefined,
          },
        },
      };
    }
    if (
      target &&
      ['https:', 'http:'].includes(target.protocol) &&
      !target.username &&
      !target.password
    ) {
      void shell.openExternal(target.href).catch(() => {});
    }
    return { action: 'deny' };
  });
}

function windowSize() {
  try {
    const size = JSON.parse(
      fs.readFileSync(
        path.join(app.getPath('userData'), 'window.json'),
        'utf8',
      ),
    );
    if (
      Number.isInteger(size.width) &&
      Number.isInteger(size.height) &&
      size.width >= 400 &&
      size.height >= 320 &&
      size.width <= 16384 &&
      size.height <= 16384
    )
      return size;
  } catch {}
  return { width: 1240, height: 820 };
}

async function launch() {
  origin = undefined;
  const size = windowSize();
  const win = new BrowserWindow({
    width: size.width,
    height: size.height,
    minWidth: 400,
    minHeight: 320,
    title: 'Albedo Desktop',
    icon,
    show: false,
    autoHideMenuBar: true,
    titleBarStyle: 'hidden',
    titleBarOverlay: mac
      ? true
      : {
          color: nativeTheme.shouldUseDarkColors ? '#241c26' : '#e6dce9',
          symbolColor: nativeTheme.shouldUseDarkColors ? '#ffffff' : '#201923',
          height: 44,
        },
    ...(mac && { trafficLightPosition: { x: 14, y: 15 } }),
    backgroundColor: nativeTheme.shouldUseDarkColors ? '#241c26' : '#f6eff8',
    webPreferences: {
      sandbox: true,
      contextIsolation: true,
      nodeIntegration: false,
      preload: path.join(__dirname, 'preload.js'),
    },
  });
  workspace = win;
  win.webContents.on('dom-ready', () => {
    if (workspacePage(win.webContents.getURL()))
      void win.webContents.insertCSS(titlebar);
  });
  // The web client puts the unread count in its workspace title.
  win.on('page-title-updated', (_event, title) => {
    const unread = /^\((\d+)\) albedo$/.exec(title);
    app.setBadgeCount(unread ? Number(unread[1]) : 0);
  });
  win.on('close', () => {
    const { width, height } = win.getNormalBounds();
    try {
      fs.writeFileSync(
        path.join(app.getPath('userData'), 'window.json'),
        JSON.stringify({ width, height, maximized: win.isMaximized() }),
      );
    } catch {}
  });
  win.on('closed', () => {
    workspace = undefined;
    app.setBadgeCount(0);
  });
  win.once('ready-to-show', () => {
    if (size.maximized === true) win.maximize();
    win.show();
  });
  try {
    await win.loadURL(site);
  } catch (error) {
    if (win.isDestroyed()) return;
    win.destroy();
    throw error;
  }
}

function showWorkspace() {
  if (workspace) {
    if (workspace.isMinimized()) workspace.restore();
    workspace.show();
    workspace.focus();
    return opening;
  }
  if (!opening)
    opening = launch()
      .catch(async () => {
        if (quitting) return;
        const { response } = await dialog.showMessageBox({
          type: 'error',
          message: 'Albedo could not open the workspace',
          detail: 'Check the Albedo Desktop installation and try again.',
          buttons: ['Try Again', 'Quit'],
          cancelId: 1,
        });
        if (response === 0) setImmediate(showWorkspace);
        else app.quit();
      })
      .finally(() => {
        opening = undefined;
      });
  return opening;
}

if (!app.requestSingleInstanceLock()) app.quit();
else {
  app.on('before-quit', () => {
    quitting = true;
  });
  app.on('second-instance', () => {
    if (app.isReady()) showWorkspace();
  });
  app.on('activate', () => {
    if (app.isReady()) showWorkspace();
  });
  app.on('web-contents-created', (_event, contents) => protect(contents));
  app.on('window-all-closed', () => {
    if (!mac && !opening) app.quit();
  });
  app.whenReady().then(() => {
    serveClient();
    watchGateway();
    const permissions = new Set([
      'notifications',
      'clipboard-sanitized-write',
      'fullscreen',
    ]);
    session.defaultSession.setPermissionCheckHandler(
      (contents, permission, requester, details) => {
        if (!workspacePage(requester)) return false;
        // Chromium also checks notifications without a document, by origin.
        if (!contents) return permission === 'notifications';
        return Boolean(
          workspacePage(contents.getURL()) &&
          details.isMainFrame &&
          permissions.has(permission),
        );
      },
    );
    session.defaultSession.setPermissionRequestHandler(
      async (contents, permission, answer, details) => {
        const trusted =
          contents &&
          workspacePage(contents.getURL()) &&
          details.isMainFrame &&
          workspacePage(details.requestingUrl);
        if (
          trusted &&
          permission === 'clipboard-read' &&
          contents.isFocused()
        ) {
          const parent = BrowserWindow.fromWebContents(contents);
          const choice = await dialog.showMessageBox(parent, {
            message: 'Allow Albedo to paste from the clipboard?',
            buttons: ['Cancel', 'Paste'],
            defaultId: 1,
            cancelId: 0,
          });
          return answer(
            choice.response === 1 &&
              !contents.isDestroyed() &&
              workspacePage(contents.getURL()),
          );
        }
        answer(Boolean(trusted && permissions.has(permission)));
      },
    );
    function fromWorkspace(event) {
      return (
        workspace &&
        event.sender === workspace.webContents &&
        event.senderFrame === event.sender.mainFrame &&
        workspacePage(event.senderFrame.url)
      );
    }
    installIroh(ipcMain, (event) => !origin && fromWorkspace(event));
    ipcMain.on('open-local', async (event, address) => {
      if (origin || !fromWorkspace(event) || typeof address !== 'string')
        return;
      const url = URL.parse(address);
      const win = workspace;
      if (
        !url ||
        url.protocol !== 'http:' ||
        !['127.0.0.1', 'localhost', '[::1]'].includes(url.hostname) ||
        url.username ||
        url.password ||
        url.pathname !== '/' ||
        url.hash ||
        (url.search && !/^\?key=[0-9a-f]{48}$/.test(url.search))
      ) {
        return dialog.showMessageBox(win, {
          message: 'Enter a local Albedo web address',
          detail:
            'Use the loopback URL from albedo web. For a remote computer, paste its invitation link instead.',
        });
      }
      origin = url.origin;
      try {
        // Exchange a pasted sign-in link for the gateway cookie without
        // putting the key in navigation history or failed-load diagnostics.
        if (url.search) {
          const response = await net.fetch(url.href, {
            signal: AbortSignal.timeout(5000),
          });
          await response.body?.cancel();
          if (!response.ok) throw new Error('Sign-in failed');
          if (win.isDestroyed() || origin !== url.origin) return;
        }
        await win.loadURL(url.origin);
      } catch {
        if (win.isDestroyed() || origin !== url.origin) return;
        origin = undefined;
        await win.loadURL(site + '?connect');
        await dialog.showMessageBox(win, {
          message: 'Could not open the local gateway',
          detail:
            'Check that albedo web is running. If it requires sign-in, paste its full local sign-in link.',
        });
      }
    });
    ipcMain.on('appearance', (event, color, symbolColor) => {
      if (
        mac ||
        !fromWorkspace(event) ||
        ![color, symbolColor].every(
          (value) => typeof value === 'string' && /^#[0-9a-f]{6}$/i.test(value),
        )
      )
        return;
      workspace.setTitleBarOverlay({ color, symbolColor });
    });
    const settings = {
      label: 'Settings…',
      accelerator: 'CmdOrCtrl+,',
      async click() {
        await showWorkspace();
        workspace?.webContents.send('open-settings');
      },
    };
    Menu.setApplicationMenu(
      Menu.buildFromTemplate([
        ...(mac
          ? [
              {
                label: app.name,
                submenu: [
                  { role: 'about' },
                  { type: 'separator' },
                  settings,
                  { type: 'separator' },
                  { role: 'services' },
                  { type: 'separator' },
                  { role: 'hide' },
                  { role: 'hideOthers' },
                  { role: 'unhide' },
                  { type: 'separator' },
                  { role: 'quit' },
                ],
              },
            ]
          : []),
        {
          label: 'File',
          submenu: [
            {
              label: 'Connect…',
              accelerator: 'CmdOrCtrl+L',
              async click() {
                await showWorkspace();
                if (workspace) await showConnect();
              },
            },
            ...(mac ? [] : [settings]),
            { role: 'close' },
            ...(mac ? [] : [{ role: 'quit' }]),
          ],
        },
        { role: 'editMenu' },
        {
          label: 'View',
          submenu: [
            { role: 'reload' },
            { type: 'separator' },
            { role: 'resetZoom' },
            { role: 'zoomIn' },
            { role: 'zoomOut' },
            { type: 'separator' },
            { role: 'togglefullscreen' },
          ],
        },
        { role: 'windowMenu' },
      ]),
    );
    showWorkspace();
  });
}
