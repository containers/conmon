#!/usr/bin/env bats

load test_helper

setup() {
    check_conmon_binary
    check_runtime_binary
    setup_container_env "while [ ! -f /tmp/test.txt ]; do sleep 0.1; done; stty size" "true"
    generate_process_spec "echo 'Hello from exec!' && echo 'Hello there!' > /tmp/test.txt"
}

teardown() {
    cleanup_test_env
}

# Helper function to start conmon, send the control command to it and terminate it.
test_ctl_command() {
    local command="$1"
    start_conmon_with_default_args --log-path "k8s-file:$LOG_PATH" -t
    wait_for_runtime_status "$CTR_ID" running
    local main_conmon_pid=$CONMON_PID

    echo "$command" >"${CTL_PATH}"

    start_conmon_with_default_args \
        --log-path "k8s-file:$LOG_PATH.exec" \
        --exec \
        --exec-process-spec "${BUNDLE_PATH}/process.json"

    wait_for_runtime_status "$CTR_ID" stopped
    # Callers read $LOG_PATH, written by the container's conmon.
    wait_for_conmon_exit "$main_conmon_pid"
}

# Helper function to send the resize command. Fails if the resize command
# triggers the tty resize.
test_resize_command_fail() {
    local command="$1"
    test_ctl_command "$command"

    # Check that the main process noticed the /tmp/test.txt.
    assert_file_exists "$LOG_PATH"
    run cat "$LOG_PATH"
    # No terminal resize - should show default/initial size (0 0)
    # When resize fails, terminal stays at initial size
    assert "${output}" =~ "0 0"
}

# Helper function to send the resize command. Fails if the resize command
# does not trigger the tty resize.
test_resize_command_ok() {
    local command="$1"
    local expected_size="$2"
    test_ctl_command "$command"

    # Check that the main process noticed the /tmp/test.txt.
    assert_file_exists "$LOG_PATH"
    run cat "$LOG_PATH"
    assert "${output}" =~ "$expected_size"
}

@test "ctrl: resize the terminal, negative width and height" {
    test_resize_command_fail "1 -1 -1"
}

@test "ctrl: resize the terminal, not enough variables" {
    test_resize_command_fail "1 2"
}

@test "ctrl: resize the terminal, no variables" {
    test_resize_command_fail "1"
}

@test "ctrl: resize the terminal, too many variables" {
    # This should probably fail, but it works and we want to stay
    # backward compatible.
    test_resize_command_ok "1 2 2 3" "2 2"
}

@test "ctrl: resize the terminal, too long line" {
    # Generate a very long line, longer than conmon's buffer.
    long_line=$(printf '%*s' 65535 '' | tr ' ' "#")
    test_resize_command_fail "1 2 2 $long_line"
}

@test "ctrl: resize the terminal" {
    test_resize_command_ok "1 2 2" "2 2"
}

@test "ctrl: a rejected message does not block the next one" {
    # A rejected line used to stay at the start of conmon's buffer, so it
    # was rejected again on every read and nothing after it was processed.
    test_resize_command_ok $'1 1001 80\n1 2 2' "2 2"
}

@test "ctrl: a rejected message does not block one that comes in a later read" {
    # The two lines arrive in separate reads. The rejected line used to stay
    # at the start of conmon's buffer and the next read was appended behind
    # it, so the valid line was never processed.
    start_conmon_with_default_args --log-path "k8s-file:$LOG_PATH" -t
    wait_for_runtime_status "$CTR_ID" running
    local main_conmon_pid=$CONMON_PID

    printf '1 1001 80\n' >"${CTL_PATH}"
    # Let conmon's main loop consume it before the next write.
    sleep 0.5
    printf '1 2 2\n' >"${CTL_PATH}"

    # Unblock the container so it reports the size it ended up with.
    start_conmon_with_default_args \
        --log-path "k8s-file:$LOG_PATH.exec" \
        --exec \
        --exec-process-spec "${BUNDLE_PATH}/process.json"

    wait_for_runtime_status "$CTR_ID" stopped
    wait_for_conmon_exit "$main_conmon_pid"

    assert_file_exists "$LOG_PATH"
    run cat "$LOG_PATH"
    assert "${output}" =~ "2 2"
    assert "${output}" !~ "0 0"
}

@test "ctrl: a rejected winsz message does not block the next one" {
    start_conmon_with_default_args --log-path "k8s-file:$LOG_PATH" -t
    wait_for_runtime_status "$CTR_ID" running
    local main_conmon_pid=$CONMON_PID

    printf '1001 80\n5 6\n' >"${BUNDLE_PATH}/winsz"

    start_conmon_with_default_args \
        --log-path "k8s-file:$LOG_PATH.exec" \
        --exec \
        --exec-process-spec "${BUNDLE_PATH}/process.json"

    wait_for_runtime_status "$CTR_ID" stopped
    wait_for_conmon_exit "$main_conmon_pid"

    assert_file_exists "$LOG_PATH"
    run cat "$LOG_PATH"
    assert "${output}" =~ "5 6"
    assert "${output}" !~ "0 0"
}

