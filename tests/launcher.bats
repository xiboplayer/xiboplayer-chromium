#!/usr/bin/env bats
# End-to-end tests of the shipped launcher. See helpers.bash.

load helpers

setup() { harness_setup; }
teardown() { harness_teardown; }

@test "SIGTERM to the launcher closes the browser, then the server, and exits 0" {
    launch
    wait_until 10 browser_up
    local browser server
    browser=$(cat "$W/browser.pid"); server=$(cat "$W/server.pid")

    kill -TERM "$LAUNCHER_PID"
    wait_until 6 gone "$LAUNCHER_PID"
    wait "$LAUNCHER_PID"

    # "closed" is written one second after the signal: the launcher waited for it.
    [[ "$(cat "$W/browser.log")" == $'TERM\nclosed' ]]
    gone "$browser"
    gone "$server"
}

@test "the launcher reports the exit status of a crashed browser" {
    launch
    wait_until 10 browser_up
    local rc=0
    kill -SEGV "$(cat "$W/browser.pid")"
    wait_until 6 gone "$LAUNCHER_PID"
    wait "$LAUNCHER_PID" || rc=$?
    [[ "$rc" -eq 139 ]]
    gone "$(cat "$W/server.pid")"
}

@test "the launcher ends when the local server dies" {
    launch
    wait_until 10 browser_up
    local rc=0
    kill -KILL "$(cat "$W/server.pid")"
    wait_until 6 gone "$LAUNCHER_PID"
    wait "$LAUNCHER_PID" || rc=$?
    [[ "$rc" -eq 137 ]]
    gone "$(cat "$W/browser.pid")"
}

@test "a quit request to the server closes the browser too" {
    launch
    wait_until 10 browser_up
    curl -s -o /dev/null -X POST "http://localhost:$PORT/quit"
    wait_until 6 gone "$LAUNCHER_PID"
    wait "$LAUNCHER_PID"
    gone "$(cat "$W/browser.pid")"
}

@test "a page that stops sending heartbeats restarts the player" {
    export XIBOPLAYER_PAGE_TIMEOUT=2
    launch
    wait_until 10 browser_up
    curl -s -o /dev/null -X POST -H "Origin: http://localhost:$PORT" "http://localhost:$PORT/heartbeat"
    sleep 1
    curl -s -o /dev/null -X POST -H "Origin: http://localhost:$PORT" "http://localhost:$PORT/heartbeat"
    # Other requests are no sign of a page being loaded.
    curl -s -o /dev/null "http://localhost:$PORT/player/api/v2/media/1"
    sleep 1.4
    alive "$LAUNCHER_PID"
    local rc=0
    wait_until 6 gone "$LAUNCHER_PID"
    wait "$LAUNCHER_PID" || rc=$?
    [[ "$rc" -eq 1 ]]
    grep -q "No heartbeat from the page" "$W/log"
}

@test "a newly loaded page is not watched before its first heartbeat" {
    export XIBOPLAYER_PAGE_TIMEOUT=1
    launch
    wait_until 10 browser_up
    curl -s -o /dev/null -X POST -H "Origin: http://localhost:$PORT" "http://localhost:$PORT/heartbeat"
    # As the service worker passes it on: nothing but the URL says that it is a page.
    curl -s -o /dev/null -H "Sec-Fetch-Dest: empty" "http://localhost:$PORT/player/setup.html?unlocked=1"
    curl -s -o /dev/null -X POST -H "Origin: https://widget.example" "http://localhost:$PORT/heartbeat"
    sleep 2
    alive "$LAUNCHER_PID"
    absent "No heartbeat" "$W/log"
}

@test "without a display the launcher fails at once, so systemd can retry" {
    unset DISPLAY WAYLAND_DISPLAY
    launch
    local rc=0
    wait_until 3 gone "$LAUNCHER_PID"
    wait "$LAUNCHER_PID" || rc=$?
    [[ "$rc" -eq 1 ]]
    grep -q "No display server" "$W/log"
}

