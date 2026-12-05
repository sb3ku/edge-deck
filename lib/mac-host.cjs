'use strict';
// The macOS counterpart of lib/runtime.cjs, lib/browser-window.cjs, lib/tray.cjs
// and lib/windows-integration.cjs. On a Mac the service runs inside Edge Deck.app
// (mac/), which owns the dashboard window, the menu bar icon and the native
// services. They talk over this process's stdin/stdout, one JSON object per line:
//   service -> app: { id?, op, ...arguments }   (an id asks for an answer)
//   app -> service: { id, ok, data | error }    or { event, ... }
// stdout carries only this channel: console output goes to stderr.
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const crypto = require('node:crypto');
const { execFile } = require('node:child_process');
const { createInterface } = require('node:readline');

for (const name of ['log', 'info', 'debug']) console[name] = (...args) => console.error(...args);

const pending = new Map();
const listeners = new Map();
let sequence = 0;
let channelOpen = true;
const send = message => { if (channelOpen) { try { process.stdout.write(`${JSON.stringify(message)}\n`); } catch { channelOpen = false; } } };
// The app went away mid-write: quit quietly rather than crash on EPIPE.
process.stdout.on('error', () => { channelOpen = false; emitAppEvent('quit'); });
const lines = createInterface({ input: process.stdin });
lines.on('line', line => {
  let message; try { message = JSON.parse(line); } catch { return; }
  if (message && typeof message.event === 'string') { for (const handler of listeners.get(message.event) || []) { try { handler(message); } catch (error) { console.error(error); } } return; }
  const request = pending.get(message?.id); if (!request) return;
  pending.delete(message.id); clearTimeout(request.timer);
  message.ok ? request.resolve(message.data) : request.reject(new Error(String(message.error || 'Edge Deck could not do that.').slice(0, 240)));
});
// The app closing its end means it quit: so does the service.
lines.on('close', () => { channelOpen = false; emitAppEvent('quit'); });
function request(op, args = {}, timeout = 20000) {
  return new Promise((resolve, reject) => {
    if (!channelOpen) { reject(Error('Edge Deck.app is not connected.')); return; }
    const id = ++sequence;
    const timer = timeout ? setTimeout(() => { pending.delete(id); reject(Error('Edge Deck.app did not answer in time.')); }, timeout) : null;
    pending.set(id, { resolve, reject, timer });
    send({ ...args, id, op });
  });
}
function on(event, handler) { listeners.set(event, [...(listeners.get(event) || []), handler]); }
let emitAppEvent = () => {};

// ---- Process ----------------------------------------------------------------
function createApp() {
  const paths = { appData: path.join(os.homedir(), 'Library', 'Application Support'), temp: os.tmpdir(), desktop: path.join(os.homedir(), 'Desktop') };
  const handlers = new Map(); let quitting = false;
  const emit = (event, ...args) => { for (const handler of handlers.get(event) || []) { try { handler(...args); } catch (error) { console.error(error); } } };
  const app = {
    getPath(name) { if (!paths[name]) throw new Error(`Unknown folder: ${name}`); return paths[name]; },
    setPath(name, value) { paths[name] = value; },
    setName() {},
    on(event, handler) { handlers.set(event, [...(handlers.get(event) || []), handler]); return this; },
    // Edge Deck.app is a single macOS app: a second launch reopens the first,
    // which reports it here as 'second-instance'.
    requestSingleInstanceLock() { return Promise.resolve(true); },
    // The credential key comes from the app (Keychain) before anything reads secrets.
    whenReady: () => safeKey.load(),
    quit(code = process.exitCode || 0) { if (quitting) return; quitting = true; emit('before-quit'); send({ op: 'quit' }); setTimeout(() => process.exit(code), 50).unref?.(); },
    exit(code = 0) { process.exit(code); },
  };
  emitAppEvent = word => word === 'quit' ? app.quit() : emit(word);
  on('reopen', () => emit('second-instance'));
  return app;
}

// ---- Credential encryption --------------------------------------------------
// AES-256-GCM like runtime.cjs ("v10" + nonce + ciphertext + tag); the key lives
// in the login Keychain, read once by the app at start.
const safeKey = {
  value: null, error: null,
  async load() {
    try { const key = Buffer.from(String(await request('keychain-key', {}, 0)), 'base64'); if (key.length !== 32) throw Error('Invalid credential key.'); this.value = key; }
    catch (error) { this.error = error; console.error('Credential key unavailable:', error.message); }
  },
};
function createSafeStorage() {
  const key = () => { if (!safeKey.value) throw safeKey.error || Error('macOS Keychain is unavailable.'); return safeKey.value; };
  return {
    isEncryptionAvailable: () => Boolean(safeKey.value),
    encryptString(text) {
      const nonce = crypto.randomBytes(12), cipher = crypto.createCipheriv('aes-256-gcm', key(), nonce);
      const body = Buffer.concat([cipher.update(String(text), 'utf8'), cipher.final()]);
      return Buffer.concat([Buffer.from('v10', 'latin1'), nonce, body, cipher.getAuthTag()]);
    },
    decryptString(buffer) {
      const data = Buffer.from(buffer);
      if (data.subarray(0, 3).toString('latin1') !== 'v10') throw Error('Unrecognised credential format.');
      const decipher = crypto.createDecipheriv('aes-256-gcm', key(), data.subarray(3, 15));
      decipher.setAuthTag(data.subarray(data.length - 16));
      return Buffer.concat([decipher.update(data.subarray(15, data.length - 16)), decipher.final()]).toString('utf8');
    },
  };
}