@test "ctrl: partial ctrl record does not corrupt a winsz message" {
    # The ctl and winsz fifos are independent streams. A record that arrives
    # split across two reads on one of them must not be completed with bytes
    # read from the other.
    rm -f /tmp/test.txt

    start_conmon_with_default_args --log-path "k8s-file:$LOG_PATH" -t
    wait_for_runtime_status "$CTR_ID" running
    local main_conmon_pid=$CONMON_PID

    # An incomplete control record: no trailing newline, so conmon has to keep
    # it buffered until the rest of it arrives on the ctl fifo.
    printf '1 3' >"${CTL_PATH}"
    # Let conmon's main loop consume it before the next write.
    sleep 0.5

    # A complete record on the other fifo. If both fifos share one receive
    # buffer, this line is glued to the buffered "1 3" and conmon resizes the
    # terminal to 1x35 instead of 5x6.
    printf '5 6\n' >"${BUNDLE_PATH}/winsz"

    # Unblock the container so it reports the size it ended up with.
    start_conmon_with_default_args \
        --log-path "k8s-file:$LOG_PATH.exec" \
        --exec \
        --exec-process-spec "${BUNDLE_PATH}/process.json"

    wait_for_runtime_status "$CTR_ID" stopped
    wait_for_conmon_exit "$main_conmon_pid"

    assert_file_exists "$LOG_PATH"
    run cat "$LOG_PATH"
    assert "${output}" =~ "5 6"
    if [[ "${output}" =~ "1 35" ]]; then
        die "winsz message was corrupted by the buffered ctl record: ${output}"
    fi
}

@test "ctrl: rotate logs" {
    start_conmon_with_default_args --log-path "k8s-file:$LOG_PATH" -t
    wait_for_runtime_status "$CTR_ID" running
    local main_conmon_pid=$CONMON_PID

    # Remove the log.
    rm -f "$LOG_PATH"
    # The control message should reopen/recreate it.
    echo "2 1 1" >"${CTL_PATH}"

    start_conmon_with_default_args \
        --log-path "k8s-file:$LOG_PATH.exec" \
        --exec \
        --exec-process-spec "${BUNDLE_PATH}/process.json"

    wait_for_runtime_status "$CTR_ID" stopped
    wait_for_conmon_exit "$main_conmon_pid"

    # Check that the log exists now.
    assert_file_exists "$LOG_PATH"
    run cat "$LOG_PATH"
    # No terminal resize - should show default/initial size (0 0)
    assert "${output}" =~ "0 0"
}

@test "ctrl: unknown message 'foo'" {
    test_resize_command_fail "foo"
}

@test "ctrl: unknown message '999'" {
    test_resize_command_fail "999"
}

@test "ctrl: unknown message '999 2 2'" {
    test_resize_command_fail "999 2 2"
}

@test "ctrl: resize with floating point dimensions" {
    test_resize_command_fail "1 10.5 20.3"
}

@test "ctrl: resize with hex numbers" {
    test_resize_command_fail "1 0x10 0x20"
}

@test "ctrl: resize overflow rejected" {
    # Test that values > 65535 are properly rejected
    # This prevents silent wraparound bugs (100000 -> 34464)
    test_resize_command_fail "1 100000 100000"
}

@test "ctrl: resize with leading zeros" {
    test_resize_command_ok "1 0010 0020" "10 20"
}

@test "ctrl: maximum valid size" {
    # Test with maximum valid practical terminal size (1000x1000)
    # This prevents potential DoS from applications allocating large screen buffers
    test_resize_command_ok "1 1000 1000" "1000 1000"
}

@test "ctrl: size exceeding maximum - height too large" {
    # Values above 1000 should be rejected
    test_resize_command_fail "1 1001 1000"
}

@test "ctrl: size exceeding maximum - width too large" {
    # Values above 1000 should be rejected
    test_resize_command_fail "1 1000 1001"
}

@test "ctrl: size exceeding maximum - both too large" {
    # Values above 1000 should be rejected
    test_resize_command_fail "1 65535 65535"
}

@test "ctrl: rotate logs with --log-rotate" {
    setup_container_env "echo 'before rotation'; while [ ! -f /tmp/test.txt ]; do sleep 0.1; done; echo 'after rotation'" "true"
    generate_process_spec "echo 'Hello from exec!' && echo 'Hello there!' > /tmp/test.txt"
    start_conmon_with_default_args \
        --log-path "k8s-file:$LOG_PATH" \
        -t \
        --log-rotate
    wait_for_runtime_status "$CTR_ID" running
    local main_conmon_pid=$CONMON_PID

    # The container being up does not mean its first line has been logged
    # yet, and rotating before it is written leaves it in the new log rather
    # than the rotated one, which is what the test checks for below.
    wait_for_log_line "$LOG_PATH" "before rotation"

    # The control message should rotate the log
    echo "2 1 1" >"${CTL_PATH}"

    run_conmon_with_default_args \
        --log-path "k8s-file:$LOG_PATH.exec" \
        --exec \
        --exec-process-spec "${BUNDLE_PATH}/process.json"
    # $LOG_PATH and $LOG_PATH.1, read below, are the main conmon's.
    wait_for_conmon_exit "$main_conmon_pid"

    assert_file_exists "$LOG_PATH.exec"
    run cat "$LOG_PATH.exec"
    assert "${output}" =~ "Hello from exec!"

    assert_file_exists "$LOG_PATH.1"
    run cat "$LOG_PATH.1"
    assert "${output}" =~ "before rotation"

    assert_file_exists "$LOG_PATH"
    run cat "$LOG_PATH"
    assert "${output}" =~ "after rotation"
}
