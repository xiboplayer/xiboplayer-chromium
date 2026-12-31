# Changelog

## 0.7.26 (2026-12-31)

- @xiboplayer/* 0.7.26
- fix: show a layout that changed in the CMS under the same number, without a restart
- feat: obey the display setting "Expire Modified Layouts"

## 0.7.25 (2026-12-30)

- @xiboplayer/* 0.7.25
- fix: restart after updates on Rocky, page watch behind the proxy, document Debian
- feat: the local server trusts the certificates of the system
- fix!: honour relaxSslCerts in the server and check certificates by default
- feat(server): warn when TLS certificate checks are off
- fix(configs): check the instance name in clean.sh
- fix(launcher): use the last good copy of a damaged config.json
- fix(launcher): keep the display identity with an empty config.json on Debian 12
- fix(server): recognise page loads behind the service worker
- fix(server): fail when the port is taken
- fix(launcher): keep the display identity when config.json is damaged
- fix(launcher): stop writing Chromium's verbose log to the journal
- fix(launcher): find a browser whose path has capital letters
- fix(launcher): use a kernel lock instead of a PID file
- fix(launcher): keep the screen on under Plasma 6 and other desktops
- fix(packaging): restart the running player after an upgrade
- fix(launcher): let the command line win over the instance config
- fix: keep credentials private in config.json and the launcher log
- fix(launcher): make the browser permissions take effect
- fix(configs): keep the Chromium display authorised in clean.sh
- fix(launcher): wait for our own server, not for any answer on the port
- fix(service): keep retrying after repeated failures
- feat(server): restart the player when the page stops responding
- fix(launcher): restart when the local server dies
- fix(launcher): stop cleanly on SIGTERM

## Unreleased

### Breaking

- **Certificates are now checked by default.** `"relaxSslCerts": false` had no effect on the connection to the CMS, and leaving the key out relaxed the browser too. Before upgrading a player whose CMS has a self-signed certificate, set `"relaxSslCerts": true` or install the CA — see "TLS Certificates" in CONFIG.md.

## 0.7.12 (2026-04-02)

### Build

- **Upgraded vite 8 and @types/node 25**.

### Bug Fixes

- **CI default-version synced** — Matched to 0.7.11.

### Testing

- **9 bats tests** — `cfg_read` JSON extraction, `load_config` full config, CLI argument parsing (`--port`, `--instance`, `--no-kiosk`).
- First test suite for this repo.

### Infrastructure

- **Dependabot** added for npm + GitHub Actions.
- **Dependencies updated** — pnpm update for server packages.

## 0.7.11 (2026-03-31)

- chore: bump version to 0.7.11
- feat: optional XIBOPLAYER_DEBUG_PORT for CDP monitoring (FPS, memory)
