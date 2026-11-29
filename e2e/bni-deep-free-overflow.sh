#!/bin/sh
# e2e/bni-deep-free-overflow.sh — Releasing a structure nested deeper than the VM's stack
# can hold stops bni with a fatal fault that names the cause.  A destructor runs in a cleanup
# context, so its frames may use the stack's red zone, and a fault in it is fatal: the release
# it belongs to is half done, and unwinding from there would leave the managed heap corrupt.
# Releasing the head of a chain of 300,000 managed-slices runs one destructor frame per link,
# which outgrows the red zone too.  bni must print "recoverable fault raised during cleanup
# (destructor/copy/pad), fatal: runtime error: stack overflow" and exit non-zero, after what
# the program printed before the release and before anything it would print after it.
#
# A unit test cannot check this: the fault ends the process.
#
# bni is built from source (scripts/build-bni.sh).
#
# Exit 0 on full pass; non-zero with diagnostics on any mismatch.

set -u

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BINATE_DIR="$(dirname "$SCRIPT_DIR")"
PATHS="$BINATE_DIR/scripts/binate-paths.sh"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/binate_e2e_deep_free.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

BNI_BIN="$TMP/bni"
if ! "$BINATE_DIR/scripts/build-bni.sh" -o "$BNI_BIN" >"$TMP/build.log" 2>&1; then
    echo "FAIL: bni build failed:"
    cat "$TMP/build.log"
    exit 1
fi

# Each cell's slice is held only by the cell built after it, and h holds the last one, so
# releasing h frees the whole chain, each cell's destructor running inside the one that
# released it.
cat > "$TMP/deepfree.bn" <<'EOF'
package "main"

import "pkg/builtins/testing"

type Cell struct {
	rest @[]Cell
	v    int
}

func build(n int) @[]Cell {
	var head @[]Cell = make_slice(Cell, 1)
	for i := 0; i < n; i++ {
		var next @[]Cell = make_slice(Cell, 1)
		next[0].rest = head
		next[0].v = i
		head = next
	}
	return head
}

func main() {
	var h @[]Cell = build(300000)
	testing.Println(h[0].v)
	var empty @[]Cell
	h = empty
	testing.Println(-1)
}
EOF

out=$("$BNI_BIN" -I "$("$PATHS" --iface --base "$BINATE_DIR")" \
    -L "$("$PATHS" --impl --base "$BINATE_DIR")" "$TMP/deepfree.bn" 2>&1)
ec=$?

fail=0
if [ "$ec" -eq 0 ]; then
    echo "FAIL: releasing the chain should end bni with a non-zero exit (got exit 0)"
    fail=1
fi
if ! printf '%s\n' "$out" | grep -qx '299999'; then
    echo "FAIL: the program should print the chain's head (299999) before releasing it"
    fail=1
fi
msg='recoverable fault raised during cleanup (destructor/copy/pad), fatal: '
msg="${msg}runtime error: stack overflow"
if ! printf '%s\n' "$out" | grep -qF "$msg"; then
    echo "FAIL: the release should stop with: $msg"
    fail=1
fi
if printf '%s\n' "$out" | grep -qx -- '-1'; then
    echo "FAIL: nothing after the release should run"
    fail=1
fi

if [ "$fail" -ne 0 ]; then
    echo "--- bni output (exit $ec) was:"
    printf '%s\n' "$out" | sed 's/^/    /'
    exit 1
fi

echo "PASS: a release deeper than the stack stops bni with the cleanup-overflow fault"
exit 0
