#!/bin/sh
# Runner: builder-comp — current-tree cmd/bnc (compiled via the BUILDER
# during runner_setup → GEN1_COMPILER) compiles each test.bn to a
# native binary.  The "comp" link is always current-tree cmd/bnc,
# regardless of which bnc-X.Y.Z BUILDER_VERSION is pinned.
. "$BINATE_DIR/scripts/lib/build-compilers.sh"

runner_setup() { build_gen1; }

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
    compile_out=$("$GEN1_COMPILER" -I "$("$BINATE_DIR/scripts/binate-paths.sh" --iface --base "$BINATE_DIR" --prepend "$compile_root" ${root2:+--prepend "$root2"})" -L "$("$BINATE_DIR/scripts/binate-paths.sh" --impl --base "$BINATE_DIR" --prepend "$compile_root" ${root2:+--prepend "$root2"})" \
        --build-dir "$bdir" $BINATE_FLAGS -o "$tmpbin" "$bn" 2>&1) || true
    if [ -x "$tmpbin" ]; then
        "$tmpbin" 2>&1; _rc=$?
    else
        echo "COMPILE_ERROR: $compile_out"
        _rc=1
    fi
    rm -f "$tmpbin"
    rm -rf "$bdir"
    return $_rc
}

runner_cleanup() { cleanup_compilers; }
