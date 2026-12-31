#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (c) 2024-2026 Pau Aliagas <linuxnow@gmail.com>
# =============================================================================
# xiboplayer — Self-contained Chromium Kiosk
#
# Starts a local Node.js server that serves the bundled PWA player and proxies
# CMS API requests, then launches Chromium in kiosk mode pointing at localhost.
#
# The PWA player files and server are bundled in the RPM — no external PWA
# server is needed. The PWA setup page handles CMS registration on first run.
# =============================================================================

set -euo pipefail

CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/xiboplayer/chromium"
CONFIG_FILE="${CONFIG_DIR}/config.json"
LOCK_FILE="${XDG_RUNTIME_DIR:-/tmp}/xiboplayer-chromium.lock"
SERVER_READY_FILE="${XDG_RUNTIME_DIR:-/tmp}/xiboplayer-chromium.ready"

# Installed paths (RPM/DEB layout)
SERVER_DIR="/usr/libexec/xiboplayer-chromium/server"

# Server defaults (overridden by config.json "serverPort" or --port=XXXX)
SERVER_PORT=8766

# ---------------------------------------------------------------------------
# Defaults (overridden by config.json)
# ---------------------------------------------------------------------------
BROWSER="chromium"
EXTRA_BROWSER_FLAGS=""
KIOSK_MODE="true"
FULLSCREEN="true"
HIDE_MOUSE_CURSOR="true"
PREVENT_SLEEP="true"
WINDOW_WIDTH="1920"
WINDOW_HEIGHT="1080"

# ---------------------------------------------------------------------------
# Load configuration (JSON via jq)
# ---------------------------------------------------------------------------
if ! command -v jq &>/dev/null; then
    echo "[xiboplayer] ERROR: jq is required. Install: sudo dnf install jq" >&2
    exit 1
fi

# One JSON object and nothing else. Not "jq -e type": jq 1.6 accepts an empty file there.
is_json_object() {
    jq -es 'length == 1 and (.[0] | type == "object")' "$1" &>/dev/null
}

# Read a JSON key from config, setting the named shell variable if present.
cfg_read() {
    local varname="$1" key="$2" file="$3"
    local val
    # `// empty` treats an explicit false (and null) as absent, so a documented opt-out such
    # as "relaxSslCerts": false could never turn a default of true off. Read presence, not truth.
    val=$(jq -r --arg k "$key" 'if has($k) and .[$k] != null then .[$k] else empty end' "$file" 2>/dev/null) || true
    [[ -n "$val" ]] && printf -v "$varname" '%s' "$val" || true
}

# Called only for a file that exists: a missing one is a first start or a reset, and
# then an old copy must not come back.
load_config() {
    local file="$1"
    # The server keeps the last good content in config.json.bak and restores it too, but
    # only later. Put it back here, for this script and for whatever reads the file next.
    if ! is_json_object "$file" && is_json_object "$file.bak"; then
        echo "[xiboplayer] WARNING: $file is damaged. Restoring its last good copy." >&2
        cp "$file.bak" "$file" || file="$file.bak"
    fi
    cfg_read BROWSER            browser            "$file"
    cfg_read EXTRA_BROWSER_FLAGS extraBrowserFlags  "$file"
    cfg_read SERVER_PORT        serverPort         "$file"
    cfg_read GOOGLE_GEO_API_KEY googleGeoApiKey    "$file"
    cfg_read KIOSK_MODE         kioskMode          "$file"
    cfg_read FULLSCREEN         fullscreen         "$file"
    cfg_read HIDE_MOUSE_CURSOR  hideMouseCursor    "$file"
    cfg_read PREVENT_SLEEP      preventSleep       "$file"
    cfg_read WINDOW_WIDTH       width              "$file"
    cfg_read WINDOW_HEIGHT      height             "$file"
    cfg_read LOG_LEVEL          logLevel           "$file"
    cfg_read RELAX_SSL_CERTS    relaxSslCerts      "$file"
    cfg_read GPU_PREFERENCE     gpu                "$file"
}

