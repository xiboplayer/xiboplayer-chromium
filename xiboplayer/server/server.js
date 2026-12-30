#!/usr/bin/env node
// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (c) 2024-2026 Pau Aliagas <linuxnow@gmail.com>
/**
 * xiboplayer - Local Server for Chromium Kiosk
 *
 * Serves the bundled PWA player and proxies CMS API requests.
 * Uses @xiboplayer/proxy for all proxy routes and static serving.
 *
 * Installed by xiboplayer-chromium RPM/DEB at /usr/libexec/xiboplayer-chromium/server/
 *
 * Usage:
 *   node server.js [--port=8766] [--pwa-path=/path/to/pwa/dist] [--ready-file=/path]
 *
 * --ready-file: written with our PID once we are listening.
 */

const fs = require('fs');
const os = require('os');
const path = require('path');

const APP_VERSION = '0.2.0';

// Parse CLI args
const args = process.argv.slice(2);
const portArg = args.find(a => a.startsWith('--port='));
const pwaArg = args.find(a => a.startsWith('--pwa-path='));
const readyArg = args.find(a => a.startsWith('--ready-file='));
const instanceArg = args.find(a => a.startsWith('--instance='));
const instanceName = instanceArg ? instanceArg.split('=')[1] : '';
const instanceDir = instanceName ? `chromium-${instanceName}` : 'chromium';
// Port priority: CLI --port > config.json serverPort > default 8766
let defaultPort = 8766;
const pwaPath = pwaArg
  ? pwaArg.split('=')[1]
  : path.join(__dirname, 'node_modules/@xiboplayer/pwa/dist');

// Read config.json (if present) for CMS config and serverPort
const configDir = process.env.XDG_CONFIG_HOME || path.join(os.homedir(), '.config');
const configPath = path.join(configDir, 'xiboplayer', instanceDir, 'config.json');
let rawConfig;
try {
  rawConfig = JSON.parse(fs.readFileSync(configPath, 'utf8'));
  if (rawConfig.serverPort) defaultPort = rawConfig.serverPort;
  if (rawConfig.cmsUrl) {
    console.log(`[Server] CMS config loaded from ${configPath}: ${rawConfig.cmsUrl}`);
  }
} catch (err) {
  if (err.code !== 'ENOENT') {
    console.warn(`[Server] Failed to read config: ${err.message}`);
  }
}

const serverPort = portArg ? parseInt(portArg.split('=')[1], 10) : defaultPort;

// XDG-compliant data directory for ContentStore media cache.
// Shared across all instances on the same machine — same CMS content is
// stored once, not per-instance. Safe: ContentStore uses atomic writes.
// Per-CMS isolation is handled by the {cmsId} subdirectory inside dataDir.
const dataHome = process.env.XDG_DATA_HOME || path.join(os.homedir(), '.local', 'share');
const dataDir = path.join(dataHome, 'xiboplayer', 'shared');

console.log(`[Server] PWA path: ${pwaPath}`);
console.log(`[Server] Port: ${serverPort}`);
console.log(`[Server] Data dir: ${dataDir}`);

// A crashed or hung page leaves the browser process running, so nobody else can
// notice it. The page posts /heartbeat from its main thread every 30 s; once it has
// started, a long silence ends this server and the launcher restarts the player.
// A page that never sends one (older PWA) is not watched. Timers follow the
// monotonic clock, so a clock correction or a suspend does not count as silence.
const pageTimeout = Number(process.env.XIBOPLAYER_PAGE_TIMEOUT) || 180;

function watchPage(server) {
  let timer;
  server.on('request', (req) => {
    const url = req.originalUrl ?? req.url; // Express shortens `url` while it handles a request
    // A page being loaded (the setup page, say) is watched from its own first heartbeat.
    // Tell by the URL: behind the service worker no header marks a page load.
    if (/^\/player\/(index\.html|setup\.html)?(\?|$)/.test(url)) clearTimeout(timer);
    if (req.method !== 'POST' || url !== '/heartbeat') return;
    if (req.headers.origin !== `http://localhost:${serverPort}`) return; // embedded pages do not count
    clearTimeout(timer);
    timer = setTimeout(() => {
      console.error(`[Server] No heartbeat from the page for ${pageTimeout} s, exiting`);
      process.exit(1);
    }, pageTimeout * 1000);
  });
}

// Import SDK modules (ESM) and start server
Promise.all([
  import('@xiboplayer/proxy'),
  import('@xiboplayer/utils/config'),
]).then(([{ startServer, migrateContentCache }, { extractPwaConfig, computeCmsId }]) => {
  // One-time migration: hardlink old per-instance cache to shared cache (remove after v0.7.3)
  migrateContentCache(dataHome);

  // Extract PWA config using SDK's deny-list filter (Chromium-specific extras excluded)
  const pwaConfig = rawConfig ? extractPwaConfig(rawConfig, ['browser', 'extraBrowserFlags', 'allowShellCommands']) : undefined;

  // Inject CMS ID for per-CMS cache namespacing
  if (pwaConfig && pwaConfig.cmsUrl) {
    const cmsId = computeCmsId(pwaConfig.cmsUrl);
    if (cmsId) pwaConfig.cmsId = cmsId;
  }
  const allowShellCommands = !!(rawConfig && rawConfig.allowShellCommands);
  const listenAddress = rawConfig?.listenAddress || (rawConfig?.sync?.isLead ? '0.0.0.0' : 'localhost');
  const syncSecret = rawConfig?.sync?.cmsKey || rawConfig?.cmsKey;
  const syncGroupId = rawConfig?.sync?.syncGroupId;
  const isLead = rawConfig?.sync?.isLead;
  const displayId = rawConfig?.hardwareKey;
  // The SDK relaxes certificate checking unless told otherwise, so always pass it.
  const relaxSslCerts = rawConfig?.relaxSslCerts === true;
  return startServer({ port: serverPort, listenAddress, pwaPath, appVersion: APP_VERSION, pwaConfig, configFilePath: configPath, dataDir, allowShellCommands, relaxSslCerts, syncSecret, syncGroupId, isLead, displayId });
}).then(({ server }) => {
  // Express 5 calls the listen callback after a failure too, so getting here is no proof.
  if (!server.listening) throw new Error(`cannot listen on port ${serverPort}`);
  // The SDK decides this, so report what is in force rather than what config.json says.
  if (process.env.NODE_TLS_REJECT_UNAUTHORIZED === '0') {
    const despite = rawConfig?.relaxSslCerts === false ? ' (although "relaxSslCerts" is false)' : '';
    console.warn(`[Server] WARNING: TLS certificate checks are off for the connection to the CMS${despite}`);
  }
  watchPage(server);
  if (readyArg) fs.writeFileSync(readyArg.slice('--ready-file='.length), String(process.pid));
}).catch((err) => {
  console.error('[Server] Failed to start:', err.message);
  process.exit(1);
});
