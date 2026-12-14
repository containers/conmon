#!/usr/bin/env bats

load test_helper

setup_file() {
    if [[ $(uname -s) != Linux ]]; then
        skip "pty window sizes require Linux"
    fi
    local source_dir
    source_dir="$(dirname "$BATS_TEST_DIRNAME")"
    # Deliberately compile the production C code, not a copy of it.
    # shellcheck disable=SC2046
    "${CC:-cc}" -std=c99 -Wall -Wextra -Werror \
        $(pkg-config --cflags glib-2.0) \
        "$BATS_TEST_DIRNAME/winsz_resize.c" \
        "$source_dir/src/globals.c" "$source_dir/src/utils.c" \
        -o "$BATS_FILE_TMPDIR/winsz-resize" $(pkg-config --libs glib-2.0)
}

@test "ctrl: resizing the terminal does not set a pixel size" {
    # The pixel sizes of a struct winsize are not part of a resize message.
    # They must reach the terminal as zero, whatever the stack held before.
    run "$BATS_FILE_TMPDIR/winsz-resize"
    assert_success
    assert "${output}" =~ "rows=24 cols=80 xpixel=0 ypixel=0"
}
