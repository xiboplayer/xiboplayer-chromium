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
    grep -qF '%systemd_user_postun_with_restart %{name}.service' "$REPO/xiboplayer-chromium.spec"
}