@test "a port taken by another program is an error, not a ready server" {
    node -e "require('http').createServer((q, r) => r.end('OTHER')).listen($PORT, 'localhost', () => console.log('up'))" > "$W/other.log" 3>&- &
    local other=$!
    wait_until 5 test -s "$W/other.log"
    launch
    local rc=0
    wait_until 6 gone "$LAUNCHER_PID" || rc=99
    kill "$other"
    [[ "$rc" -eq 0 ]]
    wait "$LAUNCHER_PID" || rc=$?
    [[ "$rc" -eq 1 ]]
    [[ ! -e "$W/browser.pid" ]]
    grep -q "port $PORT" "$W/log"
}

@test "the profile allows the player's camera and microphone and keeps existing preferences" {
    mkdir -p "$PROFILE/Default"
    echo '{"profile":{"exit_type":"Crashed","exited_cleanly":false,"name":"kept","content_settings":{"exceptions":{"sound":{"kept":1}}}}}' > "$PROFILE/Default/Preferences"
    launch
    wait_until 10 browser_up
    jq -e --arg origin "http://localhost:$PORT,*" '
        .profile.exit_type == "Normal" and .profile.exited_cleanly == true
        and .profile.name == "kept" and .profile.content_settings.exceptions.sound.kept == 1
        and .profile.content_settings.exceptions.media_stream_camera[$origin].setting == 1
        and .profile.content_settings.exceptions.media_stream_mic[$origin].setting == 1
        and .profile.content_settings.exceptions.geolocation["*,*"].setting == 1
        and .download_restrictions == 3
    ' "$PROFILE/Default/Preferences"
}

@test "empty browser preferences are written again" {
    mkdir -p "$PROFILE/Default"
    : > "$PROFILE/Default/Preferences"
    launch
    wait_until 10 browser_up
    jq -es '.[0].profile.exit_type == "Normal"' "$PROFILE/Default/Preferences"
}

@test "a damaged or unwritable profile does not stop the launcher" {
    mkdir -p "$PROFILE/Default/Preferences.new"
    echo '{"profile":' > "$PROFILE/Default/Preferences"
    launch
    wait_until 10 browser_up
    grep -q "WARNING: could not write" "$W/log"
}

@test "config.json is readable by its owner only, and extra flag values are not logged" {
    write_config '{"extraBrowserFlags": "--proxy-server=http://user:SECRET@proxy --mute-audio"}'
    chmod 644 "$CONFIG"
    launch
    wait_until 10 browser_up
    [[ "$(stat -c %a "$CONFIG")" == 600 ]]
    absent SECRET "$W/log"
    grep -q -- "--proxy-server=" "$W/log"
    grep -qx -- "--proxy-server=http://user:SECRET@proxy" "$W/browser.args"
    grep -qx -- "--mute-audio" "$W/browser.args"
}

@test "the command line wins over the instance config" {
    write_config '{"kioskMode": true, "logLevel": "INFO"}' "$XDG_CONFIG_HOME/xiboplayer/chromium-lobby/config.json"
    local port=$(( PORT + 10000 ))
    launch --instance=lobby --port=$port --no-kiosk --log-level=DEBUG
    wait_until 10 browser_up
    [[ "$(tail -1 "$W/browser.args")" == "http://localhost:$port/player/?logLevel=DEBUG" ]]
    absent --kiosk "$W/browser.args"
    grep -qx -- "--user-data-dir=$XDG_DATA_HOME/xiboplayer/chromium-lobby" "$W/browser.args"
}

@test "the instance config wins over the default config" {
    write_config '{"width": 1000, "height": 500, "kioskMode": false}'
    write_config '{"width": 640}' "$XDG_CONFIG_HOME/xiboplayer/chromium-lobby/config.json"
    launch --instance=lobby
    wait_until 10 browser_up
    grep -qx -- "--window-size=640,500" "$W/browser.args"
}

@test "GPU choice: --gpu, then XIBO_GPU, then the config" {
    write_config '{"gpu": "from-config"}'
    # The shipped script without its last line, main "$@".
    { sed '$d' "$LAUNCHER"; echo 'echo "$GPU_PREFERENCE"'; } > "$W/config-only.sh"
    gpu() { bash "$W/config-only.sh" "$@" 2>/dev/null; }
    [[ "$(gpu)" == from-config ]]
    [[ "$(XIBO_GPU=from-env gpu)" == from-env ]]
    [[ "$(XIBO_GPU=from-env gpu --gpu=from-cli)" == from-cli ]]
}

