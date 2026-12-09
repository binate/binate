#!/bin/sh
# e2e/debug-info-invalid.sh — `bnc -g` fails when clang finds the module's debug info invalid.
#
# clang, compiling a `.ll` whose debug info its verifier rejects, drops the module's debug
# info with a warning and exits 0 by default, so a `-g` program would build with none and
# nothing would say so.  The `.ll` is made invalid by a `clang` first in PATH that, with
# BREAK_DEBUG_INFO set, removes the compile unit from every subprogram definition (which a
# definition must name) before running the real clang.  The checks:
#   - with the wrapper passing the `.ll` through, `bnc -g` builds a program that runs;
#   - with it breaking the debug info, `bnc -g` fails, clang's error on the module named;
#   - without -g (no debug info to break), the build through the breaking wrapper succeeds.
set -eu

BINATE_DIR="$(cd "$(dirname "$0")/.." && pwd)"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/binate_e2e_debug_info_invalid.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

BNC="$TMP/bnc"
if ! "$BINATE_DIR/scripts/build-bnc.sh" -o "$BNC" > "$TMP/build_bnc.log" 2>&1; then
    echo "FAIL: could not build bnc" >&2
    cat "$TMP/build_bnc.log" >&2
    exit 1
fi

REAL_CLANG="$(command -v clang)"
export REAL_CLANG
mkdir "$TMP/bin"
cat > "$TMP/bin/clang" <<'SH'
#!/bin/sh
if [ -n "${BREAK_DEBUG_INFO:-}" ]; then
    for arg in "$@"; do
        case "$arg" in
        *.ll)
            sed 's/, unit: !0)$/)/' "$arg" > "$arg.broken"
            mv "$arg.broken" "$arg"
            ;;
        esac
    done
fi
exec "$REAL_CLANG" "$@"
SH
chmod +x "$TMP/bin/clang"

mkdir "$TMP/src"
cat > "$TMP/src/main.bn" <<'BN'
package "main"

import "pkg/std/os"

func twice(n int) int {
	return n * 2
}

func main() {
	os.Exit(twice(21) - 42)
}
BN

IFACE="$("$BINATE_DIR/scripts/binate-paths.sh" --iface --base "$BINATE_DIR")"
IMPL="$("$BINATE_DIR/scripts/binate-paths.sh" --impl --base "$BINATE_DIR")"
WRAPPED="$TMP/bin:$PATH"

if ! PATH="$WRAPPED" "$BNC" -g -I "$IFACE" -L "$IMPL" -o "$TMP/prog" "$TMP/src/main.bn" \
        > "$TMP/pass.log" 2>&1; then
    echo "FAIL: bnc -g failed through the clang wrapper passing the .ll through" >&2
    cat "$TMP/pass.log" >&2
    exit 1
fi
if ! "$TMP/prog"; then
    echo "FAIL: the -g program did not exit 0" >&2
    exit 1
fi

if BREAK_DEBUG_INFO=1 PATH="$WRAPPED" "$BNC" -g -I "$IFACE" -L "$IMPL" -o "$TMP/prog2" \
        "$TMP/src/main.bn" > "$TMP/broken.log" 2>&1; then
    echo "FAIL: bnc -g succeeded with debug info clang rejects" >&2
    cat "$TMP/broken.log" >&2
    exit 1
fi
if ! grep -q "clang failed compiling" "$TMP/broken.log"; then
    echo "FAIL: bnc -g failed, but not on clang's compile of the module" >&2
    cat "$TMP/broken.log" >&2
    exit 1
fi

if ! BREAK_DEBUG_INFO=1 PATH="$WRAPPED" "$BNC" -I "$IFACE" -L "$IMPL" -o "$TMP/prog3" \
        "$TMP/src/main.bn" > "$TMP/nodebug.log" 2>&1; then
    echo "FAIL: bnc without -g failed through the breaking clang wrapper" >&2
    cat "$TMP/nodebug.log" >&2
    exit 1
fi

echo "PASS: bnc -g fails on debug info clang rejects, and builds with valid debug info"
