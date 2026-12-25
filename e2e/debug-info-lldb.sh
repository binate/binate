#!/bin/sh
# e2e/debug-info-lldb.sh — a `bnc -g` program debugs under lldb on macOS.
#
# On Mach-O the linker leaves the DWARF in the objects, the program only naming them,
# and bnc removes its objects after the link; so bnc gathers the debug info into
# prog.dSYM (dsymutil), where lldb finds it.  The program is built with bnc's default
# build directory, which is removed with its objects, so lldb can only be reading the
# bundle.  The checks:
#   - prog.dSYM exists;
#   - a breakpoint on a source line resolves to an address at that line;
#   - stopped on the function's first statement's line, and stopped by a breakpoint on
#     the function (by its linkage name, and by its own name `add` in the program's
#     module), lldb reads the function's parameters, a struct one included: the
#     setup of their frame slots comes before the first location in the function;
#   - at -O1, a breakpoint on a function whose first statement is an `if` stops on the
#     `if`'s line, the struct parameter readable: the branch carries its statement's line;
#   - at -O1, a breakpoint on a line of a function inlined into main stops in an
#     `[inlined]` frame of it, its caller main at the call's line: the inlined code's
#     locations are in the callee, inlined at the call.
#
# macOS only: lldb, dsymutil and the debug map are the Mach-O side.  An ELF link copies
# the DWARF into the program itself.
set -eu

BINATE_DIR="$(cd "$(dirname "$0")/.." && pwd)"

if [ "$(uname -s)" != Darwin ]; then
    echo "SKIP: the .dSYM and lldb checks are the macOS (Mach-O) side of -g"
    exit 0
fi

TMP="$(mktemp -d "${TMPDIR:-/tmp}/binate_e2e_debug_info_lldb.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

BNC="$TMP/bnc"
if ! "$BINATE_DIR/scripts/build-bnc.sh" -o "$BNC" > "$TMP/build_bnc.log" 2>&1; then
    echo "FAIL: could not build bnc" >&2
    cat "$TMP/build_bnc.log" >&2
    exit 1
fi

# The LLVM backend names a module's one file <module>.bn, so the program is main.bn.
# Line 11 is add's first statement.
mkdir "$TMP/src"
cat > "$TMP/src/main.bn" <<'BN'
package "main"

import "pkg/std/os"

type Pair struct {
	a int
	b int
}

func add(first int, second int, p Pair) int {
	var sum int = first + second + p.a + p.b
	return sum * 2
}

func main() {
	var p Pair = Pair{a: 5, b: 6}
	os.Exit(add(1234, 4321, p) - 11132)
}
BN
LINE=11

IFACE="$("$BINATE_DIR/scripts/binate-paths.sh" --iface --base "$BINATE_DIR")"
IMPL="$("$BINATE_DIR/scripts/binate-paths.sh" --impl --base "$BINATE_DIR")"
PROG="$TMP/prog"
if ! "$BNC" -g -I "$IFACE" -L "$IMPL" -o "$PROG" "$TMP/src/main.bn" > "$TMP/bnc.log" 2>&1; then
    echo "FAIL: bnc -g failed" >&2
    cat "$TMP/bnc.log" >&2
    exit 1
fi
if ! "$PROG"; then
    echo "FAIL: the -g program did not exit 0" >&2
    exit 1
fi
if [ ! -d "$PROG.dSYM" ]; then
    echo "FAIL: bnc -g made no $PROG.dSYM" >&2
    exit 1
fi

# Statically: the line breakpoint resolves at that line.
lldb -b -o "breakpoint set -f main.bn -l $LINE" "$PROG" > "$TMP/static.log" 2>&1 || true
if ! grep -q "at main.bn:$LINE" "$TMP/static.log"; then
    echo "FAIL: lldb did not resolve main.bn:$LINE from the program's debug info" >&2
    cat "$TMP/static.log" >&2
    exit 1
fi

# Running: stopped at add's first statement, or on add itself, the parameters hold
# their arguments.
for bp in "-f main.bn -l $LINE" "-n bn_F1_4_main1_3_add" "-s prog -n add"; do
    lldb -b -o "breakpoint set $bp" -o run -o "frame variable first second p" -o kill \
            "$PROG" > "$TMP/run.log" 2>&1 || true
    if ! grep -q "first = 1234" "$TMP/run.log" || ! grep -q "second = 4321" "$TMP/run.log" ||
            ! grep -q "a = 5, b = 6" "$TMP/run.log"; then
        echo "FAIL: stopped by breakpoint set $bp, lldb did not read add's parameters" >&2
        cat "$TMP/run.log" >&2
        exit 1
    fi
