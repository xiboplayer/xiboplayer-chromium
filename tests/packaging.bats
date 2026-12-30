#!/usr/bin/env bats
# What the packages do on the machine they are installed on.

load helpers

setup() { harness_setup; }
teardown() { harness_teardown; }

# The part of the DEB postinst that this repo adds, with systemctl stubbed.
run_postinst() {
    cat > "$W/bin/systemctl" <<'SH'
#!/bin/sh
echo "systemctl $*" >> "$W/tools.log"
case "$1" in list-units) echo "user@1000.service loaded active running User Manager for UID 1000" ;; esac
SH
    chmod +x "$W/bin/systemctl"
    sed -n "/DEBIAN\/postinst\" << 'EOF'$/,/^EOF$/{//!p}" "$REPO/build-deb.sh" > "$W/postinst"
    [[ -s "$W/postinst" ]]
    touch "$W/tools.log"
    sh -e "$W/postinst" "$@"
}

@test "DEB: an upgrade restarts the running players" {
    [[ -d /run/systemd/system ]] || skip "needs a systemd host"
    run_postinst configure 0.7.23-1
    grep -q "^systemctl --user -M 1000@ daemon-reload" "$W/tools.log"
    grep -q "^systemctl --user -M 1000@ .*try-restart xiboplayer-chromium.service" "$W/tools.log"
}

@test "DEB: a first install does not touch any service" {
    run_postinst configure ""
    absent systemctl "$W/tools.log"
}

@test "RPM: an upgrade restarts the running players" {
    # %postun would run from the old package
    sed -n '/^%posttrans/,/^%postun/p' "$REPO/xiboplayer-chromium.spec" |
        grep -qF 'systemd-update-helper mark-restart-user-units %{name}.service'
}

@test "the lock file covers the server's dependencies and both builds use it" {
    local server="$REPO/xiboplayer/server"
    # Names only: a release bumps the @xiboplayer versions before it can update the lock.
    [[ "$(jq -c '.dependencies | keys' "$server/package.json")" == "$(jq -c '.packages[""].dependencies | keys' "$server/package-lock.json")" ]]
    grep -q "server/package-lock.json" "$REPO/build-rpm.sh"
    grep -q "server/package-lock.json" "$REPO/build-deb.sh"
}

@test "server.js only imports packages that package.json lists" {
    local name
    for name in $(grep -oE "import\('@xiboplayer/[a-z]+" "$REPO/xiboplayer/server/server.js" | cut -d"'" -f2); do
        jq -e --arg name "$name" '.dependencies[$name]' "$REPO/xiboplayer/server/package.json"
    done
}
