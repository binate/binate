#!/bin/sh
# e2e/injected-struct-dtor.sh — End-to-end test that bytecode dropping and copying
# values of a NATIVE-INJECTED package's managed structs finds their destructors and
# copy helpers.
#
# Bytecode that drops an `@T` of another package, or copies a T, calls that
# package's `__dtor_<T>` / `__copy_<T>`, which the VM resolves through the package's
# `__Package()` descriptor: every user-declared struct's helpers must be listed there,
# whatever its name's length -- a struct named `T` as much as one named `Tw`.
#
# A custom host injects the fixture's descriptor alongside StandardPackages() and runs
# the program under the VM.  Gen1 (the current tree's bnc, built by the BUILDER)
# compiles the host, which imports pkg/binate/interp, outside the BUILDER's cone --
# once with each backend, since each emits the descriptor's function table itself.
#
# Exit 0 on full pass; non-zero with diagnostics on failure.

set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BINATE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

if [ ! -d "$BINATE_DIR/pkg" ]; then
    echo "FAIL: BINATE_DIR not a binate repo: $BINATE_DIR" >&2
    exit 1
fi

. "$BINATE_DIR/scripts/lib/build-compilers.sh"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/binate_e2e_xdtor.XXXXXX")"
trap 'rm -rf "$TMP"; cleanup_compilers' EXIT

I_ROOT="$TMP/iroot"
L_ROOT="$TMP/lroot"
HOST_DIR="$TMP/host"
BUILD_DIR="$TMP/build"
mkdir -p "$I_ROOT/pkg" "$L_ROOT/pkg/xd" "$HOST_DIR" "$BUILD_DIR"

# ---- fixture package: pkg/xd (compiled NATIVELY, injected into the VM) ----
cat > "$I_ROOT/pkg/xd.bni" <<'EOF'
package "pkg/xd"

// T is a managed struct with a one-character name.
type T struct {
	S @[]char
}

// Tw is a managed struct with a longer name.
type Tw struct {
	S @[]char
}

// Make returns a T holding n chars.
func Make(n int) @T
EOF
cat > "$L_ROOT/pkg/xd/xd.bn" <<'EOF'
package "pkg/xd"

func Make(n int) @T {
	var t @T = make(T)
	t.S = make_slice(char, n)
	return t
}
EOF

# ---- the VM programs: values of xd's structs dropped, and copied, in bytecode ----
# Each is run on its own, so each shows its helper missing when it is: drop.bn copies
# nothing, and copy.bn copies before it drops anything.
cat > "$TMP/drop.bn" <<'EOF'
package "main"

import "pkg/builtins/testing"
import "pkg/xd"

// drop makes and drops values of xd's structs: one made here, one made by xd.
func drop() int {
	var t @xd.T = make(xd.T)
	t.S = make_slice(char, 3)
	var u @xd.T = xd.Make(5)
	var w @xd.Tw = make(xd.Tw)
	w.S = make_slice(char, 2)
	return len(t.S) + len(u.S) + len(w.S)
}

func main() {
	testing.Println(drop())
	testing.Println(drop())
}
EOF
cat > "$TMP/copy.bn" <<'EOF'
package "main"

import "pkg/builtins/testing"
import "pkg/xd"

// copies copies values of xd's structs, into a local and into a managed-slice's
// element.
func copies() int {
	var u @xd.T = xd.Make(5)
	var v xd.T = *u
	var a @[]xd.T = make_slice(xd.T, 2)
	a[1] = v
	var w @xd.Tw = make(xd.Tw)
	w.S = make_slice(char, 2)
	var x xd.Tw = *w
	return len(v.S) + len(a[1].S) + len(x.S)
}

func main() {
	testing.Println(copies())
	testing.Println(copies())
}
EOF

# ---- the host: injects pkg/xd, runs <prog> under the VM ----
cat > "$HOST_DIR/host.bn" <<'EOF'
package "main"

import "pkg/builtins/testing"
import "pkg/binate/ast"
import "pkg/binate/interp"
import "pkg/binate/parser"
import "pkg/builtins/reflect"
import "pkg/std/errors"
import "pkg/std/os"
import "pkg/xd"

func main() {
	var args @[]@[]char = progArgs()
	var src @[]uint8 = readFile(args[0])
	var p @parser.Parser = parser.New(src, args[0])
	var f @ast.File = p.ParseFile()
	var files @[]@ast.File = make_slice(@ast.File, 1)
	files[0] = f
	var std @[]@reflect.Package = interp.StandardPackages()
	var pkgs @[]@reflect.Package = make_slice(@reflect.Package, len(std) + 1)
	for i := 0; i < len(std); i++ { pkgs[i] = std[i] }
	pkgs[len(std)] = xd.__Package()
	var it @interp.Interp = interp.New(8 * 1024 * 1024, pkgs)
	var ipaths @[]@[]char = splitColon(args[1])
	for i := 0; i < len(ipaths); i++ { it.AddBniPath(ipaths[i]) }
	var lpaths @[]@[]char = splitColon(args[2])
	for i := 0; i < len(lpaths); i++ { it.AddImplPath(lpaths[i]) }
	var loadErrs @[]@[]char = it.LoadProgram(files)
	if len(loadErrs) > 0 {
		for i := 0; i < len(loadErrs); i++ { testing.Println(loadErrs[i]) }
		os.Exit(1)
	}
	var runErrs @[]@[]char
	_, runErrs = it.RunMain()
	for i := 0; i < len(runErrs); i++ { testing.Println(runErrs[i]) }
}

