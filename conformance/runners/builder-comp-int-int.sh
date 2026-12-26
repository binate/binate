#!/bin/sh
# Runner: builder-comp-int-int -- the compiled bni (the outer VM) runs cmd/bni from source
# (the inner VM), which loads and runs the test program.
#
# Loading cmd/bni into the outer VM is nearly all of a test's time here, and the same for
# every test, so the outer bni loads it once per run as a server (`bni --serve`) and runs
# it once per test in a forked child: runner_exec writes the test's request (its output
# file, then the inner bni's arguments, tab-separated) to the server's request FIFO and
# reads the reply (the output file, a tab, the exit code or `signal <n>`) from its reply
# FIFO -- descriptors 3 and 4, opened in runner_setup and inherited by the subshell
# run.sh calls runner_exec in.  A reply names its request's output file, so a reply left
# by a request whose reader was gone is skipped.  Each test runs in its own copy of the
# loaded process, as a fresh one would.
#
# Without a live server -- it failed to start or died -- or when the server could not
# run a request (a fork that failed), a test runs as its own process, the outer bni
# loading cmd/bni for it.  So does every test when run.sh guards each one
# (CONF_MAX_RSS_MB / CONF_MAX_SECONDS): the guard watches the test's own processes.
#
# The server starts as a background job, which ignores SIGINT and SIGQUIT, as do the
# children it forks; so an interrupt runs runner_cleanup, which stops the server and any
# test it is running.
. "$BINATE_DIR/scripts/lib/build-compilers.sh"

SERVE_DIR=""
SERVE_PID=""

runner_setup() {
    build_interp_boot_comp
    [ -n "${CONF_MAX_RSS_MB:-}${CONF_MAX_SECONDS:-}" ] && return 0
    SERVE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/binate_serve_XXXXXX")"
    if ! mkfifo "$SERVE_DIR/req" "$SERVE_DIR/rep"; then
        rm -rf "$SERVE_DIR"
        SERVE_DIR=""
        return 0
    fi
    "$COMPILED_INTERP" --serve \
        -I "$("$BINATE_DIR/scripts/binate-paths.sh" --iface --base "$BINATE_DIR")" \
        -L "$("$BINATE_DIR/scripts/binate-paths.sh" --impl --base "$BINATE_DIR")" \
        -main-dir "$BINATE_DIR/cmd/bni" < "$SERVE_DIR/req" > "$SERVE_DIR/rep" 2> "$SERVE_DIR/log" &
    SERVE_PID=$!
    trap 'runner_cleanup; exit 130' INT QUIT
    exec 3> "$SERVE_DIR/req"
    exec 4< "$SERVE_DIR/rep"
}

# test_paths <--iface|--impl> <root> <root2>: the search path, the test's own roots first.
test_paths() {
    if [ -n "$3" ]; then
        "$BINATE_DIR/scripts/binate-paths.sh" "$1" --base "$BINATE_DIR" --prepend "$2" --prepend "$3"
    elif [ -n "$2" ]; then
        "$BINATE_DIR/scripts/binate-paths.sh" "$1" --base "$BINATE_DIR" --prepend "$2"
    else
        "$BINATE_DIR/scripts/binate-paths.sh" "$1" --base "$BINATE_DIR"
    fi
}

# inner_args <bn> <root>: the inner bni's arguments for the test, one per line, written
# with printf (echo would read backslashes).  Its callers split the output at newlines
# alone, with globbing off, so it expands nothing unquoted.
inner_args() {
    _root2="$(conf_root2 "$2")"
    if [ -n "${CONF_CHECK_NIL:-}" ]; then printf '%s\n' "--check-nil"; fi
    # The INNER bni resolves the test program's imports, so it needs the core +
    # stdlib search roots, with the test's own roots prepended.
    printf '%s\n' "-I"
    test_paths --iface "$2" "$_root2"
    printf '%s\n' "-L"
    test_paths --impl "$2" "$_root2"
    printf '%s\n' "-main-file" "$1"
}

# serve_exec <bn> <root>: runs the test through the server, printing its output and
# returning its status; it sets _fallback instead when the server could not run it.
serve_exec() {
    out="$(mktemp "$SERVE_DIR/out_XXXXXX")"
    req="$out"
    _tab="$(printf '\t')"
    _oldifs="$IFS"
    IFS='
'
    set -f
    for a in $(inner_args "$1" "$2"); do req="$req$_tab$a"; done
    set +f
    IFS="$_oldifs"
    printf '%s\n' "$req" >&3
    while IFS="$_tab" read -r got result <&4; do
        [ "$got" = "$out" ] || continue
        case "$result" in
            "signal "*) cat "$out"; rm -f "$out"; return $((128 + ${result#signal })) ;;
            *[!0-9]*|"") rm -f "$out"; _fallback=1; return 0 ;;
            *) cat "$out"; rm -f "$out"; return "$result" ;;
        esac
    done
    rm -f "$out"
    echo "runner: bni --serve ended before replying:"
    cat "$SERVE_DIR/log"
    return 125
}

runner_exec() {
    bn="$1"; root="$2"
    if [ -n "$SERVE_PID" ] && kill -0 "$SERVE_PID" 2>/dev/null; then
        _rc=0
        _fallback=""
        serve_exec "$bn" "$root" || _rc=$?
        [ -z "$_fallback" ] && return "$_rc"
    fi
    _rc=0
    _oldifs="$IFS"
    IFS='
'
    set -f
    # shellcheck disable=SC2046
    "$COMPILED_INTERP" -I "$("$BINATE_DIR/scripts/binate-paths.sh" --iface --base "$BINATE_DIR")" \
        -L "$("$BINATE_DIR/scripts/binate-paths.sh" --impl --base "$BINATE_DIR")" \
        -main-dir "$BINATE_DIR/cmd/bni" -- $(inner_args "$bn" "$root") 2>&1 || _rc=$?
    set +f
    IFS="$_oldifs"
    return $_rc
}

runner_cleanup() {
    if [ -n "$SERVE_PID" ]; then
        exec 3>&-
        # A test still running (an interrupt) is the server's child: stop it and the
        # server, which ignore SIGINT, with SIGTERM.
        if command -v pkill > /dev/null 2>&1; then pkill -TERM -P "$SERVE_PID" 2>/dev/null; fi
        kill -TERM "$SERVE_PID" 2>/dev/null
        wait "$SERVE_PID" 2>/dev/null
        exec 4<&-
        SERVE_PID=""
    fi
    [ -n "$SERVE_DIR" ] && rm -rf "$SERVE_DIR"
    SERVE_DIR=""
    cleanup_compilers
}
