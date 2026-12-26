#!/bin/sh
# e2e/descriptor-dead-strip.sh — a program keeps no package descriptor it does not use.
# Every package emits a reflect.Package descriptor (`__pkg_info`) and the table nodes it
# lists, which reference the package's exported functions, globals and vtables; bnc links
# with dead-stripping (-dead_strip on Mach-O, --gc-sections on ELF), so a program that
# never calls a package's `__Package()` must keep none of them.  The program's satisfaction
# graph (`__pkg_satfrag`, live from its init) names each package instead of pointing at its
# descriptor, so the graph keeps no descriptor alive.
#
# Checks hello programs on the LLVM backend, and on macOS also the native one (Mach-O
# strips by symbol; the native ELF objects put a package's data in one section, which
# --gc-sections cannot split, so they are not checked).
#
# Exit 0 on full pass; non-zero with diagnostics on failure.

set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BINATE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/binate_e2e_dstrip.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

BNC="$TMP/bnc"
if ! "$BINATE_DIR/scripts/build-bnc.sh" -o "$BNC" > "$TMP/build.log" 2>&1; then
    echo "FAIL: could not build bnc" >&2
    cat "$TMP/build.log" >&2
    exit 1
fi

cat > "$TMP/hello.bn" <<'EOF'
package "main"

import "pkg/builtins/testing"
import "pkg/std/strings"

func main() {
	var b @strings.Builder = strings.NewBuilder()
	b.Write("hello")
	testing.Println(b.String())
}
EOF

IFACES="$("$BINATE_DIR/scripts/binate-paths.sh" --iface --base "$BINATE_DIR")"
IMPLS="$("$BINATE_DIR/scripts/binate-paths.sh" --impl --base "$BINATE_DIR")"
backends="llvm"
[ "$(uname -s)" = Darwin ] && backends="llvm native"
PASSES=0
FAILS=0
for be in $backends; do
    prog="$TMP/hello-$be"
    if ! "$BNC" --backend "$be" -I "$IFACES" -L "$IMPLS" -o "$prog" "$TMP/hello.bn" > "$TMP/$be.log" 2>&1; then
        echo "FAIL: $be: compile"
        cat "$TMP/$be.log"
        FAILS=$((FAILS + 1))
        continue
    fi
    out="$("$prog")"
    kept="$(nm "$prog" 2>/dev/null | grep -c '__pkg_info' || true)"
    if [ "$out" = "hello" ] && [ "$kept" = "0" ]; then
        echo "PASS: $be: hello runs and keeps no package descriptor"
        PASSES=$((PASSES + 1))
    else
        echo "FAIL: $be: output '$out', $kept descriptor symbol(s) kept:"
        nm "$prog" 2>/dev/null | grep '__pkg_info' | head -5
        FAILS=$((FAILS + 1))
    fi
done

echo "=== Summary: $PASSES passed, $FAILS failed ==="
[ "$FAILS" -eq 0 ]
