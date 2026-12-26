#!/bin/sh
# e2e/injected-set-reach.sh — a host's injected set must take each native package it
# reaches whose code asserts an interface (interp.New).  The VM binds a native package's
# interface identity markers only through the descriptors it injects, so a reached,
# non-injected package that asserts an interface would miss its assertions on boxes the
# VM made; New walks the linked package graph from the set and fails naming the package.
#
# The host injects pkg/binate/irbuild, which imports pkg/std/fmt, the one package it
# reaches that asserts an interface: alone, New fails naming pkg/std/fmt; with fmt in
# the set, New succeeds.  Gen1 (the current tree's bnc) compiles the host.
#
# Exit 0 on full pass; non-zero with diagnostics on failure.

set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BINATE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

. "$BINATE_DIR/scripts/lib/build-compilers.sh"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/binate_e2e_reach.XXXXXX")"
trap 'rm -rf "$TMP"; cleanup_compilers' EXIT

HOST_DIR="$TMP/host"
BUILD_DIR="$TMP/build"
mkdir -p "$HOST_DIR" "$BUILD_DIR"

cat > "$HOST_DIR/host.bn" <<'EOF'
package "main"

import "pkg/binate/interp"
import "pkg/binate/irbuild"
import "pkg/builtins/reflect"
import "pkg/std/fmt"
import "pkg/std/os"

// main injects irbuild alone, or with an argument irbuild and fmt.
func main() {
	var set @[]@reflect.Package = make_slice(@reflect.Package, 1)
	set[0] = irbuild.__Package()
	if len(os.Args()) > 1 {
		set = make_slice(@reflect.Package, 2)
		set[0] = irbuild.__Package()
		set[1] = fmt.__Package()
	}
	var it @interp.Interp = interp.New(8 * 1024 * 1024, set)
	_ = it
	fmt.Println("New took the set")
}
EOF

build_gen1
IFACES="$("$BINATE_DIR/scripts/binate-paths.sh" --iface --base "$BINATE_DIR")"
IMPLS="$("$BINATE_DIR/scripts/binate-paths.sh" --impl --base "$BINATE_DIR")"
HOST_BIN="$TMP/host-bin"
echo "Building the injecting host..."
build_out=$("$GEN1_COMPILER" -I "$IFACES" -L "$IMPLS" \
    --build-dir "$BUILD_DIR" -o "$HOST_BIN" "$HOST_DIR" 2>&1) || true
if [ ! -x "$HOST_BIN" ]; then
    echo "FAIL: host build"
    echo "$build_out"
    exit 1
fi

PASSES=0
FAILS=0

rc=0
out=$("$HOST_BIN" 2>&1) || rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -q \
        'interp.New: package pkg/std/fmt is linked into the host and reached from the packages it injects'; then
    echo "PASS: irbuild alone is refused, naming pkg/std/fmt"
    PASSES=$((PASSES + 1))
else
    echo "FAIL: irbuild alone (exit $rc):"
    printf '%s\n' "$out" | head -5
    FAILS=$((FAILS + 1))
fi

rc=0
out=$("$HOST_BIN" with-fmt 2>&1) || rc=$?
if [ "$rc" -eq 0 ] && [ "$out" = "New took the set" ]; then
    echo "PASS: irbuild with fmt is taken"
    PASSES=$((PASSES + 1))
else
    echo "FAIL: irbuild with fmt (exit $rc):"
    printf '%s\n' "$out" | head -5
    FAILS=$((FAILS + 1))
fi

echo "=== Summary: $PASSES passed, $FAILS failed ==="
[ "$FAILS" -eq 0 ]