done

# At -O1, stopped by a breakpoint on walk, whose first statement is an `if`: the stop is on
# the `if`'s line (line 12), the line of the branch it lands on, and p reads.  walk
# recurses, so it stays out of line; Trio (24 bytes) is passed by address, so its location
# survives -O1, where a struct passed in registers has none (the backend emits no dbg.value).
mkdir "$TMP/src2"
cat > "$TMP/src2/main.bn" <<'BN'
package "main"

import "pkg/std/os"

type Trio struct {
	a int
	b int
	c int
}

func walk(p Trio, n int) int {
	if n > 0 { return walk(p, n - 1) + 1 }
	return p.a + p.b + p.c
}

func main() {
	var p Trio = Trio{a: 5, b: 6, c: 7}
	os.Exit(walk(p, 2) - 20)
}
BN
PROG2="$TMP/prog2"
if ! "$BNC" -g -O1 -I "$IFACE" -L "$IMPL" -o "$PROG2" "$TMP/src2/main.bn" \
        > "$TMP/bnc2.log" 2>&1; then
    echo "FAIL: bnc -g -O1 failed" >&2
    cat "$TMP/bnc2.log" >&2
    exit 1
fi
lldb -b -o "breakpoint set -n bn_F1_4_main1_4_walk" -o run -o "frame variable p" -o kill \
        "$PROG2" > "$TMP/run2.log" 2>&1 || true
if ! grep -q "walk(p=.*) at main.bn:12" "$TMP/run2.log" ||
        ! grep -q "a = 5, b = 6, c = 7" "$TMP/run2.log"; then
    echo "FAIL: at -O1, the breakpoint on walk did not stop on its if's line with p read" >&2
    cat "$TMP/run2.log" >&2
    exit 1
fi

# At -O1, scale is inlined into main (a small leaf); a breakpoint on its line 7 stops in
# scale's inlined frame, main's frame below it at the call's line 12, where code located in
# main's own subprogram would stop in main.  (Line 6's multiply is fused into line 7's add,
# so line 6 has no code.)  n comes from the arguments, so the call is not folded away.
# lldb versions put a frame's `[inlined]` before its function or after its line.  clang
# drops debug info it rejects with only a warning, so the compile's output is checked.
mkdir "$TMP/src3"
cat > "$TMP/src3/main.bn" <<'BN'
package "main"

import "pkg/std/os"

func scale(x int, k int) int {
	var y int = x * k
	return y + 1
}

func main() {
	var n int = len(os.Args())
	os.Exit(scale(n, 3) - 4)
}
BN
PROG3="$TMP/prog3"
if ! "$BNC" -g -O1 -I "$IFACE" -L "$IMPL" -o "$PROG3" "$TMP/src3/main.bn" \
        > "$TMP/bnc3.log" 2>&1; then
    echo "FAIL: bnc -g -O1 of the inlining program failed" >&2
    cat "$TMP/bnc3.log" >&2
    exit 1
fi
if grep -q "invalid debug info" "$TMP/bnc3.log"; then
    echo "FAIL: clang rejected the inlining program's debug info" >&2
    cat "$TMP/bnc3.log" >&2
    exit 1
fi
lldb -b -o "breakpoint set -f main.bn -l 7" -o run -o bt -o kill \
        "$PROG3" > "$TMP/run3.log" 2>&1 || true
FRAME0=$(grep "frame #0:" "$TMP/run3.log" | head -1)
if ! printf '%s\n' "$FRAME0" | grep -q "\[inlined\]" ||
        ! printf '%s\n' "$FRAME0" | grep -q "scale.* at main\.bn:7" ||
        ! grep -q "frame #1: .*main.* at main\.bn:12" "$TMP/run3.log"; then
    echo "FAIL: at -O1, the breakpoint in the inlined scale did not stop in its inlined frame" >&2
    cat "$TMP/run3.log" >&2
    exit 1
fi

echo "PASS: a bnc -g program debugs under lldb (dSYM, line breakpoint, parameters, -O1, inlining)"
