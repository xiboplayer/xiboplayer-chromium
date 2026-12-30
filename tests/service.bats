#!/usr/bin/env bats
# The systemd user unit.

UNIT="$BATS_TEST_DIRNAME/../xiboplayer/xiboplayer-chromium.service"

@test "the unit never gives up restarting" {
    grep -qx 'StartLimitIntervalSec=0' "$UNIT"
    grep -qx 'Restart=always' "$UNIT"
}

@test "the unit gives the launcher more time to stop than it needs" {
    local unit_timeout launcher_total
    unit_timeout=$(sed -n 's/^TimeoutStopSec=//p' "$UNIT")
    launcher_total=$(( $(sed -nE 's/^ +stop_child .* ([0-9]+)$/\1/p' "$BATS_TEST_DIRNAME/../xiboplayer/launch-kiosk.sh" | paste -sd+) ))
    (( launcher_total > 0 && launcher_total < unit_timeout ))
}
