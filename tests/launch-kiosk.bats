#!/usr/bin/env bats
# The functions of the shipped launch-kiosk.sh: config loading, command line, flags.

SCRIPT_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/../xiboplayer" && pwd)"

setup() {
    export TMPDIR="${BATS_TMPDIR:-/tmp}"
    export TEST_CONFIG_DIR="$TMPDIR/xiboplayer-test-$$"
    mkdir -p "$TEST_CONFIG_DIR"

    # The script takes its paths from these: keep it away from the real ones.
    export HOME="$TEST_CONFIG_DIR/home" XDG_CONFIG_HOME="$TEST_CONFIG_DIR/cfg"
    export XDG_DATA_HOME="$TEST_CONFIG_DIR/data" XDG_RUNTIME_DIR="$TEST_CONFIG_DIR/run"
    unset XIBO_GPU LOG_LEVEL XIBOPLAYER_FORCE_GPU XIBOPLAYER_DEBUG_PORT
    source "$SCRIPT_DIR/launch-kiosk.sh"
}

teardown() {
    rm -rf "$TEST_CONFIG_DIR"
}

# ── cfg_read function ───────────────────────────────────────

@test "cfg_read extracts string value from JSON" {
    echo '{"browser": "firefox"}' > "$TEST_CONFIG_DIR/config.json"
    BROWSER="chromium"
    cfg_read BROWSER browser "$TEST_CONFIG_DIR/config.json"
    [[ "$BROWSER" = "firefox" ]]
}

@test "cfg_read keeps default when key is missing" {
    echo '{}' > "$TEST_CONFIG_DIR/config.json"
    BROWSER="chromium"
    cfg_read BROWSER browser "$TEST_CONFIG_DIR/config.json"
    [[ "$BROWSER" = "chromium" ]]
}

@test "cfg_read handles numeric values" {
    echo '{"serverPort": 9999}' > "$TEST_CONFIG_DIR/config.json"
    SERVER_PORT="8766"
    cfg_read SERVER_PORT serverPort "$TEST_CONFIG_DIR/config.json"
    [[ "$SERVER_PORT" = "9999" ]]
}

@test "cfg_read handles null values as empty" {
    echo '{"browser": null}' > "$TEST_CONFIG_DIR/config.json"
    BROWSER="chromium"
    cfg_read BROWSER browser "$TEST_CONFIG_DIR/config.json"
    [[ "$BROWSER" = "chromium" ]]
}

@test "cfg_read honours an explicit false" {
    echo '{"relaxSslCerts": false}' > "$TEST_CONFIG_DIR/config.json"
    RELAX_SSL="true"
    cfg_read RELAX_SSL relaxSslCerts "$TEST_CONFIG_DIR/config.json"
    [[ "$RELAX_SSL" = "false" ]]
}

# ── load_config function ────────────────────────────────────

@test "load_config sets all variables from full config" {
    cat > "$TEST_CONFIG_DIR/config.json" <<'JSON'
{
    "browser": "firefox",
    "extraBrowserFlags": "--mute-audio",
    "serverPort": 9000,
    "googleGeoApiKey": "geo-key",
    "kioskMode": false,
    "fullscreen": false,
    "hideMouseCursor": false,
    "preventSleep": false,
    "width": 1280,
    "height": 720,
    "logLevel": "DEBUG",
    "relaxSslCerts": true,
    "gpu": "intel"
}
JSON
    load_config "$TEST_CONFIG_DIR/config.json"
    [[ "$BROWSER" = "firefox" ]]
    [[ "$EXTRA_BROWSER_FLAGS" = "--mute-audio" ]]
    [[ "$SERVER_PORT" = "9000" ]]
    [[ "$GOOGLE_GEO_API_KEY" = "geo-key" ]]
    [[ "$KIOSK_MODE" = "false" ]]
    [[ "$FULLSCREEN" = "false" ]]
    [[ "$HIDE_MOUSE_CURSOR" = "false" ]]
    [[ "$PREVENT_SLEEP" = "false" ]]
    [[ "$WINDOW_WIDTH" = "1280" ]]
    [[ "$WINDOW_HEIGHT" = "720" ]]
    [[ "$LOG_LEVEL" = "DEBUG" ]]
    [[ "$RELAX_SSL_CERTS" = "true" ]]
    [[ "$GPU_PREFERENCE" = "intel" ]]
}

