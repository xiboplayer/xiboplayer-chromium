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
