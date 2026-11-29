#!/bin/sh
# e2e/load-error-once.sh — No driver prints a load error more than once.
#
# A load that reports an error keeps none of the packages it loaded (pkg/binate/loader,
# finishLoad); a driver that went on loading after it would load such a package afresh
# and, when the package depends on the failure, fail the same way and repeat the error.
# Every driver loads more after the packages it was given -- the implicit dependencies
# (rt, lang and reflect; bnlint's lang and reflect), and for bnc --test the test runner's
# own packages -- and each stops loading at the first load that reports an error:
#   1. bnc, building a program;
#   2. bnc --test, whose test runner loads pkg/std/errors, then pkg/std/os, which imports
#      errors;
#   3. bni, running a program (interp.LoadProgram);
#   4. bni --test;
#   5. the REPL, loading its main file;
#   6. an embedder's interp.LoadCallable;
#   7. bnlint.
# The fixture's pkg/builtins/lang, ahead of the real one on the search path, imports a
# package that does not exist.  Each program imports lang, so its first load fails and
# drops lang, which a driver that went on loading would load again as an implicit
# dependency.  Step 2's fixture has a pkg/std/errors that does the same, under a test
# package that imports neither, so its first loads succeed.
#
# Within one load, a package that fails is tried once, however many packages import it
# (pkg/binate/loader, failedLoads): steps 8 (bnc) and 9 (bni) run a program whose two
# packages both import a missing one.
#
# bnc is a gen1 (BUILDER -> gen1); bni, bnlint and step 6's host are built by it, against
# the tree's own search paths (the fixtures would break their builds).
#
# Exit 0 on full pass; non-zero with diagnostics on any mismatch.

set -u

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BINATE_DIR="$(dirname "$SCRIPT_DIR")"

if [ ! -d "$BINATE_DIR/pkg" ]; then
    echo "FAIL: BINATE_DIR not a binate repo: $BINATE_DIR" >&2
    exit 1
fi

TMP="$(mktemp -d "${TMPDIR:-/tmp}/binate_e2e_loaderronce.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

BUILD_DIR="$TMP/build"
mkdir -p "$BUILD_DIR"

# ----- Build gen1 bnc (BUILDER -> gen1), and bni and bnlint with it -----
echo "Building gen1 bnc, bni and bnlint..."
BUILDER="$("$BINATE_DIR/scripts/fetch-builder.sh")"
BUILDER_LIB="$("$BINATE_DIR/scripts/fetch-builder.sh" --lib)"
GEN1_DIR="$BUILD_DIR/gen1"
GEN1_BNC="$GEN1_DIR/bnc"
mkdir -p "$GEN1_DIR/build"

gen1_log=$("$BUILDER" \
    -I "$("$BINATE_DIR/scripts/binate-paths.sh" --iface --base "$BUILDER_LIB" --prepend "$BINATE_DIR" --prepend "$BINATE_DIR/ifaces/toolchain")" \
    -L "$("$BINATE_DIR/scripts/binate-paths.sh" --impl --base "$BUILDER_LIB" --prepend "$BINATE_DIR")" \
    --build-dir "$GEN1_DIR/build" \
    -o "$GEN1_BNC" \
    "$BINATE_DIR/cmd/bnc" 2>&1)
if [ ! -x "$GEN1_BNC" ]; then
    echo "FAIL: gen1 build failed:"
    echo "$gen1_log"
    exit 1
fi

TREE_IFACES="$("$BINATE_DIR/scripts/binate-paths.sh" --iface --base "$BINATE_DIR")"
TREE_IMPLS="$("$BINATE_DIR/scripts/binate-paths.sh" --impl --base "$BINATE_DIR")"
for tool in bni bnlint; do
    mkdir -p "$BUILD_DIR/$tool"
    tool_log=$("$GEN1_BNC" -I "$TREE_IFACES" -L "$TREE_IMPLS" --build-dir "$BUILD_DIR/$tool" \
        -o "$TMP/$tool" "$BINATE_DIR/cmd/$tool" 2>&1)
    if [ ! -x "$TMP/$tool" ]; then
        echo "FAIL: $tool build failed:"
        echo "$tool_log"
        exit 1
    fi
done

# ----- Fixture: a pkg/builtins/lang importing a missing package, and its users. -----
SRC="$TMP/src"
mkdir -p "$SRC/pkg/builtins" "$SRC/pkg/e2euser"
cat > "$SRC/pkg/builtins/lang.bni" <<'EOF'
package "pkg/builtins/lang"

import "pkg/e2emissing"
EOF
cat > "$SRC/main.bn" <<'EOF'
package "main"

