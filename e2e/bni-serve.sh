#!/bin/sh
# e2e/bni-serve.sh — `bni --serve`: the loaded program run once per request, each in a
# forked child.  Requests (an output file, then the program's arguments, tab-separated) go
# in on stdin; each child writes the program's stdout and stderr to its output file; the
# server replies on stdout with the output file and the child's exit code.
#
# Covers: each request's output lands in its own file; each program sees its own argv
# (an argument with a space is one argument); an exit code comes back; a request whose
# program fails at run time is answered and the server goes on to the next; a program
# reading stdin reads nothing (not the requests); the server ends at the end of its input;
# a program that does not load is reported on stderr, with no reply.
#
# Exit 0 on full pass; non-zero with diagnostics on failure.

set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BINATE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/binate_e2e_serve.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

BNI="$TMP/bni"
if ! "$BINATE_DIR/scripts/build-bni.sh" -o "$BNI" > "$TMP/build.log" 2>&1; then
    echo "FAIL: could not build bni" >&2
    cat "$TMP/build.log" >&2
    exit 1
fi

cat > "$TMP/prog.bn" <<'EOF'
package "main"

import "pkg/builtins/testing"
import "pkg/std/os"

// main acts on its first argument: print its arguments, exit 3, fail an index, or read
// stdin and print what it read.
func main() {
	var args @[]readonly @[]readonly char = os.Args()
	var what *[]readonly char = args[1]
	if what[0] == 'p' {
		testing.Println(len(args) - 1)
		for i := 2; i < len(args); i++ { testing.Println(args[i]) }
		return
	}
	if what[0] == 'e' { os.Exit(3) }
	if what[0] == 'i' {
		var a [2]int
		var k int = len(args) + 5
		testing.Println(a[k])
	}
	var b @[]uint8 = make_slice(uint8, 16)
	var n int
	n, _ = os.Stdin.Read(b)
	testing.Println(n)
}
EOF

IFACES="$("$BINATE_DIR/scripts/binate-paths.sh" --iface --base "$BINATE_DIR")"
IMPLS="$("$BINATE_DIR/scripts/binate-paths.sh" --impl --base "$BINATE_DIR")"
T=$(printf '\t')
printf '%s\n' "$TMP/o1${T}print${T}a b${T}c" "$TMP/o2${T}exit" "$TMP/o3${T}index" \
    "$TMP/o4${T}print${T}d" "$TMP/o5${T}stdin" > "$TMP/requests"
"$BNI" --serve -I "$IFACES" -L "$IMPLS" -main-file "$TMP/prog.bn" \
    < "$TMP/requests" > "$TMP/replies" 2> "$TMP/server.err" ||
    { echo "FAIL: the server exited non-zero"; cat "$TMP/server.err"; exit 1; }

PASSES=0
FAILS=0
check() {
    if [ "$2" = "$3" ]; then
        echo "PASS: $1"
        PASSES=$((PASSES + 1))
    else
        echo "FAIL: $1"
        echo "  want: $3"
        echo "  got:  $2"
        FAILS=$((FAILS + 1))
    fi
}
reply_for() { grep "^$TMP/$1$T" "$TMP/replies" | cut -f2; }

check "five replies, in order" "$(cut -f1 "$TMP/replies" | tr '\n' ' ')" \
    "$TMP/o1 $TMP/o2 $TMP/o3 $TMP/o4 $TMP/o5 "
check "print: exit 0" "$(reply_for o1)" "0"
check "print: its own argv, a space inside one" "$(cat "$TMP/o1" | tr '\n' '|')" "3|a b|c|"
check "exit: code 3" "$(reply_for o2)" "3"
o3="$(reply_for o3)"
if [ -n "$o3" ] && [ "$o3" != "0" ] && grep -q 'index out of bounds' "$TMP/o3"; then
    echo "PASS: index: a run-time failure, answered with its code and message"
    PASSES=$((PASSES + 1))
else
    echo "FAIL: index: reply '$o3', output: $(cat "$TMP/o3")"
    FAILS=$((FAILS + 1))
fi
check "a later request after the failure" "$(reply_for o4) $(cat "$TMP/o4" | tr '\n' '|')" "0 2|d|"
check "stdin reads nothing" "$(reply_for o5) $(cat "$TMP/o5")" "0 0"

# A program that does not load: the server reports why on stderr, replies to nothing
# and exits 1.
printf 'package "main"\n\nfunc main() {\n\tundefinedName()\n}\n' > "$TMP/bad.bn"
rc=0
"$BNI" --serve -I "$IFACES" -L "$IMPLS" -main-file "$TMP/bad.bn" < "$TMP/requests" \
    > "$TMP/bad.replies" 2> "$TMP/bad.err" || rc=$?
check "a program that does not load: exit 1, no reply, the error on stderr" \
    "$rc $(wc -c < "$TMP/bad.replies" | tr -d ' ') $(grep -c 'undefined: undefinedName' "$TMP/bad.err")" \
    "1 0 1"

echo "=== Summary: $PASSES passed, $FAILS failed ==="
[ "$FAILS" -eq 0 ]