# Config files first, then the environment and the command line.
read_settings() {
    local arg
    if [[ -f "$CONFIG_FILE" ]]; then
        load_config "$CONFIG_FILE"
    else
        # First run — create config directory (PWA setup page handles CMS registration)
        mkdir -p "$CONFIG_DIR"
        if [[ -f /usr/share/xiboplayer-chromium/config.json ]]; then
            cp /usr/share/xiboplayer-chromium/config.json "$CONFIG_FILE"
            echo "[xiboplayer] Created default config at $CONFIG_FILE" >&2
        fi
    fi

    INSTANCE=""
    for arg in "$@"; do
        case "$arg" in
            --instance=*) INSTANCE="${arg#*=}" ;;
        esac
    done

    # Multi-instance support: --instance=NAME isolates config, data, lock, and PID
    if [[ -n "$INSTANCE" ]]; then
        CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/xiboplayer/chromium-${INSTANCE}"
        CONFIG_FILE="${CONFIG_DIR}/config.json"
        LOCK_FILE="${XDG_RUNTIME_DIR:-/tmp}/xiboplayer-chromium-${INSTANCE}.lock"
        SERVER_READY_FILE="${XDG_RUNTIME_DIR:-/tmp}/xiboplayer-chromium-${INSTANCE}.ready"
        # Re-read config from the instance-specific path
        if [[ -f "$CONFIG_FILE" ]]; then
            load_config "$CONFIG_FILE"
        else
            mkdir -p "$CONFIG_DIR"
        fi
    fi
    # Environment and command line win over every config file, so they come last.
    [[ -n "${XIBO_GPU:-}" ]] && GPU_PREFERENCE="$XIBO_GPU"
    for arg in "$@"; do
        case "$arg" in
            --port=*) SERVER_PORT="${arg#*=}" ;;
            --server-dir=*) SERVER_DIR="${arg#*=}" ;;
            --pwa-path=*) PWA_PATH="${arg#*=}" ;;
            --no-kiosk) KIOSK_MODE="false" ;;
            --log-level=*) LOG_LEVEL="${arg#*=}" ;;
            --gpu=*) GPU_PREFERENCE="${arg#*=}" ;;
        esac
    done

    # The file holds the CMS key and API credentials.
    chmod 600 "$CONFIG_FILE" 2>/dev/null || true

    PLAYER_URL="http://localhost:${SERVER_PORT}/player/"
    [[ -n "${LOG_LEVEL:-}" ]] && PLAYER_URL="${PLAYER_URL}?logLevel=${LOG_LEVEL}"

    DATA_SUFFIX="chromium"
    [[ -n "$INSTANCE" ]] && DATA_SUFFIX="chromium-${INSTANCE}"
    DATA_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/xiboplayer/${DATA_SUFFIX}"
}

# ---------------------------------------------------------------------------
# Locking — prevent duplicate instances
# ---------------------------------------------------------------------------
# Ask a child process to stop, wait for it, and kill it only if it does not.
stop_child() {
    local pid="$1" name="$2" seconds="$3" tries
    [[ -n "$pid" ]] && kill -TERM "$pid" 2>/dev/null || return 0
    for (( tries = seconds * 10; tries > 0; tries-- )); do
        if ! kill -0 "$pid" 2>/dev/null; then
            echo "[xiboplayer] Stopped $name (PID $pid)." >&2
            return 0
        fi
        sleep 0.1
    done
    echo "[xiboplayer] $name (PID $pid) did not stop in ${seconds}s, killing it." >&2
    kill -KILL "$pid" 2>/dev/null || true
}

BROWSER_PID=""
SRV_PID=""
UNCLUTTER_PID=""
INHIBIT_PID=""

cleanup() {
    local exit_code=$?
    set +e
    trap - EXIT
    trap '' INT TERM HUP
    echo "[xiboplayer] Shutting down (exit code: $exit_code)..." >&2
    # The browser goes first, while it still has a server, and gets time to write
    # its profile. systemd kills whatever is left when this script exits, and the
    # total here must stay below TimeoutStopSec in the unit.
    stop_child "$BROWSER_PID" "browser" 10
    stop_child "$SRV_PID" "local server" 2
    rm -f "$SERVER_READY_FILE"
    [[ -n "$UNCLUTTER_PID" ]] && kill "$UNCLUTTER_PID" 2>/dev/null
    [[ -n "$INHIBIT_PID" ]] && kill "$INHIBIT_PID" 2>/dev/null
    [[ "$PREVENT_SLEEP" == "true" ]] && restore_screen_blanking
    exit "$exit_code"
}

lock_instance() {
    # The kernel releases the lock however this process ends. The file itself stays: removing
    # it would let two starts lock two different files. Children must not inherit it (9>&-).
    exec 9>"$LOCK_FILE"
    if ! flock -n 9; then
        echo "[xiboplayer] Already running ($LOCK_FILE is locked). Exiting." >&2
        exit 1
    fi

    trap cleanup EXIT
    # A requested stop is a clean exit.
    trap 'exit 0' INT TERM HUP
}