func readFile(path *[]readonly char) @[]uint8 {
	var f @os.File
	var err @errors.Error
	f, err = os.Open(path)
	if present(err) {
		var empty @[]uint8
		return empty
	}
	var cap int = 4096
	var data @[]uint8 = make_slice(uint8, cap)
	var total int = 0
	var readBuf @[]uint8 = make_slice(uint8, 4096)
	for {
		var n int
		n, err = f.Read(readBuf)
		if n <= 0 { break }
		for total + n > cap {
			var newCap int = cap * 2
			var newData @[]uint8 = make_slice(uint8, newCap)
			for j := 0; j < total; j++ { newData[j] = data[j] }
			data = newData
			cap = newCap
		}
		for i := 0; i < n; i++ { data[total + i] = readBuf[i] }
		total = total + n
	}
	_ = f.Close()
	return data[0:total]
}

// splitColon splits a PATH-style colon list, dropping empty entries.
func splitColon(s *[]readonly char) @[]@[]char {
	var out @[]@[]char
	if len(s) == 0 { return out }
	var start int = 0
	for i := 0; i <= len(s); i++ {
		if i == len(s) || s[i] == ':' {
			if i > start {
				var part @[]char = make_slice(char, i - start)
				for k := 0; k < i - start; k++ { part[k] = s[start + k] }
				out = appendCharSlice(out, part)
			}
			start = i + 1
		}
	}
	return out
}

// appendCharSlice appends a char slice to a managed slice of them.
func appendCharSlice(s @[]@[]char, v @[]char) @[]@[]char {
	var n int = len(s)
	var ns @[]@[]char = make_slice(@[]char, n + 1)
	for i := 0; i < n; i++ { ns[i] = s[i] }
	ns[n] = v
	return ns
}

// progArgs returns the host's own arguments — os.Args() minus the program-name
// slot at index 0 — each element copied into an owned @[]char (os.Args()'s
// element slots are readonly, so it can't borrow straight into *[]readonly
// char), matching cmd/bni's / cmd/bnas's own os.Args bridge.
func progArgs() @[]@[]char {
	var full @[]readonly @[]readonly char = os.Args()
	var n int = len(full)
	if n <= 1 { return make_slice(@[]char, 0) }
	var out @[]@[]char = make_slice(@[]char, n - 1)
	for i := 1; i < n; i++ {
		var m int = len(full[i])
		var s @[]char = make_slice(char, m)
		for j := 0; j < m; j++ { s[j] = full[i][j] }
		out[i - 1] = s
	}
	return out
}
EOF

# ---- build gen1, then the host (fixture package on the search paths) ----
build_gen1
IFACES="$("$BINATE_DIR/scripts/binate-paths.sh" --iface --base "$BINATE_DIR" --prepend "$I_ROOT")"
IMPLS="$("$BINATE_DIR/scripts/binate-paths.sh" --impl --base "$BINATE_DIR" --prepend "$L_ROOT")"

# Each drop and copy finds its helper in the injected descriptor -- with the host
# (and so the descriptor) built by each backend.
expected="10
10
12
12"
passed=0
failed=0
check_backend() {
    _label="$1"
    shift
    _bin="$TMP/host-$_label"
    echo "Building injected struct-dtor host ($_label)..."
    mkdir -p "$BUILD_DIR/$_label"
    _build_out=$("$GEN1_COMPILER" "$@" -I "$IFACES" -L "$IMPLS" \
        --build-dir "$BUILD_DIR/$_label" -o "$_bin" "$HOST_DIR" 2>&1) || true
    if [ ! -x "$_bin" ]; then
        echo "FAIL: injected-struct-dtor ($_label): host build"
        echo "$_build_out"
        failed=$((failed + 1))
        return
    fi
    _out=$("$_bin" "$TMP/drop.bn" "$IFACES" "$IMPLS" 2>&1; "$_bin" "$TMP/copy.bn" "$IFACES" \
        "$IMPLS" 2>&1) || true
    if [ "$_out" = "$expected" ]; then
        echo "PASS: injected-struct-dtor ($_label)"
        passed=$((passed + 1))
    else
        echo "FAIL: injected-struct-dtor ($_label)"
        echo "  expected: $(printf '%s' "$expected" | tr '\n' '|')"
        echo "  actual:   $(printf '%s' "$_out" | tr '\n' '|')"
        failed=$((failed + 1))
    fi
}
check_backend llvm
check_backend native --backend native

echo ""
echo "=== Summary: $passed passed, $failed failed ==="
[ "$failed" -eq 0 ]
