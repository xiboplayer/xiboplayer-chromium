# Runs the shipped launch-kiosk.sh and server.js against a fake browser and a
# stub of the SDK proxy. Everything lives in a temporary directory: no CMS, no
# real browser, no desktop settings touched.

REPO="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
LAUNCHER="$REPO/xiboplayer/launch-kiosk.sh"

harness_setup() {
    W="$(mktemp -d "${BATS_TMPDIR:-/tmp}/xiboplayer-launcher.XXXXXX")"
    export W
    export HOME="$W/home" XDG_CONFIG_HOME="$W/cfg" XDG_DATA_HOME="$W/data" XDG_RUNTIME_DIR="$W/run"
    export DISPLAY=:99
    unset WAYLAND_DISPLAY DBUS_SESSION_BUS_ADDRESS XIBO_GPU LOG_LEVEL XIBOPLAYER_DEBUG_PORT NODE_TLS_REJECT_UNAUTHORIZED
    mkdir -p "$HOME" "$W/bin" "$W/run" "$W/pwa" "$W/srv/node_modules/@xiboplayer/proxy" "$W/srv/node_modules/@xiboplayer/utils"

    # Desktop tools only record that they were called.
    local tool
    for tool in gsettings xset kwriteconfig5 kwriteconfig6 unclutter systemd-inhibit; do
        printf '#!/bin/sh\necho "%s $*" >> "$W/tools.log"\n' "$tool" > "$W/bin/$tool"
    done
    cat > "$W/bin/fakebrowser" <<'SH'
#!/usr/bin/env bash
trap 'echo TERM >> "$W/browser.log"; sleep 1; echo closed >> "$W/browser.log"; exit 0' TERM
printf '%s\n' "$@" > "$W/browser.args"
echo $$ > "$W/browser.pid"
while :; do sleep 0.1; done
SH
    chmod +x "$W"/bin/*
    export PATH="$W/bin:$PATH"

    cp "$REPO"/xiboplayer/server/*.js "$W/srv/"
    echo '{"name":"@xiboplayer/proxy","type":"module","exports":"./index.js"}' > "$W/srv/node_modules/@xiboplayer/proxy/package.json"
    cat > "$W/srv/node_modules/@xiboplayer/proxy/index.js" <<'JS'
import fs from 'node:fs';
import http from 'node:http';
export function migrateContentCache() {}
export function startServer(opts) {
  if (opts.relaxSslCerts ?? true) process.env.NODE_TLS_REJECT_UNAUTHORIZED = '0'; // as SDK 0.7.23
  fs.writeFileSync(`${process.env.W}/server.opts`, JSON.stringify(opts));
  return new Promise((resolve, reject) => {
    const server = http.createServer((req, res) => {
      res.end('PLAYER');
      if (req.url === '/quit') setTimeout(() => process.exit(0), 50);
    });
    // Like Express 5: a failed listen() also calls the listen callback, before any
    // other error handler, so the promise resolves. The SDK then keeps node alive.
    const listening = () => {
      if (server.listening) fs.writeFileSync(`${process.env.W}/server.pid`, String(process.pid));
      setInterval(() => {}, 1000);
      resolve({ server, port: opts.port });
    };
    server.once('error', listening);
    server.on('error', reject);
    server.listen(opts.port, opts.listenAddress, listening);
  });
}
JS
    echo '{"name":"@xiboplayer/utils","type":"module","exports":{"./config":"./config.js"}}' > "$W/srv/node_modules/@xiboplayer/utils/package.json"
    cat > "$W/srv/node_modules/@xiboplayer/utils/config.js" <<'JS'
export const extractPwaConfig = (config) => ({ ...config });
export const computeCmsId = () => 'cms';
JS

    PORT=$(( 20000 + RANDOM % 10000 ))
    CONFIG="$XDG_CONFIG_HOME/xiboplayer/chromium/config.json"
    PROFILE="$XDG_DATA_HOME/xiboplayer/chromium"
    LAUNCHER_PID=""
    write_config '{}'
}

harness_teardown() {
    local pid
    for pid in "$LAUNCHER_PID" "$(cat "$W/browser.pid" 2>/dev/null)" "$(cat "$W/server.pid" 2>/dev/null)"; do
        [[ -n "$pid" ]] && kill -9 "$pid" 2>/dev/null
    done
    rm -rf "$W"
}

# write_config JSON [FILE] — merges JSON over a minimal working config.
write_config() {
    local file="${2:-$CONFIG}"
    mkdir -p "$(dirname "$file")"
    jq -n --argjson port "$PORT" --argjson extra "$1" \
        '{browser: "fakebrowser", cmsUrl: "https://cms.invalid", cmsKey: "key", serverPort: $port} + $extra' > "$file"
}

launch() {
    rm -f "$W"/browser.* "$W"/server.*
    "$LAUNCHER" --server-dir="$W/srv" --pwa-path="$W/pwa" "$@" > "$W/log" 2>&1 3>&- &
    LAUNCHER_PID=$!
}

wait_until() {
    local tries=$(( $1 * 10 )); shift
    while (( tries-- > 0 )); do
        "$@" && return 0
        sleep 0.1
    done
    cat "$W/log" >&2
    return 1
}

browser_up() { [[ -s "$W/browser.pid" ]]; }
alive() { kill -0 "$1" 2>/dev/null; }
gone() { ! alive "$1"; }
absent() { ! grep -qF -e "$1" "$2"; }