import "pkg/builtins/lang"

func main() {}
EOF
cat > "$SRC/pkg/e2euser.bni" <<'EOF'
package "pkg/e2euser"

func U() int
EOF
cat > "$SRC/pkg/e2euser/e2euser.bn" <<'EOF'
package "pkg/e2euser"

import "pkg/builtins/lang"

func U() int { return 1 }
EOF
cat > "$SRC/pkg/e2euser/e2euser_test.bn" <<'EOF'
package "pkg/e2euser"

import "pkg/builtins/testing"

func TestU() testing.TestResult {
	if U() != 1 { return "U should be 1" }
	return ""
}
EOF
IFACES="$("$BINATE_DIR/scripts/binate-paths.sh" --iface --base "$BINATE_DIR" --prepend "$SRC")"
IMPLS="$("$BINATE_DIR/scripts/binate-paths.sh" --impl --base "$BINATE_DIR" --prepend "$SRC")"

# ----- Step 2's fixture: a pkg/std/errors importing a missing package, and a test
# package that imports neither it nor lang. -----
SRC2="$TMP/src2"
mkdir -p "$SRC2/pkg/std" "$SRC2/pkg/e2eplain"
cat > "$SRC2/pkg/std/errors.bni" <<'EOF'
package "pkg/std/errors"

import "pkg/e2emissing"
EOF
cat > "$SRC2/pkg/e2eplain.bni" <<'EOF'
package "pkg/e2eplain"

func P() int
EOF
cat > "$SRC2/pkg/e2eplain/e2eplain.bn" <<'EOF'
package "pkg/e2eplain"

func P() int { return 2 }
EOF
cat > "$SRC2/pkg/e2eplain/e2eplain_test.bn" <<'EOF'
package "pkg/e2eplain"

import "pkg/builtins/testing"

func TestP() testing.TestResult {
	if P() != 2 { return "P should be 2" }
	return ""
}
EOF
IFACES2="$("$BINATE_DIR/scripts/binate-paths.sh" --iface --base "$BINATE_DIR" --prepend "$SRC2")"
IMPLS2="$("$BINATE_DIR/scripts/binate-paths.sh" --impl --base "$BINATE_DIR" --prepend "$SRC2")"

FAILS=0
MISSING='package "pkg/e2emissing" not found'

# check_once LABEL RC OUTPUT: the driver failed, reporting the missing package on one
# line only.
check_once() {
    n=$(printf '%s\n' "$3" | grep -cF "$MISSING")
    if [ "$2" -eq 0 ]; then
        echo "FAIL: $1 succeeded despite the load error:"
        printf '%s\n' "$3" | tail -5
        FAILS=$((FAILS + 1))
    elif [ "$n" -ne 1 ]; then
        echo "FAIL: $1 reported the load error $n times, not once:"
        printf '%s\n' "$3" | tail -8
        FAILS=$((FAILS + 1))
    else
        echo "PASS: $1 reports the load error once"
    fi
}

# ----- 1. bnc -----
mkdir -p "$TMP/b1"
out=$(cd "$SRC" && "$GEN1_BNC" -I "$IFACES" -L "$IMPLS" --build-dir "$TMP/b1" \
    -o "$TMP/prog" main.bn 2>&1)
check_once "bnc" $? "$out"

# ----- 2. bnc --test -----
mkdir -p "$TMP/b2"
out=$(cd "$TMP/b2" && "$GEN1_BNC" -I "$IFACES2" -L "$IMPLS2" --test pkg/e2eplain 2>&1)
check_once "bnc --test" $? "$out"

# ----- 3. bni -----
out=$(cd "$SRC" && "$TMP/bni" -I "$IFACES" -L "$IMPLS" main.bn 2>&1)
check_once "bni" $? "$out"

# ----- 4. bni --test -----
out=$(cd "$SRC" && "$TMP/bni" -I "$IFACES" -L "$IMPLS" --test pkg/e2euser 2>&1)
check_once "bni --test" $? "$out"

# ----- 5. the REPL -----
out=$(cd "$SRC" && printf '' | "$TMP/bni" -I "$IFACES" -L "$IMPLS" --repl main.bn 2>&1)
check_once "the REPL" $? "$out"

# ----- 6. interp.LoadCallable -----
mkdir -p "$TMP/host" "$TMP/b6"
cat > "$TMP/host/host.bn" <<'EOF'
package "main"

import "pkg/binate/ast"
import "pkg/binate/buf"
import "pkg/binate/interp"
import "pkg/binate/parser"
import "pkg/builtins/testing"
import "pkg/std/os"