@test "preventSleep holds an idle inhibitor for as long as the player runs" {
    cat > "$W/bin/systemd-inhibit" <<'SH'
#!/bin/bash
echo "systemd-inhibit $*" >> "$W/tools.log"
while [[ "$1" == -* ]]; do shift; done
exec "$@"
SH
    launch
    wait_until 10 browser_up
    grep -q "^systemd-inhibit .*--what=idle" "$W/tools.log"
    local inhibitor
    inhibitor=$(pgrep -f "tail --pid=$LAUNCHER_PID ")
    kill -TERM "$LAUNCHER_PID"
    wait_until 6 gone "$LAUNCHER_PID"
    wait_until 3 gone "$inhibitor"
}

@test "preventSleep false leaves the desktop alone" {
    write_config '{"preventSleep": false}'
    export WAYLAND_DISPLAY=wayland-99
    launch
    wait_until 10 browser_up
    kill -TERM "$LAUNCHER_PID"
    wait_until 6 gone "$LAUNCHER_PID"
    absent inhibit "$W/tools.log"
    absent gsettings "$W/tools.log"
    absent xset "$W/tools.log"
}

@test "Plasma 6 is told not to blank or lock the screen" {
    export WAYLAND_DISPLAY=wayland-99
    launch
    wait_until 10 browser_up
    grep -q "^kwriteconfig6 .*TurnOffDisplayWhenIdle --type bool false" "$W/tools.log"
    grep -q "^kwriteconfig6 .*Autolock --type bool false" "$W/tools.log"
}

@test "a second start fails while the first one runs, and works after a hard kill" {
    launch
    wait_until 10 browser_up
    local first="$LAUNCHER_PID" rc=0
    "$LAUNCHER" --server-dir="$W/srv" > "$W/log2" 2>&1 3>&- || rc=$?
    [[ "$rc" -eq 1 ]]
    grep -q "Already running" "$W/log2"
    alive "$first"

    # Everything is killed at once, as systemd does: nothing cleans up.
    kill -KILL "$first" "$(cat "$W/browser.pid")" "$(cat "$W/server.pid")"
    wait_until 3 gone "$first"
    launch
    wait_until 10 browser_up
}

@test "a leftover lock file does not stop the launcher" {
    # The PID in it belongs to an unrelated process.
    echo $$ > "$XDG_RUNTIME_DIR/xiboplayer-chromium.lock"
    launch
    wait_until 10 browser_up
}

@test "a browser path with capital letters is found" {
    mkdir "$W/My Browser"
    cp "$W/bin/fakebrowser" "$W/My Browser/Chrome"
    write_config "{\"browser\": \"$W/My Browser/Chrome\"}"
    launch
    wait_until 10 browser_up
}

@test "the browser logs the page console without Chromium's verbose log" {
    launch
    wait_until 10 browser_up
    grep -qx -- "--enable-logging=stderr" "$W/browser.args"
    absent "--v=" "$W/browser.args"
}

@test "the browser keeps its limit for a page that floods it with calls" {
    launch
    wait_until 10 browser_up
    grep -qx -- "--no-first-run" "$W/browser.args"
    absent "ipc-flooding" "$W/browser.args"
}

make_identity() {
    mkdir -p "$PROFILE/Default/Local Storage" "$PROFILE/Default/IndexedDB"
    touch "$PROFILE/Default/Local Storage/key" "$PROFILE/Default/IndexedDB/key"
}
identity_kept() { [[ -e "$PROFILE/Default/Local Storage/key" && -e "$PROFILE/Default/IndexedDB/key" ]]; }

@test "a damaged config.json does not clear the display identity" {
    local text
    text=$(cat "$CONFIG")
    # Cut short, empty (jq 1.6 finds nothing wrong with that) and blank.
    for text in "${text:0:60}" "" $' \n'; do
        make_identity
        printf '%s' "$text" > "$CONFIG"
        launch
        wait_until 10 grep -q "Starting local server" "$W/log"
        identity_kept
        grep -q "damaged" "$W/log"
        kill -TERM "$LAUNCHER_PID"
        wait_until 6 gone "$LAUNCHER_PID"
    done
}