// ---- Displays ---------------------------------------------------------------
// Shaped like runtime.cjs's displays. macOS reports points, so bounds and
// nativeBounds are the same; the window is moved by display id.
function createScreen() {
  let displays = [];
  const refresh = () => request('screens').then(list => { if (Array.isArray(list) && list.length) displays = list; }).catch(() => {});
  on('screens', message => { if (Array.isArray(message.screens) && message.screens.length) displays = message.screens; });
  screenReady = refresh();
  const fallback = { id: 0, label: 'Display', scaleFactor: 1, primary: true, bounds: { x: 0, y: 0, width: 1920, height: 1080 }, workArea: { x: 0, y: 0, width: 1920, height: 1050 }, size: { width: 1920, height: 1080 } };
  return {
    getAllDisplays: () => (displays.length ? displays : [fallback]).map(display => ({ ...display })),
    getPrimaryDisplay: () => ({ ...(displays.find(display => display.primary) || displays[0] || fallback) }),
    dipToScreenRect: (_, rect) => ({ ...rect }),
  };
}
let screenReady = Promise.resolve();

// ---- Shell ------------------------------------------------------------------
const OPEN = '/usr/bin/open';
const open = args => new Promise((resolve, reject) => execFile(OPEN, args, { timeout: 15000 }, error => error ? reject(error) : resolve()));
const shell = {
  readShortcutLink() { throw Error('Shortcuts are a Windows feature.'); },
  writeShortcutLink() { return false; },
  async openExternal(target) { await open([String(target)]); },
  async openPath(target) { try { await open([String(target)]); return ''; } catch { return 'macOS could not open this app.'; } },
};
async function fileIcon(file) { try { const data = await request('file-icon', { path: String(file) }); return data ? `data:image/png;base64,${data}` : null; } catch { return null; } }
async function chooseFile(title) {
  const file = await request('choose-app', { title: String(title || '') }, 0).catch(() => null);
  return file ? { canceled: false, filePaths: [file] } : { canceled: true, filePaths: [] };
}

// ---- Dashboard window ---------------------------------------------------------
// The same methods as lib/browser-window.cjs; the app draws the window (WKWebView).
function createDashboardWindow({ url, display, onClose }) {
  let fullScreen = true;
  on('window', message => { if (typeof message.fullScreen === 'boolean') fullScreen = message.fullScreen; });
  on('window-closed', () => onClose?.());
  console.error(`Opening the dashboard on display ${display?.id ?? 'default'}.`);
  const opened = screenReady.then(() => request('window-open', { url, display: display?.id ?? null, fullScreen: true })).then(result => { fullScreen = result?.fullScreen !== false; });
  const set = async enabled => { await opened; const result = await request('window-fullscreen', { enabled }); fullScreen = result?.fullScreen === true; return fullScreen; };
  return {
    pid: null,
    ready: () => opened,
    isFullScreen: () => fullScreen,
    fullscreen: () => set(!fullScreen),
    setFullscreen(enabled) { if (typeof enabled !== 'boolean') throw new TypeError('Full screen must be true or false.'); return set(enabled); },
    // A menu bar app has no Dock icon to hide; the app keeps its window full screen itself.
    hideFromTaskbar: async () => true,
    keepFullScreen: async () => false,
    activate: async () => { await opened; return request('window-activate'); },
    async move(nextDisplay) { await opened; return request('window-move', { display: nextDisplay?.id }); },
    async inspect() { await opened; return request('window-inspect'); },
    close() { send({ op: 'window-close' }); },
  };
}

// ---- Menu bar icon ----------------------------------------------------------
// Same lines as lib/tray.cjs ('update <v>', 'current', 'notice <text>',
// 'failed <text>', 'toast <base64 JSON>'); menu choices come back as words.
const ACTIONS = new Set(['show', 'windowed', 'quit', 'update', 'check']);
function createTray({ onAction } = {}) {
  on('action', message => { if (ACTIONS.has(message.word)) { try { onAction?.(message.word); } catch {} } });
  return {
    send(line) { send({ op: 'tray', line: String(line).replace(/[\r\n]+/g, ' ').slice(0, /^toast /.test(line) ? 6006 : 260) }); },
    close() {},
  };
}

// ---- Open at login ----------------------------------------------------------
// The shape lib/windows-integration.cjs reports, from macOS login items (SMAppService).
function createMacIntegration() {
  let status = { supported: true, startupEnabled: false, startupShortcutPresent: false, startupStatus: 'unknown', message: 'Checking login items.', desktopShortcutPresent: false, desktopShortcutConflict: false, startupShortcutConflict: false, desktopShortcutPath: null, startupShortcutPath: null, platform: 'darwin' };
  function apply(value) {
    const state = String(value || 'unknown');
    const enabled = state === 'enabled';
    const message = enabled ? 'Edge Deck opens when you log in to your Mac.'
      : state === 'requiresApproval' ? 'Allow Edge Deck in System Settings → General → Login Items.'
      : state === 'unavailable' ? 'Move Edge Deck to Applications to open it at login.' : 'Edge Deck will open when you launch it.';
    status = { ...status, startupEnabled: enabled, startupShortcutPresent: enabled || state === 'requiresApproval', startupStatus: enabled ? 'enabled' : state === 'requiresApproval' ? 'blocked_by_windows' : state === 'unavailable' ? 'unavailable' : 'disabled', message };
    return { ...status };
  }
  return {
    getState: () => ({ ...status }),
    refresh: () => request('login-item').then(apply, () => ({ ...status })),
    async setStartup(enabled) { if (typeof enabled !== 'boolean') throw Error('Choose whether to open at login.'); return apply(await request('login-item', { enabled })); },
    async createDesktopShortcut() { throw Error('Keep Edge Deck in Applications or the Dock instead.'); },
  };
}

module.exports = { createApp, createScreen, createSafeStorage, shell, fileIcon, chooseFile, createDashboardWindow, createTray, createMacIntegration, request };
