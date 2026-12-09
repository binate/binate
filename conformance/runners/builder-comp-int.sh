#!/bin/sh
# Runner: builder-comp-int — builder-comp compiles cmd/bni → binary, binary interprets test.bn via bytecode VM.
. "$BINATE_DIR/scripts/lib/build-compilers.sh"

runner_setup() { build_interp_boot_comp; }

# BNI_PASS_FLAGS (set by build_interp; see _set_bni_pass_flags) is word-split on
# purpose: it holds the -fno-<pass> flags when BNI_NO_PASSES=1, else nothing.
# shellcheck disable=SC2086
runner_exec() {
    _rc=0
    bn="$1"; root="$2"
    root2="$(conf_root2 "$root")"
    if [ -n "$root" ]; then
        "$COMPILED_INTERP" ${CONF_CHECK_NIL:+--check-nil} $BNI_PASS_FLAGS -I "$("$BINATE_DIR/scripts/binate-paths.sh" --iface --base "$BINATE_DIR" --prepend "$root" ${root2:+--prepend "$root2"})" -L "$("$BINATE_DIR/scripts/binate-paths.sh" --impl --base "$BINATE_DIR" --prepend "$root" ${root2:+--prepend "$root2"})" -main-file "$bn" 2>&1; _rc=$?
    else
        "$COMPILED_INTERP" ${CONF_CHECK_NIL:+--check-nil} $BNI_PASS_FLAGS -I "$("$BINATE_DIR/scripts/binate-paths.sh" --iface --base "$BINATE_DIR")" -L "$("$BINATE_DIR/scripts/binate-paths.sh" --impl --base "$BINATE_DIR")" -main-file "$bn" 2>&1; _rc=$?
    fi
    return $_rc
}

runner_cleanup() { cleanup_compilers; }