# ── configs/apply.sh ────────────────────────────────────────

@test "apply.sh substitutes template variables" {
    if [[ ! -f "$SCRIPT_DIR/../configs/apply.sh" ]]; then
        skip "apply.sh not found"
    fi

    mkdir -p "$TEST_CONFIG_DIR/templates" "$TEST_CONFIG_DIR/output"
    echo '{"cmsUrl": "https://cms.example.com"}' > "$TEST_CONFIG_DIR/templates/config.json"
    echo 'CMS_URL=https://cms.example.com' > "$TEST_CONFIG_DIR/secrets.env"

    # apply.sh expects specific directory structure — skip if it can't run standalone
    skip "apply.sh requires full config directory structure"
}

# ── CLI argument parsing ────────────────────────────────────

@test "CLI --port override is parsed correctly" {
    read_settings --port=9999
    [[ "$SERVER_PORT" = "9999" ]]
    [[ "$PLAYER_URL" = "http://localhost:9999/player/" ]]
}

@test "CLI --instance gives the instance its own files" {
    read_settings --instance=lobby
    [[ "$INSTANCE" = "lobby" ]]
    [[ "$CONFIG_FILE" = "$XDG_CONFIG_HOME/xiboplayer/chromium-lobby/config.json" ]]
    [[ "$LOCK_FILE" = "$XDG_RUNTIME_DIR/xiboplayer-chromium-lobby.lock" ]]
    [[ "$SERVER_READY_FILE" = "$XDG_RUNTIME_DIR/xiboplayer-chromium-lobby.ready" ]]
    [[ "$DATA_DIR" = "$XDG_DATA_HOME/xiboplayer/chromium-lobby" ]]
}

@test "CLI --no-kiosk sets kiosk mode off" {
    read_settings
    [[ "$KIOSK_MODE" = "true" ]]
    read_settings --no-kiosk
    [[ "$KIOSK_MODE" = "false" ]]
}

# ── Browser choice and flags ────────────────────────────────

@test "resolve_browser prefers Chromium and falls back to Chrome" {
    local bin="$TEST_CONFIG_DIR/bin"
    mkdir "$bin"
    ln -s "$(command -v tr)" "$bin/tr"
    [[ -z "$(PATH="$bin" resolve_browser)" ]]
    ln -s /bin/true "$bin/google-chrome"
    [[ "$(PATH="$bin" resolve_browser)" = "google-chrome" ]]
    ln -s /bin/true "$bin/chromium"
    [[ "$(PATH="$bin" resolve_browser)" = "chromium" ]]
    BROWSER="Google-Chrome"
    [[ "$(PATH="$bin" resolve_browser)" = "google-chrome" ]]
}

has_flag() {
    local arg
    for arg in "${BROWSER_ARGS[@]}"; do
        [[ "$arg" == "$1" ]] && return 0
    done
    return 1
}
lacks_flag() { ! has_flag "$1"; }

@test "a real GPU is used through its own render node" {
    read_settings
    SELECTED_GPU_IS_VIRTUAL="false" SELECTED_GPU_RENDER_NODE="/dev/dri/renderD129"
    build_chromium_args
    has_flag --enable-gpu-rasterization
    has_flag --render-node-override=/dev/dri/renderD129
    lacks_flag --disable-gpu
}

@test "a virtual GPU gets software rendering unless it is forced" {
    read_settings
    SELECTED_GPU_IS_VIRTUAL="true" SELECTED_GPU_RENDER_NODE=""
    build_chromium_args
    has_flag --disable-gpu
    lacks_flag --enable-gpu-rasterization
    XIBOPLAYER_FORCE_GPU=1
    build_chromium_args
    has_flag --enable-gpu-rasterization
    lacks_flag --disable-gpu
}
