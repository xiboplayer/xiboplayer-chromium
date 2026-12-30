#!/usr/bin/env bats
# configs/clean.sh and configs/apply.sh, on made-up profiles in a temporary directory.

load helpers

setup() {
    harness_setup
    # Chromium keeps the profile in Default/, Electron at the top level.
    make_profile "$XDG_DATA_HOME/xiboplayer/chromium/Default"
    make_profile "$XDG_DATA_HOME/xiboplayer/electron"
    mkdir -p "$XDG_DATA_HOME/xiboplayer/shared/cache/cms/media" "$XDG_CONFIG_HOME/xiboplayer/electron"
    touch "$XDG_DATA_HOME/xiboplayer/chromium/Local State"
}
teardown() { harness_teardown; }

make_profile() {
    local dir
    for dir in "Local Storage" IndexedDB "Service Worker/CacheStorage" "Service Worker/ScriptCache" Cache "Code Cache" GPUCache; do
        mkdir -p "$1/$dir"
        touch "$1/$dir/file"
    done
    touch "$1/Preferences"
}

identity_kept() { [[ -e "$1/Local Storage/file" && -e "$1/IndexedDB/file" ]]; }

@test "clean full keeps the display identity (Chromium)" {
    "$REPO/configs/clean.sh" chromium full
    identity_kept "$PROFILE/Default"
    [[ "$(ls "$PROFILE")" == Default ]]
    [[ "$(ls "$PROFILE/Default")" == $'IndexedDB\nLocal Storage' ]]
}

@test "clean full keeps the display identity (Electron)" {
    "$REPO/configs/clean.sh" electron full
    [[ "$(ls "$XDG_DATA_HOME/xiboplayer/electron")" == $'IndexedDB\nLocal Storage' ]]
    identity_kept "$XDG_DATA_HOME/xiboplayer/electron"
}

@test "clean full keeps the display identity with a trailing slash and odd directory names" {
    "$REPO/configs/clean.sh" chromium/ full
    identity_kept "$PROFILE/Default"

    export XDG_DATA_HOME="$W/data [1]*"
    mkdir -p "$XDG_DATA_HOME/xiboplayer"
    mv "$PROFILE" "$XDG_DATA_HOME/xiboplayer/chromium"
    "$REPO/configs/clean.sh" chromium full
    identity_kept "$XDG_DATA_HOME/xiboplayer/chromium/Default"
}

@test "clean refuses anything that is not an instance name" {
    local name level
    for name in "" . .. ../xiboplayer chromium/Default chromium// /chromium; do
        for level in content full nuke; do
            run "$REPO/configs/clean.sh" "$name" "$level"
            [[ "$status" -eq 1 ]]
        done
    done
    identity_kept "$PROFILE/Default"
    identity_kept "$XDG_DATA_HOME/xiboplayer/electron"
    [[ -d "$XDG_DATA_HOME/xiboplayer/shared/cache/cms/media" ]]
}

@test "clean browser removes the caches and keeps the rest (both layouts)" {
    local dir player
    for player in chromium electron; do
        dir="$XDG_DATA_HOME/xiboplayer/$player"
        [[ "$player" == chromium ]] && dir="$dir/Default"
        "$REPO/configs/clean.sh" "$player" browser
        identity_kept "$dir"
        [[ -e "$dir/Preferences" && -e "$dir/Service Worker/ScriptCache" ]]
        [[ ! -e "$dir/Cache" && ! -e "$dir/Code Cache" && ! -e "$dir/GPUCache" ]]
        [[ ! -e "$dir/Service Worker/CacheStorage" ]]
    done
}

@test "clean nuke removes the profile" {
    "$REPO/configs/clean.sh" chromium nuke
    [[ ! -e "$PROFILE" ]]
}

@test "applying a template keeps the display identity" {
    "$REPO/configs/apply.sh" chromium-kiosk chromium CMS_URL=https://cms.invalid CMS_KEY=key DISPLAY_NAME=test
    identity_kept "$PROFILE/Default"
    [[ "$(jq -r .cmsUrl "$CONFIG")" == https://cms.invalid ]]
}

@test "an applied configuration is readable by its owner only" {
    "$REPO/configs/apply.sh" chromium-kiosk chromium CMS_URL=https://cms.invalid CMS_KEY=key DISPLAY_NAME=test
    [[ "$(stat -c %a "$CONFIG")" == 600 ]]
}