// driverSrc is a driver package importing lang.
var driverSrc *[]readonly char = "package \"driver\"\n"
		"import \"pkg/builtins/lang\"\n"
		"func D() int { return 6 }\n"

// main loads driverSrc with LoadCallable and prints the errors it returns, exiting
// non-zero if there are any, or prints "loaded".  Its arguments are the interface and
// implementation search paths, as colon-separated lists.
func main() {
	var args @[]readonly @[]readonly char = os.Args()
	if len(args) != 3 {
		testing.Println("usage: host <I-paths> <L-paths>")
		os.Exit(2)
	}
	var it @interp.Interp = interp.New(8 * 1024 * 1024, interp.StandardPackages())
	addPaths(it, args[1], false)
	addPaths(it, args[2], true)
	var src @[]uint8 = make_slice(uint8, len(driverSrc))
	for i := 0; i < len(driverSrc); i++ { src[i] = cast(uint8, driverSrc[i]) }
	var p @parser.Parser = parser.New(src, "driver.bn")
	var f @ast.File = p.ParseFile()
	var perrs @[]parser.ParseError = p.Errors()
	if len(perrs) > 0 {
		for i := 0; i < len(perrs); i++ { testing.Println(parser.FormatParseError(perrs[i])) }
		os.Exit(1)
	}
	var files @[]@ast.File = make_slice(@ast.File, 1)
	files[0] = f
	var errs @[]@[]char = it.LoadCallable(files, buf.CopyStr("driver"))
	if len(errs) == 0 {
		testing.Println("loaded")
		return
	}
	for i := 0; i < len(errs); i++ { testing.Println(errs[i]) }
	os.Exit(1)
}

// addPaths adds each directory of the colon-separated list as an implementation
// search path (isImpl) or an interface one.
func addPaths(it @interp.Interp, list *[]readonly char, isImpl bool) {
	var start int = 0
	for i := 0; i <= len(list); i++ {
		if i < len(list) && list[i] != ':' { continue }
		if i > start && isImpl {
			it.AddImplPath(buf.CopyStr(list[start:i]))
		} else if i > start {
			it.AddBniPath(buf.CopyStr(list[start:i]))
		}
		start = i + 1
	}
}
EOF
host_build=$("$GEN1_BNC" -I "$TREE_IFACES" -L "$TREE_IMPLS" --build-dir "$TMP/b6" \
    -o "$TMP/host-bin" "$TMP/host" 2>&1)
if [ ! -x "$TMP/host-bin" ]; then
    echo "FAIL: the LoadCallable host did not build:"
    printf '%s\n' "$host_build" | tail -5
    FAILS=$((FAILS + 1))
else
    out=$("$TMP/host-bin" "$IFACES" "$IMPLS" 2>&1)
    check_once "interp.LoadCallable" $? "$out"
fi

# ----- 7. bnlint -----
out=$(cd "$SRC" && "$TMP/bnlint" -I "$IFACES" -L "$IMPLS" pkg/e2euser 2>&1)
check_once "bnlint" $? "$out"

# ----- Steps 8 and 9's fixture: two packages that both import a missing one. -----
SRC3="$TMP/src3"
mkdir -p "$SRC3/pkg/e2ea" "$SRC3/pkg/e2eb"
cat > "$SRC3/main.bn" <<'EOF'
package "main"

import "pkg/e2ea"
import "pkg/e2eb"

func main() {}
EOF
for p in e2ea e2eb; do
    cat > "$SRC3/pkg/$p/$p.bn" <<EOF
package "pkg/$p"

import "pkg/e2emissing"
EOF
done
IFACES3="$("$BINATE_DIR/scripts/binate-paths.sh" --iface --base "$BINATE_DIR" --prepend "$SRC3")"
IMPLS3="$("$BINATE_DIR/scripts/binate-paths.sh" --impl --base "$BINATE_DIR" --prepend "$SRC3")"

# ----- 8. bnc, two importers -----
mkdir -p "$TMP/b8"
out=$(cd "$SRC3" && "$GEN1_BNC" -I "$IFACES3" -L "$IMPLS3" --build-dir "$TMP/b8" \
    -o "$TMP/prog3" main.bn 2>&1)
check_once "bnc (two importers)" $? "$out"

# ----- 9. bni, two importers -----
out=$(cd "$SRC3" && "$TMP/bni" -I "$IFACES3" -L "$IMPLS3" main.bn 2>&1)
check_once "bni (two importers)" $? "$out"

[ "$FAILS" -eq 0 ] || exit 1
exit 0