clear_unconfigured_data() {
    # No cmsUrl in config.json → unconfigured. Wipe stale browser data so
    # the PWA shows the setup screen instead of booting from ghost config.
    # That data includes the identity of the display, so a file that cannot be read
    # (cut short by a power failure, say) must not count as unconfigured.
    if [[ -e "$CONFIG_FILE" ]] && ! is_json_object "$CONFIG_FILE"; then
        echo "[xiboplayer] ERROR: $CONFIG_FILE is damaged. Using defaults and keeping the browser data." >&2
    elif [[ -d "$DATA_DIR" && -z "$(jq -r '.cmsUrl // empty' "$CONFIG_FILE" 2>/dev/null)" ]]; then
        rm -rf "$DATA_DIR/Default/Local Storage" \
               "$DATA_DIR/Default/IndexedDB" \
               "$DATA_DIR/Default/Service Worker" \
               "$DATA_DIR/Default/Cache" \
               "$DATA_DIR/Default/Code Cache" 2>/dev/null || true
        echo "[xiboplayer] Unconfigured — cleared stale browser data" >&2
    fi
}

# ---------------------------------------------------------------------------
# Disable screen blanking / DPMS
# ---------------------------------------------------------------------------
disable_screen_blanking() {
    # Works on any desktop that respects logind, and ends with this process.
    if command -v systemd-inhibit &>/dev/null; then
        systemd-inhibit --what=idle --who=xiboplayer --why="Digital signage" \
            tail --pid=$$ -f /dev/null 9>&- &
        INHIBIT_PID=$!
    fi

    if [[ -n "${WAYLAND_DISPLAY:-}" ]]; then
        if command -v gsettings &>/dev/null; then
            gsettings set org.gnome.desktop.session idle-delay 0 2>/dev/null || true
            gsettings set org.gnome.desktop.screensaver lock-enabled false 2>/dev/null || true
            gsettings set org.gnome.desktop.screensaver idle-activation-enabled false 2>/dev/null || true
            echo "[xiboplayer] Disabled GNOME screen blanking (Wayland)." >&2
        fi
        if command -v kwriteconfig5 &>/dev/null; then
            kwriteconfig5 --file powermanagementprofilesrc \
                --group AC --group DPMSControl --key idleTime 0 2>/dev/null || true
            echo "[xiboplayer] Disabled KDE screen blanking (Wayland)." >&2
        fi
        # Plasma 6 moved these settings
        if command -v kwriteconfig6 &>/dev/null; then
            kwriteconfig6 --notify --file powerdevilrc --group AC --group Display \
                --key TurnOffDisplayWhenIdle --type bool false 2>/dev/null || true
            kwriteconfig6 --notify --file powerdevilrc --group AC --group SuspendAndShutdown \
                --key AutoSuspendAction 0 2>/dev/null || true
            kwriteconfig6 --notify --file kscreenlockerrc --group Daemon \
                --key Autolock --type bool false 2>/dev/null || true
            echo "[xiboplayer] Disabled Plasma 6 screen blanking (Wayland)." >&2
        fi
    fi

    if [[ -n "${DISPLAY:-}" ]]; then
        if command -v xset &>/dev/null; then
            xset s off 2>/dev/null || true
            xset s noblank 2>/dev/null || true
            xset -dpms 2>/dev/null || true
            echo "[xiboplayer] Disabled X11 screen blanking (xset)." >&2
        fi
    fi
}

restore_screen_blanking() {
    if [[ -n "${DISPLAY:-}" ]] && command -v xset &>/dev/null; then
        xset +dpms 2>/dev/null || true
        xset s on 2>/dev/null || true
    fi
}

# ---------------------------------------------------------------------------
# Resolve browser binary
# ---------------------------------------------------------------------------
resolve_browser() {
    local browser_lower
    browser_lower=$(echo "$BROWSER" | tr '[:upper:]' '[:lower:]')

    case "$browser_lower" in
        chromium|chromium-browser)
            for bin in chromium-browser chromium; do
                if command -v "$bin" &>/dev/null; then
                    echo "$bin"
                    return
                fi
            done
            # Fallback: config says chromium but only chrome is installed
            for bin in google-chrome-stable google-chrome; do
                if command -v "$bin" &>/dev/null; then
                    echo "$bin"
                    return
                fi
            done
            ;;
        chrome|google-chrome|google-chrome-stable)
            for bin in google-chrome-stable google-chrome chrome; do
                if command -v "$bin" &>/dev/null; then
                    echo "$bin"
                    return
                fi
            done
            ;;
        *)
            if command -v "$BROWSER" &>/dev/null; then
                echo "$BROWSER"
                return
            fi
            ;;
    esac

    echo ""
}

