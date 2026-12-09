#!/bin/sh
# E2E: a package whose native object cannot be emitted stops the build there.
#
# The native backend fails to emit an object on a placement switch it cannot honour
# (here a probe phase past the placement span), as on an internal error; it prints
# why, and the build must stop with a non-zero status.  Gone on past, a whole-program
# build would link without that package's object (an undefined symbol in place of the
# real error), `--pkg` would print an empty object path and succeed, and `--library`
# would hand `ar` an empty file name.  Each mode is run with the failing switch: each
# must exit non-zero, having printed the emission error once (at the first package),
# and leave no executable or archive behind.
#
# Exit 0 on full pass; non-zero with diagnostics on any failure.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BINATE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
. "$BINATE_DIR/scripts/lib/build-compilers.sh"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/binate_e2e_emitfail.XXXXXX")"
trap 'rm -rf "$TMP"; cleanup_compilers' EXIT

build_gen1
IFACE="$("$BINATE_DIR/scripts/binate-paths.sh" --iface --base "$BINATE_DIR")"
IMPL="$("$BINATE_DIR/scripts/binate-paths.sh" --impl --base "$BINATE_DIR")"

# ----- The program: main and one package of its own -----
mkdir -p "$TMP/prog/pkg/dep" "$TMP/bd-whole" "$TMP/bd-pkg" "$TMP/bd-lib"
cat > "$TMP/prog/pkg/dep.bni" <<'EOF'
package "pkg/dep"

func Two() int
EOF
cat > "$TMP/prog/pkg/dep/dep.bn" <<'EOF'
package "pkg/dep"

func Two() int {
	return 2
}
EOF
cat > "$TMP/prog/main.bn" <<'EOF'
package "main"

import "pkg/builtins/testing"
import "pkg/dep"

func main() {
	testing.Println(dep.Two())
}
EOF

# A probe phase must be under the placement span (64) on every arch.
BAD="-fnative-place-probe=main.main -fnative-place-probe-phase=64"
fail=0

# check NAME STATUS LOG: the run exited non-zero, having printed the emission error once.
check() {
    n=$(grep -c 'error: native backend (arch=' "$3")
    if [ "$2" -eq 0 ]; then
        echo "FAIL: $1: exited 0"
        cat "$3"
        fail=1
    elif [ "$n" -ne 1 ]; then
        echo "FAIL: $1: the emission error was printed $n times, not once"
        cat "$3"
        fail=1
    else
        echo "ok: $1"
    fi
}

cd "$TMP/prog" || exit 1
"$GEN1_COMPILER" --backend native $BAD -I "$TMP/prog:$IFACE" -L "$TMP/prog:$IMPL" \
    --build-dir "$TMP/bd-whole" -o "$TMP/prog.exe" main.bn > "$TMP/whole.log" 2>&1
check "whole program" $? "$TMP/whole.log"
if [ -e "$TMP/prog.exe" ]; then
    echo "FAIL: whole program: an executable was linked"
    fail=1
fi

"$GEN1_COMPILER" --backend native $BAD -I "$TMP/prog:$IFACE" -L "$TMP/prog:$IMPL" \
    --build-dir "$TMP/bd-pkg" --pkg pkg/dep > "$TMP/pkg.log" 2>&1
check "--pkg" $? "$TMP/pkg.log"

"$GEN1_COMPILER" --backend native $BAD -I "$TMP/prog:$IFACE" -L "$TMP/prog:$IMPL" \
    --build-dir "$TMP/bd-lib" --library pkg/dep -o "$TMP/libdep.a" > "$TMP/lib.log" 2>&1
check "--library" $? "$TMP/lib.log"
if [ -e "$TMP/libdep.a" ]; then
    echo "FAIL: --library: an archive was written"
    fail=1
fi

if [ "$fail" -ne 0 ]; then
    exit 1
fi
echo "PASS: native-emit-failure"
exit 0
