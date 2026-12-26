#!/usr/bin/env bats

load test_helper

setup() {
    check_conmon_binary
    check_runtime_binary
    setup_container_env "cat && echo 'Container stopped!'"
    ATTACH_CLIENT_PID=""
}

teardown() {
    if [[ -n "${ATTACH_CLIENT_PID:-}" ]]; then
        kill "$ATTACH_CLIENT_PID" 2>/dev/null || true
        wait "$ATTACH_CLIENT_PID" 2>/dev/null || true
    fi
    cleanup_test_env
}

@test "attach: attach to container and send string to stdin" {
    start_conmon_with_default_args --log-path "k8s-file:$LOG_PATH" --stdin
    wait_for_runtime_status "$CTR_ID" running
    echo "Hello there!" | socat STDIN "UNIX:${ATTACH_PATH},socktype=5"

    # Check that log file was created
    assert_file_exists "$LOG_PATH"
    run cat "$LOG_PATH"
    assert "${output}" =~ "Hello there!" "'Hello there!' found in the log"
    assert "${output}" =~ "Container stopped!" "'Container stopped!' found in the log"

    assert_file_not_exists "$ATTACH_PATH"
}

@test "attach: container finishes immediately without --stdin" {
    # Pipe is closed without --stdin, so `/cat` does not hang indefinitely, but finishes.
    start_conmon_with_default_args --log-path "k8s-file:$LOG_PATH"
    wait_for_runtime_status "$CTR_ID" stopped
    # The container being stopped does not mean conmon is done writing its
    # output to the log; wait for conmon to exit before reading the log.
    wait_for_conmon_exit "$CONMON_PID"

    # Check that log file was created
    assert_file_exists "$LOG_PATH"
    run cat "$LOG_PATH"
    assert "${output}" =~ "Container stopped!" "'Container stopped!' found in the log"
}

@test "attach: unix socket remains open with --leave-stdin-open" {
    start_conmon_with_default_args --log-path "k8s-file:$LOG_PATH" --stdin --leave-stdin-open
    wait_for_runtime_status "$CTR_ID" running
    echo "Hello there!" | socat STDIN "UNIX:${ATTACH_PATH},socktype=5"

    # Check that log file was created
    assert_file_exists "$LOG_PATH"
    run cat "$LOG_PATH"
    assert "${output}" =~ "Hello there!" "'Hello there!' found in the log"
    assert "${output}" !~ "Container stopped!" "'Container stopped!' not found in the log"

    assert_file_exists "$ATTACH_PATH"
    echo "Hello there again!" | socat STDIN "UNIX:${ATTACH_PATH},socktype=5"
    run cat "$LOG_PATH"
    assert "${output}" =~ "Hello there again!" "'Hello there again!' found in the log"
    assert "${output}" !~ "Container stopped!" "'Container stopped!' not found in the log"
}

@test "attach: stdin backpressure does not produce a warning" {
    skip_if_no_journald

    create_test_script "slow_stdin.sh" '#!/bin/sh
sleep 2
wc -c'
    update_container_args "/slow_stdin.sh"

    start_conmon_with_default_args --log-path "k8s-file:$LOG_PATH" --stdin
    wait_for_runtime_status "$CTR_ID" running

    # Keep the container stdin pipe full while its reader is sleeping.
    head -c 1048576 /dev/zero | socat -u STDIN "UNIX:${ATTACH_PATH},socktype=5"

    wait_for_runtime_status "$CTR_ID" stopped
    wait_for_conmon_exit "$CONMON_PID"
    sleep 1 # Give journald time to process the final messages.

    # The delayed reader must count every byte: on EAGAIN the write is
    # retried and no input may be lost.
    run cat "$LOG_PATH"
    assert "${output}" =~ "F 1048576$" "all input bytes reached the container"

    # The negative check is only meaningful if the journal actually
    # contains conmon output for this run.
    local journal_output
    journal_output=$(get_conmon_journal_output "$CONMON_PID")
    [ -n "$journal_output" ] || die "no journal output for conmon $CONMON_PID"
    assert "$journal_output" !~ "Failed to write to fd container stdin"
}

