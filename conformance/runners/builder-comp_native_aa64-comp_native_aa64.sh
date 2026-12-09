#!/bin/sh
# Runner: builder-comp_native_aa64-comp_native_aa64 — the BUILDER builds bnc
# with --backend native (cmd/bnc's main module emitted via the native
# aarch64 path; deps still go through LLVM as in compileMainNative's
# hybrid).  That native bnc binary then compiles each conformance test
# with --backend native.  macOS/Apple Silicon only.
#
# Why build native bnc up front: native EmitObject is the dominant
# compile cost, so emitting bnc's own main module natively once (in
# runner_setup) and reusing that binary across every test amortises
# that cost rather than paying it per test.
. "$BINATE_DIR/scripts/lib/build-compilers.sh"

runner_setup() { build_bnc_native_aa64; }

runner_exec() {
    _rc=0
    bn="$1"
    root="$2"
    root2="$(conf_root2 "$root")"
    name="$(basename "$bn" .bn)"
    tmpbin="$(mktemp "${TMPDIR:-/tmp}/binate_conform_${name}_XXXXXX")"
    bdir="$(mktemp -d "${TMPDIR:-/tmp}/binate_build_XXXXXX")"
    compile_root="$BINATE_DIR"
    if [ -n "$root" ]; then
        compile_root="$root"
    fi
    compile_out=$("$BNC_NATIVE" -I "$("$BINATE_DIR/scripts/binate-paths.sh" --iface --base "$BINATE_DIR" --prepend "$compile_root" ${root2:+--prepend "$root2"})" -L "$("$BINATE_DIR/scripts/binate-paths.sh" --impl --base "$BINATE_DIR" --prepend "$compile_root" ${root2:+--prepend "$root2"})" --build-dir "$bdir" -backend native $BINATE_FLAGS -o "$tmpbin" "$bn" 2>&1) || true
    if [ -x "$tmpbin" ]; then
        # Cap wall-clock via timeout(1) so a runaway test (e.g. a
        # codegen bug that yields an infinite loop) doesn't wedge the
        # sweep.  10s matches every other native runner; a tighter cap
        # (3s) spuriously times out a correct binary (empty output) when
        # the full parallel sweep saturates the host.
        if command -v timeout >/dev/null 2>&1; then
            timeout 10 "$tmpbin" 2>&1; _rc=$?
        elif command -v gtimeout >/dev/null 2>&1; then
            gtimeout 10 "$tmpbin" 2>&1; _rc=$?
        else
            "$tmpbin" 2>&1; _rc=$?
        fi
    else
        echo "COMPILE_ERROR: $compile_out"
        _rc=1
    fi
    rm -f "$tmpbin"
    rm -rf "$bdir"
    return $_rc
}

runner_cleanup() { cleanup_compilers; }