# ---------------------------------------------------------------------------
# Start local server
# ---------------------------------------------------------------------------
# Every certificate the system trusts, in one file: Fedora and Rocky, then Debian and Ubuntu.
SYSTEM_CA_BUNDLES=(/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem /etc/ssl/certs/ca-certificates.crt)

start_server() {
    if ! command -v node &>/dev/null; then
        echo "[xiboplayer] ERROR: Node.js is required. Install: sudo dnf install nodejs" >&2
        exit 1
    fi

    local server_args=(--port="$SERVER_PORT" --ready-file="$SERVER_READY_FILE")
    [[ -n "${PWA_PATH:-}" ]] && server_args+=(--pwa-path="$PWA_PATH")
    [[ -n "${INSTANCE:-}" ]] && server_args+=(--instance="$INSTANCE")

    # Node.js has its own list of certificates: make it also trust those installed on
    # this computer, as the browser does. An environment that already names a file wins.
    if [[ -z "${NODE_EXTRA_CA_CERTS:-}" ]]; then
        local bundle
        for bundle in "${SYSTEM_CA_BUNDLES[@]}"; do
            [[ -r "$bundle" ]] || continue
            export NODE_EXTRA_CA_CERTS="$bundle"
            break
        done
    fi

    echo "[xiboplayer] Starting local server on port $SERVER_PORT..." >&2
    rm -f "$SERVER_READY_FILE"
    node "$SERVER_DIR/server.js" "${server_args[@]}" 9>&- &
    SRV_PID=$!

    # Wait for our own server to say that it is listening (up to 10 seconds). Asking
    # the port would not do: any other program that holds it answers just as well.
    local retries=0
    while (( retries < 50 )); do
        if ! kill -0 "$SRV_PID" 2>/dev/null; then
            echo "[xiboplayer] ERROR: Server process died. Is port $SERVER_PORT already in use?" >&2
            return 1
        fi
        if [[ -s "$SERVER_READY_FILE" ]]; then
            echo "[xiboplayer] Server ready (PID $SRV_PID)." >&2
            return 0
        fi
        sleep 0.2
        retries=$((retries + 1))
    done

    echo "[xiboplayer] ERROR: Server did not start within 10 seconds." >&2
    return 1
}