@test "a config.json without a CMS clears old browser data" {
    make_identity
    write_config '{"cmsUrl": ""}'
    launch
    wait_until 10 browser_up
    [[ ! -e "$PROFILE/Default/Local Storage" && ! -e "$PROFILE/Default/IndexedDB" ]]
}

@test "a second start does not clear the data of the running player" {
    launch
    wait_until 10 browser_up
    make_identity
    write_config '{"cmsUrl": ""}'
    "$LAUNCHER" --server-dir="$W/srv" > "$W/log2" 2>&1 3>&- || true
    grep -q "Already running" "$W/log2"
    identity_kept
}

@test "a damaged config.json is replaced by its last good copy" {
    make_identity
    cp "$CONFIG" "$CONFIG.bak"
    printf '{"cmsUrl": "https://cm' > "$CONFIG"
    launch
    wait_until 10 browser_up
    # Browser, port and CMS all come from the copy.
    [[ "$(tail -1 "$W/browser.args")" == "http://localhost:$PORT/player/" ]]
    [[ "$(jq -r .pwaConfig.cmsUrl "$W/server.opts")" == https://cms.invalid ]]
    [[ "$(jq -r .cmsUrl "$CONFIG")" == https://cms.invalid ]]
    [[ "$(stat -c %a "$CONFIG")" == 600 ]]
    identity_kept
}

@test "the browser data stays when neither config.json nor its copy can be read" {
    make_identity
    echo '{"cmsUrl"' > "$CONFIG"
    : > "$CONFIG.bak"
    launch
    wait_until 10 grep -q "Starting local server" "$W/log"
    identity_kept
    grep -q "damaged" "$W/log"
}

@test "a missing config.json is a reset: the old copy is not used" {
    make_identity
    mkdir -p "$XDG_CONFIG_HOME/xiboplayer/chromium-lobby"
    mv "$PROFILE" "$PROFILE-lobby"
    mv "$CONFIG" "$XDG_CONFIG_HOME/xiboplayer/chromium-lobby/config.json.bak"
    launch --instance=lobby --port=$PORT
    wait_until 10 grep -q "Starting local server" "$W/log"
    [[ ! -e "$XDG_CONFIG_HOME/xiboplayer/chromium-lobby/config.json" ]]
    [[ ! -e "$PROFILE-lobby/Default/Local Storage" ]]
}

@test "certificates are checked unless relaxSslCerts is true" {
    local value expected
    for value in absent false true; do
        case "$value" in
            absent) write_config '{}' ;;
            *) write_config "{\"relaxSslCerts\": $value}" ;;
        esac
        [[ "$value" == true ]] && expected=true || expected=false
        launch
        wait_until 10 browser_up
        [[ "$(jq .relaxSslCerts "$W/server.opts")" == "$expected" ]]
        [[ "$(grep -cx -- --ignore-certificate-errors "$W/browser.args")" == "$([[ $expected == true ]] && echo 1 || echo 0)" ]]
        # The log warns, once, when they are not checked.
        [[ "$(grep -c "WARNING: TLS certificate checks are off" "$W/log")" == "$([[ $expected == true ]] && echo 1 || echo 0)" ]]
        kill -TERM "$LAUNCHER_PID"
        wait_until 6 gone "$LAUNCHER_PID"
    done
}

@test "the local server trusts the certificates of the system" {
    # The stub writes its options; the real node process shows its environment.
    write_config '{}'
    unset NODE_EXTRA_CA_CERTS
    launch
    wait_until 10 browser_up
    local bundle expected=""
    for bundle in /etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem /etc/ssl/certs/ca-certificates.crt; do
        [[ -r "$bundle" ]] && { expected="$bundle"; break; }
    done
    [[ -n "$expected" ]] || skip "no certificate bundle on this system"
    tr '\0' '\n' < "/proc/$(cat "$W/server.pid")/environ" | grep -qx "NODE_EXTRA_CA_CERTS=$expected"
}

@test "a certificate file named in the environment is kept" {
    write_config '{}'
    export NODE_EXTRA_CA_CERTS="$W/own.pem"
    : > "$NODE_EXTRA_CA_CERTS"
    launch
    wait_until 10 browser_up
    tr '\0' '\n' < "/proc/$(cat "$W/server.pid")/environ" | grep -qx "NODE_EXTRA_CA_CERTS=$W/own.pem"
}