@test "attach: a client that does not read does not block conmon" {
    # The container writes continuously for a while, so the client is
    # connected while output is flowing, and writes more than the socket
    # buffers can hold. The client never reads what conmon sends to it.
    # Conmon must not get stuck writing to that client: it has to keep
    # logging the container output and to exit when the container is gone.
    # shellcheck disable=SC2016
    create_test_script "slow_output.sh" '#!/bin/sh
i=0
while [ "$i" -lt 10 ]; do
    j=0
    while [ "$j" -lt 1000 ]; do
        echo "linea de salida del contenedor"
        j=$((j + 1))
    done
    sleep 1
    i=$((i + 1))
done'
    update_container_args "/slow_output.sh"

    start_conmon_with_default_args --log-path "k8s-file:$LOG_PATH"
    wait_for_runtime_status "$CTR_ID" running

    # A client that connects and never reads what conmon sends to it.
    # nofork makes socat exec sleep directly, so killing the pid closes
    # the socket; the redirection keeps it from holding the test's output.
    socat "UNIX-CONNECT:${ATTACH_PATH},socktype=5" EXEC:'sleep 300',nofork >/dev/null 2>&1 &
    ATTACH_CLIENT_PID=$!

    wait_for_runtime_status "$CTR_ID" stopped
    # Conmon must not be stuck writing to the client that does not read.
    wait_for_conmon_exit "$CONMON_PID"

    # The container output was logged, even though the client did not read it.
    assert_file_exists "$LOG_PATH"
    run cat "$LOG_PATH"
    assert "${output}" =~ "linea de salida del contenedor" "'linea de salida del contenedor' found in the log"
}

# Prints the CPU time, user and system, that a process has used so far.
_cpu_ticks() {
    sed 's/.*) //' "/proc/$1/stat" | awk '{ print $12 + $13 }'
}

@test "attach: conmon keeps reading from a client after the container closed its stdin" {
    # The stdin of the fake container is /dev/null, so nobody has the read
    # side of the stdin pipe open and every write to it fails with EPIPE.
    local fake_runtime
    fake_runtime=$(create_fake_runtime)

    "$CONMON_BINARY" \
        --cid "$CTR_ID" \
        --cuuid "$CTR_ID" \
        --runtime "$fake_runtime" \
        --bundle "$BUNDLE_PATH" \
        --socket-dir-path "$SOCKET_PATH" \
        --container-pidfile "$TEST_TMPDIR/container-pidfile" \
        --conmon-pidfile "$TEST_TMPDIR/conmon-pidfile" \
        --log-path "k8s-file:$LOG_PATH" \
        --stdin
    retry 10 0.1 test -s "$TEST_TMPDIR/container-pidfile" ||
        die "timed out waiting for the fake container"

    # This is more than the socket buffers can hold, so socat only finishes
    # if conmon reads it all, rather than retry the first write forever.
    run timeout 10s socat -u "SYSTEM:head -c 1048576 /dev/zero" "UNIX-CONNECT:${ATTACH_PATH},socktype=5"

    # With nothing left to do, conmon must be idle, not busy retrying.
    local conmon_pid ticks_before ticks_after
    conmon_pid=$(cat "$TEST_TMPDIR/conmon-pidfile")
    ticks_before=$(_cpu_ticks "$conmon_pid")
    sleep 1
    ticks_after=$(_cpu_ticks "$conmon_pid")

    kill "$(cat "$TEST_TMPDIR/container-pidfile")"
    wait_for_conmon_exit "$conmon_pid"
    assert "$status" -eq 0 "conmon read everything the client sent"
    assert "$((ticks_after - ticks_before))" -lt "$(($(getconf CLK_TCK) / 2))" "CPU ticks conmon used in 1s"
}