# ---------------------------------------------------------------------------
# GPU Detection & Selection
# Scans /sys/class/drm for GPUs, ranks discrete > integrated.
# Override: --gpu=nvidia|intel|amd|auto|/dev/dri/renderDNNN, then XIBO_GPU, then config.gpu
# ---------------------------------------------------------------------------
detect_and_select_gpu() {
    local pref="${GPU_PREFERENCE:-auto}"
    local -a gpu_names=() gpu_vendors=() gpu_render_nodes=() gpu_ranks=() gpu_va_drivers=() gpu_has_display=() gpu_is_virtual=()
    local best_idx=-1 best_rank=-99

    for card_dir in /sys/class/drm/card[0-9]*; do
        [[ -d "$card_dir/device" ]] || continue
        local card_name vendor device driver render_node card_realpath has_display
        card_name=$(basename "$card_dir")
        vendor=$(cat "$card_dir/device/vendor" 2>/dev/null) || continue
        device=$(cat "$card_dir/device/device" 2>/dev/null) || continue
        driver=$(basename "$(readlink "$card_dir/device/driver" 2>/dev/null)" 2>/dev/null) || driver="unknown"
        card_realpath=$(readlink -f "$card_dir/device")

        # Find the render node for this card
        render_node=""
        for rn_dir in /sys/class/drm/renderD*; do
            local rn_realpath
            rn_realpath=$(readlink -f "$rn_dir/device" 2>/dev/null) || continue
            if [[ "$rn_realpath" == "$card_realpath" ]]; then
                render_node="/dev/dri/$(basename "$rn_dir")"
                break
            fi
        done
        [[ -z "$render_node" ]] && continue

        # Check if this card has display connectors (DP, HDMI, eDP, VGA, etc.)
        has_display="false"
        for conn in /sys/class/drm/${card_name}-*; do
            if [[ "$(basename "$conn")" =~ -(DP|HDMI|eDP|VGA|DVI|DSI|LVDS) ]]; then
                has_display="true"
                break
            fi
        done

        local name rank va_driver is_virtual
        case "$vendor" in
            0x10de) name="nvidia";  rank=3;  va_driver="nvidia";   is_virtual=false ;;
            0x1002) name="amd";     rank=2;  va_driver="radeonsi"; is_virtual=false ;;
            0x8086) name="intel";   rank=1;  va_driver="iHD";      is_virtual=false ;;
            # Virtual GPUs — GNOME Boxes / libvirt / QEMU defaults.
            # Detection finds these (they expose a DRM render node) but
            # hardware-accelerated Chromium ops fail at runtime with
            # EACCES on DRM_IOCTL_MODE_CREATE_DUMB when the host doesn't
            # provide virglrenderer. Rank -1 so a real GPU always wins
            # when both present (rare — GPU passthrough to a VM uses the
            # real vendor ID). On a pure-virtual setup we still select
            # this GPU but skip --render-node-override and force
            # software rendering so Chromium uses SwiftShader/CPU.
            0x1af4) name="virtio";  rank=-1; va_driver="";         is_virtual=true  ;;  # Red Hat/Qumranet virtio-gpu
            0x1234) name="qemu";    rank=-1; va_driver="";         is_virtual=true  ;;  # QEMU Bochs VBE (-vga std)
            0x15ad) name="vmware";  rank=-1; va_driver="";         is_virtual=true  ;;  # VMware SVGA II
            *)      name="unknown"; rank=0;  va_driver="";         is_virtual=false ;;
        esac

        local idx=${#gpu_names[@]}
        gpu_names+=("$name")
        gpu_vendors+=("$vendor")
        gpu_render_nodes+=("$render_node")
        gpu_ranks+=("$rank")
        gpu_va_drivers+=("$va_driver")
        gpu_has_display+=("$has_display")
        gpu_is_virtual+=("$is_virtual")
        local display_tag="render-only"
        [[ "$has_display" == "true" ]] && display_tag="display"
        local virtual_tag=""
        [[ "$is_virtual" == "true" ]] && virtual_tag=", virtual"
        echo "[xiboplayer]   GPU:     ${name} ${device} (${driver}) → ${render_node} (${display_tag}${virtual_tag})" >&2
    done

    if (( ${#gpu_names[@]} == 0 )); then
        echo "[xiboplayer]   GPU:     none detected, using Chromium defaults" >&2
        return
    fi

    # Select GPU
    local selected_idx=-1
    if [[ "$pref" == "auto" ]]; then
        # On hybrid GPU (Optimus/PRIME), discrete can't share buffers with
        # display GPU on Wayland. Prefer the GPU with display connectors.
        local has_display_gpu="false" has_renderonly_gpu="false"
        for i in "${!gpu_has_display[@]}"; do
            [[ "${gpu_has_display[i]}" == "true" ]] && has_display_gpu="true"
            [[ "${gpu_has_display[i]}" == "false" ]] && has_renderonly_gpu="true"
        done
        if [[ "$has_display_gpu" == "true" && "$has_renderonly_gpu" == "true" ]]; then
            # Hybrid system: pick highest-ranked display GPU
            for i in "${!gpu_ranks[@]}"; do
                if [[ "${gpu_has_display[i]}" == "true" ]] && (( gpu_ranks[i] > best_rank )); then
                    best_rank=${gpu_ranks[i]}
                    selected_idx=$i
                fi
            done
        else
            # Single GPU or all have displays: pick highest rank
            for i in "${!gpu_ranks[@]}"; do
                if (( gpu_ranks[i] > best_rank )); then
                    best_rank=${gpu_ranks[i]}
                    selected_idx=$i
                fi
            done
        fi
    elif [[ "$pref" == /dev/dri/* ]]; then
        for i in "${!gpu_render_nodes[@]}"; do
            [[ "${gpu_render_nodes[i]}" == "$pref" ]] && selected_idx=$i && break
        done
    else
        for i in "${!gpu_names[@]}"; do
            [[ "${gpu_names[i]}" == "${pref,,}" ]] && selected_idx=$i && break
        done
    fi

    if (( selected_idx < 0 )); then
        echo "[xiboplayer]   GPU:     requested '${pref}' not found, using Chromium defaults" >&2
        return
    fi

    SELECTED_GPU_VA_DRIVER="${gpu_va_drivers[selected_idx]}"
    SELECTED_GPU_IS_VIRTUAL="${gpu_is_virtual[selected_idx]}"

    # On a virtual GPU the render-node-override propagates a device
    # that supports DRM but not usable hardware acceleration — Chromium
    # then crashes with EACCES on MODE_CREATE_DUMB. Skip the override
    # so Chromium falls back to software rendering (SwiftShader).
    # Respect XIBOPLAYER_FORCE_GPU=1 for operators who have a working
    # virgl pipeline and want to opt back in.
    if [[ "$SELECTED_GPU_IS_VIRTUAL" == "true" && "${XIBOPLAYER_FORCE_GPU:-0}" != "1" ]]; then
        SELECTED_GPU_RENDER_NODE=""
        echo "[xiboplayer]   GPU:     selected ${gpu_names[selected_idx]} (virtual) → software rendering" >&2
    else
        SELECTED_GPU_RENDER_NODE="${gpu_render_nodes[selected_idx]}"
        echo "[xiboplayer]   GPU:     selected ${gpu_names[selected_idx]} → ${SELECTED_GPU_RENDER_NODE} (pref: ${pref})" >&2
    fi

    if [[ -n "$SELECTED_GPU_VA_DRIVER" ]]; then
        export LIBVA_DRIVER_NAME="$SELECTED_GPU_VA_DRIVER"
        echo "[xiboplayer]   GPU:     VA-API driver: ${SELECTED_GPU_VA_DRIVER}" >&2
    fi
}

# ---------------------------------------------------------------------------
# Build Chromium arguments
# ---------------------------------------------------------------------------
build_chromium_args() {
    BROWSER_ARGS=(
        --no-first-run
        --disable-translate
        --disable-infobars
        --disable-suggestions-service
        --disable-save-password-bubble
        --disable-session-crashed-bubble
        --disable-component-update
        --noerrdialogs
        --disable-pinch
        --overscroll-history-navigation=0
        --autoplay-policy=no-user-gesture-required
        --check-for-update-interval=31536000
        --disable-features=TranslateUI,Translate,SpareRendererForSitePerProcess
        --disable-extensions
        --password-store=basic
        --lang=en-US
        "--auto-select-desktop-capture-source=Entire screen"
        --auto-accept-this-tab-capture
        # Larger tiles = fewer raster jobs for fullscreen signage content
        --default-tile-width=512
        --default-tile-height=512
        # Single-origin signage: limit to 1 renderer (default spawns per-frame)
        --renderer-process-limit=1
        # Prevent GPU crash and renderer freeze when screen is locked/off
        --disable-gpu-watchdog
        --disable-gpu-process-crash-limit
        --disable-background-timer-throttling
        --disable-renderer-backgrounding
        # Strip unnecessary Chrome services to reduce memory/CPU (~50-80 MB savings)
        --disable-background-networking
        --disable-client-side-phishing-detection
        --disable-default-apps
        # The hang monitor only shows a dialog; server.js restarts a page that hangs
        --disable-hang-monitor
        --disable-popup-blocking
        --disable-prompt-on-repost
        --disable-sync
        --disable-domain-reliability
        --no-pings
        --disable-breakpad
        --metrics-recording-only
    )

    # GPU acceleration — split by whether a usable hardware GPU is present.
    # detect_and_select_gpu() sets SELECTED_GPU_IS_VIRTUAL=true for
    # virtio-gpu / QEMU Bochs / VMware SVGA. On those, enabling GPU raster
    # / zero-copy / ignoring blocklist causes Chromium's GPU process to
    # call DRM_IOCTL_MODE_CREATE_DUMB → EACCES → crash loop (4000+ retries).
    # On a real GPU these same flags give real acceleration. Override via
    # XIBOPLAYER_FORCE_GPU=1 for users with working virgl who want to opt in.
    if [[ "${SELECTED_GPU_IS_VIRTUAL:-false}" == "true" && "${XIBOPLAYER_FORCE_GPU:-0}" != "1" ]]; then
        BROWSER_ARGS+=(
            --disable-gpu
            --disable-gpu-compositing
            --disable-gpu-rasterization
        )
    else
        BROWSER_ARGS+=(
            --ignore-gpu-blocklist
            --enable-gpu-rasterization
            --enable-zero-copy
            --enable-features=CanvasOopRasterization
        )
    fi

    # Kiosk / fullscreen / window size
    if [[ "$KIOSK_MODE" == "true" ]]; then
        BROWSER_ARGS=(--kiosk "${BROWSER_ARGS[@]}")
    else
        [[ "$FULLSCREEN" == "true" ]] && BROWSER_ARGS+=(--start-fullscreen)
        BROWSER_ARGS+=(--window-size="${WINDOW_WIDTH},${WINDOW_HEIGHT}")
    fi

    # XDG-compliant profile directory (instance-aware)
    BROWSER_ARGS+=(--user-data-dir="$DATA_DIR")

    # Accept invalid SSL certificates only if config.json says "relaxSslCerts": true
    if [[ "${RELAX_SSL_CERTS:-false}" == "true" ]]; then
        BROWSER_ARGS+=(--ignore-certificate-errors --test-type)
        echo "[xiboplayer]   SSL:     relaxed (--ignore-certificate-errors)" >&2
    fi

    # Adaptive memory tuning based on device RAM and CPU count
    # Same tiers as Electron (main.js) and SW (calculateChunkConfig)
    local total_ram_kb total_ram_gb cpu_count max_old_space_mb raster_threads
    total_ram_kb=$(awk '/^MemTotal:/ { print $2 }' /proc/meminfo)
    total_ram_gb=$(( (total_ram_kb + 524288) / 1048576 ))  # round to nearest GB
    cpu_count=$(nproc 2>/dev/null || echo 2)

    if (( total_ram_gb <= 1 )); then
        max_old_space_mb=128; raster_threads=1
    elif (( total_ram_gb <= 2 )); then
        max_old_space_mb=192; raster_threads=2
    elif (( total_ram_gb <= 4 )); then
        max_old_space_mb=256; raster_threads=$(( cpu_count < 2 ? cpu_count : 2 ))
    elif (( total_ram_gb <= 8 )); then
        max_old_space_mb=512; raster_threads=$(( cpu_count < 4 ? cpu_count : 4 ))
    else
        max_old_space_mb=768; raster_threads=$(( cpu_count < 4 ? cpu_count : 4 ))
    fi

    BROWSER_ARGS+=(
        --js-flags="--max-old-space-size=${max_old_space_mb}"
        --num-raster-threads="$raster_threads"
        --gpu-rasterization-msaa-sample-count=0
    )
    echo "[xiboplayer]   Memory:  ${total_ram_gb}GB RAM, ${cpu_count} CPUs → V8 heap ${max_old_space_mb}MB, ${raster_threads} raster threads" >&2

    # GPU render node override (set by detect_and_select_gpu)
    if [[ -n "${SELECTED_GPU_RENDER_NODE:-}" ]]; then
        BROWSER_ARGS+=(--render-node-override="$SELECTED_GPU_RENDER_NODE")
    fi

    # Forward renderer console (console.log/info/warn/error) to stderr so
    # the launcher log captures it. Without this chromium only writes
    # renderer output to its own /tmp/chrome_debug.log — we'd be blind to
    # XMR / REST / screenshot activity from the PWA.
    # No --v=1: it adds nothing from the page, only thousands of Chromium's own lines.
    BROWSER_ARGS+=(--enable-logging=stderr)

    # Optional remote debugging port for monitoring (FPS, memory, tracing).
    # NOT enabled by default — set XIBOPLAYER_DEBUG_PORT=9222 to activate.
    # Security: binds to 127.0.0.1 only (local access).
    # Usage:
    #   systemctl --user set-environment XIBOPLAYER_DEBUG_PORT=9222
    #   systemctl --user restart xiboplayer-chromium
    #   # ... monitor via CDP at http://localhost:9222 ...
    #   systemctl --user unset-environment XIBOPLAYER_DEBUG_PORT
    #   systemctl --user restart xiboplayer-chromium
    if [[ -n "${XIBOPLAYER_DEBUG_PORT:-}" ]]; then
        BROWSER_ARGS+=(
            --remote-debugging-port="$XIBOPLAYER_DEBUG_PORT"
            --remote-debugging-address=127.0.0.1
        )
        echo "[xiboplayer]   Debug:   CDP on port $XIBOPLAYER_DEBUG_PORT (127.0.0.1 only)" >&2
    fi

    # Append any user-defined extra flags. Log their names only: a value can be a
    # secret, such as the password of a proxy.
    local logged="${BROWSER_ARGS[*]}"
    if [[ -n "$EXTRA_BROWSER_FLAGS" ]]; then
        local -a extra
        local flag
        read -ra extra <<< "$EXTRA_BROWSER_FLAGS"
        BROWSER_ARGS+=("${extra[@]}")
        for flag in "${extra[@]}"; do
            case "$flag" in
                -*=*) logged+=" ${flag%%=*}=***" ;;
                -*)   logged+=" $flag" ;;
                *)    logged+=" ***" ;;
            esac
        done
    fi
    echo "[xiboplayer]   Args:    $logged $PLAYER_URL" >&2

    # URL must be last — point at local server, not remote CMS
    BROWSER_ARGS+=("$PLAYER_URL")
}

# ---------------------------------------------------------------------------
# Browser profile preferences
# Merged into the profile on every start. Managed policies are no option: Chromium
# reads them only from /etc, where they need root and apply to every browser and
# user on the machine.
# ---------------------------------------------------------------------------
prepare_profile() {
    local prefs="$DATA_DIR/Default/Preferences" current='{}'
    mkdir -p "$DATA_DIR/Default" || return 1
    if is_json_object "$prefs"; then
        current=$(<"$prefs")
    fi
    # exit_type/exited_cleanly: no "didn't shut down correctly" prompt after a power cut
    # content settings: 1 = allow, 2 = block; download_restrictions: 3 = block all
    jq -c --arg player "http://localhost:${SERVER_PORT},*" '. * {
        profile: {
            exit_type: "Normal",
            exited_cleanly: true,
            default_content_setting_values: {notifications: 2},
            content_settings: {exceptions: {
                geolocation: {"*,*": {setting: 1}},
                media_stream_camera: {($player): {setting: 1}},
                media_stream_mic: {($player): {setting: 1}}
            }}
        },
        download_restrictions: 3,
        translate: {enabled: false},
        credentials_enable_service: false,
        autofill: {profile_enabled: false, credit_card_enabled: false},
        search: {suggest_enabled: false}
    }' <<< "$current" > "$prefs.new" && mv "$prefs.new" "$prefs"
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
    read_settings "$@"
    lock_instance
    clear_unconfigured_data

    echo "[xiboplayer] Starting xiboplayer (self-contained)" >&2
    [[ -n "$INSTANCE" ]] && echo "[xiboplayer]   Instance: $INSTANCE" >&2
    echo "[xiboplayer]   Browser: $BROWSER" >&2
    echo "[xiboplayer]   Server:  http://localhost:$SERVER_PORT" >&2
    echo "[xiboplayer]   Kiosk:   $KIOSK_MODE  Fullscreen: $FULLSCREEN  Sleep: $PREVENT_SLEEP  Cursor: $([[ $HIDE_MOUSE_CURSOR == true ]] && echo hidden || echo visible)" >&2

    # A running process never sees a display that appears later, so do not wait for
    # one here: exit, and let systemd start again with the updated environment.
    if [[ -z "${DISPLAY:-}" && -z "${WAYLAND_DISPLAY:-}" ]]; then
        echo "[xiboplayer] ERROR: No display server available (DISPLAY and WAYLAND_DISPLAY are unset)." >&2
        exit 1
    fi

    # Disable screen blanking (if configured)
    if [[ "$PREVENT_SLEEP" == "true" ]]; then
        disable_screen_blanking
    fi

    # Hide mouse cursor (if configured)
    if [[ "$HIDE_MOUSE_CURSOR" == "true" ]]; then
        if command -v unclutter &>/dev/null; then
            unclutter --timeout 1 --jitter 2 --hide-on-touch 9>&- &
            UNCLUTTER_PID=$!
            echo "[xiboplayer] Mouse cursor hidden (unclutter, PID $UNCLUTTER_PID)." >&2
        else
            echo "[xiboplayer] WARNING: unclutter not found, cursor will be visible." >&2
            echo "[xiboplayer]   Install: sudo dnf install unclutter" >&2
        fi
    fi

    # Start the local server (serves PWA + proxies CMS)
    start_server || exit 1

    # Resolve browser binary
    local browser_bin
    browser_bin=$(resolve_browser)
    if [[ -z "$browser_bin" ]]; then
        echo "[xiboplayer] ERROR: Browser '$BROWSER' not found." >&2
        echo "[xiboplayer]   Install: sudo dnf install chromium" >&2
        exit 1
    fi
    echo "[xiboplayer]   Binary:  $browser_bin" >&2

    prepare_profile || echo "[xiboplayer] WARNING: could not write the browser preferences." >&2

    # Export Google Geolocation API key for the SDK (if configured)
    if [[ -n "${GOOGLE_GEO_API_KEY:-}" ]]; then
        export GOOGLE_GEO_API_KEY
        echo "[xiboplayer]   Geo API: configured" >&2
    fi

    # Detect and select GPU
    detect_and_select_gpu

    # Build arguments and launch
    build_chromium_args

    echo "[xiboplayer] Launching browser..." >&2

    # In the background, because bash runs a trap only once the foreground command
    # has ended: a browser in the foreground would hold up every stop request.
    "$browser_bin" "${BROWSER_ARGS[@]}" 9>&- &
    BROWSER_PID=$!

    # The browser and the server are useless without each other, so when either one
    # ends, end the other (cleanup) and let systemd start both again.
    local rc=0
    kill -0 "$SRV_PID" 2>/dev/null && wait -n "$BROWSER_PID" "$SRV_PID" || rc=$?
    if kill -0 "$BROWSER_PID" 2>/dev/null; then
        echo "[xiboplayer] Local server exited (status $rc), closing the browser." >&2
    else
        echo "[xiboplayer] Browser exited (status $rc)." >&2
    fi
    exit "$rc"
}

# A script that sources this one (the tests) gets the functions, and nothing starts.
if ! (return 0 2>/dev/null); then
    main "$@"
fi
