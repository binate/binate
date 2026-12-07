#!/bin/sh
# e2e/xmfuncvalue.sh — End-to-end test of the REVERSE cross-mode func-value
# dispatch: NATIVELY-compiled code calling a function VALUE whose target is a
# BYTECODE-VM function.  A VM program hands a bytecode function (by value) to a
# native-injected package function, which calls it back — so the native indirect
# call goes through the VM-side trampoline (pkg/binate/vm/vm.bn):
#   - TrampolineAggregate for a MULTI-return (int, int) value (the pinned path:
#     the compiled caller uses the retbuf shim shape for any multi-return func
#     value, so the VM must select the retbuf trampoline; a VM that lets a
#     multi-return fall through to the one-word TrampolineScalar lands the
#     caller's retbuf pointer in `data` — a loud closure-record-tag vmPanic, which
#     is exactly what makes this a genuine regression pin, not a false pass).
#   - TrampolineScalar for a scalar value (the control: the scalar path must stay
#     correct).
# and native code holding the LAST reference to a bytecode capturing closure,
# whose release calls the destructor in the closure's vtable slot 0, and a native
# call of a bytecode function whose first frame does not fit the VM's stack, where
# the trampoline releases the arguments the callee would have owned, and one whose
# arguments take more words than the trampoline carries, which stops the program.
#
# This is the counterpart of xmiface.sh (which covers VM-caller -> NATIVE-callee
# interface dispatch); here the caller is NATIVE and the callee is BYTECODE, so
# it exercises ensureHandle's trampoline SELECTION and the trampoline bodies,
# which the conformance suite (whole-program, single-mode) cannot reach.
#
# Structure mirrors xmiface.sh: a custom host injects a fixture package's
# __Package() descriptor alongside StandardPackages() (so the fixture is treated
# as native-injected, not VM-lowered), then runs a bytecode program that passes
# its own functions into the fixture.  Gen1 (the current tree's bnc, built by the
# BUILDER) compiles the host, which imports pkg/binate/{interp,vm}.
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

TMP="$(mktemp -d "${TMPDIR:-/tmp}/binate_e2e_xmfv.XXXXXX")"
trap 'rm -rf "$TMP"; cleanup_compilers' EXIT

I_ROOT="$TMP/iroot"
L_ROOT="$TMP/lroot"
HOST_DIR="$TMP/host"
BUILD_DIR="$TMP/build"
mkdir -p "$I_ROOT/pkg" "$L_ROOT/pkg/xmfv" "$HOST_DIR" "$BUILD_DIR"

# ---- fixture package: pkg/xmfv (native-injected caller of VM func values) ----
cat > "$I_ROOT/pkg/xmfv.bni" <<'EOF'
package "pkg/xmfv"

// ApplyMR calls a caller-supplied function value returning (int, int) and folds
// the two results into one word (a*1000 + b).  When the value's target is a
// BYTECODE function, this native call dispatches through TrampolineAggregate (a
// multi-return func value uses the retbuf shim shape) — the compiled->VM
// multi-return path.
func ApplyMR(f @func() (int, int)) int

// ApplyScalar calls a scalar-returning function value and returns its result —
// the TrampolineScalar control path.
func ApplyScalar(f @func() int) int

// CallN calls a scalar-returning function value n times and returns the last
// result.  Driving a CAPTURING bytecode closure through the compiled->VM
// TrampolineScalar repeatedly from a single native call means a per-call
// over-release or leak of the closure's captured managed value accumulates into
// an observable refcount imbalance.
func CallN(f @func() int, n int) int

// Keep stores f in a package variable, taking a reference to it, so native code
// may hold a bytecode closure's last reference.
func Keep(f @func() int)

// CallKept calls the function value Keep stored.
func CallKept() int

// Drop releases the function value Keep stored.
func Drop()

type Box struct {
	N int
}

// W holds a managed pointer, so a by-value W argument is one its callee owns.
type W struct {
	B @Box
}

interface Getter {
	Get() int
}

func (b *Box) Get() int

impl *Box : Getter

// CallW calls f with a W holding b, and prints how far the call moved b's refcount.
func CallW(f @func(W) int, b @Box) int

// CallG calls f with b as a Getter, and prints how far the call moved b's refcount.
func CallG(f @func(@Getter) int, b @Box) int

// Call7 calls f with 1 .. 7 and returns its result.
func Call7(f @func(int, int, int, int, int, int, int) int) int

// Call8 calls f with 1 .. 8 and returns its result.
func Call8(f @func(int, int, int, int, int, int, int, int) int) int
EOF

cat > "$L_ROOT/pkg/xmfv/xmfv.bn" <<'EOF'
package "pkg/xmfv"

import "pkg/builtins/rt"
import "pkg/builtins/testing"

func ApplyMR(f @func() (int, int)) int {
	var a int
	var b int
	a, b = f()
	return a * 1000 + b
}

func ApplyScalar(f @func() int) int {
	return f()
}

func CallN(f @func() int, n int) int {
	var r int = 0
	for i := 0; i < n; i++ {
		r = f()
	}
	return r
}

var kept @func() int

func Keep(f @func() int) {
	kept = f
}

func CallKept() int {
	return kept()
}

func Drop() {
	var none @func() int
	kept = none
}

func (b *Box) Get() int { return b.N }

func CallW(f @func(W) int, b @Box) int {
	var p *uint8 = bit_cast(*uint8, b)
	var w W
	w.B = b
	var before int = rt.Refcount(p)
	var r int = f(w)
	testing.Println(rt.Refcount(p) - before)
	return r
}

func CallG(f @func(@Getter) int, b @Box) int {
	var p *uint8 = bit_cast(*uint8, b)
	var g @Getter = b
	var before int = rt.Refcount(p)
	var r int = f(g)
	testing.Println(rt.Refcount(p) - before)
	return r
}

func Call7(f @func(int, int, int, int, int, int, int) int) int {
	return f(1, 2, 3, 4, 5, 6, 7)
}

func Call8(f @func(int, int, int, int, int, int, int, int) int) int {
	return f(1, 2, 3, 4, 5, 6, 7, 8)
}
EOF

# ---- custom host: cmd/bni's runProgram + fixture in the VM inject-set ----
# Injecting xmfv.__Package() into interp.New's package set makes the run path
# skip lowering pkg/xmfv (Interp.isCompiled) and keep its functions NATIVE — so a
# func value the bytecode program passes into ApplyMR/ApplyScalar is called from
# native machine code, the cross-mode path under test.
cat > "$HOST_DIR/host.bn" <<'EOF'
package "main"

import "pkg/builtins/testing"
import "pkg/binate/ast"
import "pkg/binate/interp"
import "pkg/binate/parser"
import "pkg/builtins/reflect"
import "pkg/std/errors"
import "pkg/std/os"
import "pkg/xmfv"

// host <prog.bn> <I-paths colon-sep> <L-paths colon-sep>
func main() {
	var args @[]@[]char = progArgs()
	if len(args) < 3 {
		testing.Println("usage: host <prog.bn> <I-paths> <L-paths>")
		os.Exit(1)
	}
	var src @[]uint8 = readFile(args[0])
	if len(src) == 0 {
		testing.Print("host: cannot read ")
		testing.Println(args[0])
		os.Exit(1)
	}
	var p @parser.Parser = parser.New(src, args[0])
	var f @ast.File = p.ParseFile()
	var perrs @[]parser.ParseError = p.Errors()
	if len(perrs) > 0 {
		for i := 0; i < len(perrs); i++ { testing.Println(parser.FormatParseError(perrs[i])) }
		os.Exit(1)
	}
	var files @[]@ast.File = make_slice(@ast.File, 1)
	files[0] = f

	// Inject-set = the standard library plus the fixture package, so the fixture
	// is treated as native-injected (not lowered) by the run path.
	var std @[]@reflect.Package = interp.StandardPackages()
	var pkgs @[]@reflect.Package = make_slice(@reflect.Package, len(std) + 1)
	for i := 0; i < len(std); i++ { pkgs[i] = std[i] }
	pkgs[len(std)] = xmfv.__Package()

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
	if len(runErrs) > 0 {
		for i := 0; i < len(runErrs); i++ { testing.Println(runErrs[i]) }
		os.Exit(1)
	}
}

// readFile reads an entire file into a byte slice (empty on error).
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
// slot at index 0 — each element copied into an owned @[]char.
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

# ---- dispatcher program (bytecode main hands its funcs to native xmfv) ----
cat > "$TMP/prog.bn" <<'EOF'
package "main"

import "pkg/builtins/testing"
import "pkg/xmfv"

// producerMR is a BYTECODE multi-return function.  Passed to the native
// xmfv.ApplyMR, its func value's vtable.call is TrampolineAggregate — the
// compiled->VM multi-return dispatch under test.
func producerMR() (int, int) { return 11, 22 }

// producerSc is a BYTECODE scalar function (the TrampolineScalar control).
func producerSc() int { return 7 }

func main() {
	testing.Println(xmfv.ApplyMR(producerMR))       // 11 * 1000 + 22 = 11022
	testing.Println(xmfv.ApplyScalar(producerSc))   // 7
}
EOF

# ---- refcount-balance program: a bytecode CAPTURING closure into native code ----
# A BYTECODE @Box is captured by a scalar closure, which is handed to native
# xmfv.CallN; native code then calls that bytecode closure 5x through the
# compiled->VM TrampolineScalar.  rt.Refcount samples (taken in the bytecode
# program) bracket the cross-mode calls: the captured Box's refcount must be 1
# (only the local), 2 (the closure captured it), then STILL 2 after the calls —
# the native<-VM trampoline round-trip must neither over-release the captured
# value (< 2 -> premature free) nor leak it (> 2).
cat > "$TMP/prog2.bn" <<'EOF'
package "main"

import "pkg/builtins/testing"
import "pkg/builtins/rt"
import "pkg/xmfv"

type Box struct { N int }

func main() {
	var c @Box = make(Box)
	c.N = 42
	var cp *uint8 = bit_cast(*uint8, c)
	testing.Println(rt.Refcount(cp))               // 1 — only the local c
	var f @func() int = func() int { return c.N }  // closure captures c -> 2
	testing.Println(rt.Refcount(cp))               // 2
	testing.Println(xmfv.CallN(f, 5))              // 42 (5 cross-mode calls)
	testing.Println(rt.Refcount(cp))               // 2 — balanced, no over-release/leak
}
EOF

# ---- last-reference program: native code releases a bytecode CAPTURING closure ----
# A bytecode closure handed to native xmfv.Keep outlives the VM's own copies, so
# native code releases its last reference: rt.RefDec calls the destructor in the
# closure's vtable slot 0, which must release the closure's struct -- the captured
# Box goes back to refcount 1 -- rather than crash.  A closure over an int alone
# has no managed captures; a second one, measured with rt.LiveBlocks, shows its
# record and struct freed (0).
cat > "$TMP/prog3.bn" <<'EOF'
package "main"

import "pkg/builtins/rt"
import "pkg/builtins/testing"
import "pkg/xmfv"

type Box struct { N int }

// keepBox hands native code a closure capturing c; the VM's copies of it are
// released when keepBox returns.
func keepBox(c @Box) {
	var f @func() int = func() int { return c.N }
	xmfv.Keep(f)
}

// keepInt hands native code a closure capturing n alone.
func keepInt(n int) {
	var f @func() int = func() int { return n + 1 }
	xmfv.Keep(f)
}

func main() {
	var c @Box = make(Box)
	c.N = 42
	var cp *uint8 = bit_cast(*uint8, c)
	keepBox(c)
	testing.Println(rt.Refcount(cp)) // 2: c and the closure's capture
	testing.Println(xmfv.CallKept()) // 42
	keepInt(7) // native code releases the Box closure's last reference
	testing.Println(rt.Refcount(cp)) // 1
	testing.Println(xmfv.CallKept()) // 8
	xmfv.Drop()
	var base int = rt.LiveBlocks()
	keepInt(9)
	var r int = xmfv.CallKept()
	xmfv.Drop()
	testing.Println(rt.LiveBlocks() - base) // 0: the record and its struct freed
	testing.Println(r) // 10
}
EOF

# ---- owned-argument programs: a callee that never starts ----
# Native code hands a bytecode function an argument the callee owns -- a W (a copy
# whose @Box field it RefIncs) or a @Getter (a reference it acquires).  smallW /
# smallG start and release it themselves; bigW / bigG have a first frame (an array
# of 4,000,000 ints) that does not fit the VM's 8 MiB stack, so the call faults
# before they start, and the trampoline must release it: the Box's refcount is back
# where it was (0) in both cases, then the fault ends the program.
cat > "$TMP/prog4.bn" <<'EOF'
package "main"

import "pkg/builtins/testing"
import "pkg/xmfv"

func smallW(w xmfv.W) int { return w.B.N }

func bigW(w xmfv.W) int {
	var a [4000000]int
	a[0] = w.B.N
	return a[0]
}

func main() {
	var b @xmfv.Box = make(xmfv.Box)
	b.N = 5
	testing.Println(xmfv.CallW(smallW, b)) // 0, then 5
	testing.Println(xmfv.CallW(bigW, b)) // 0, then the fault
}
EOF

cat > "$TMP/prog5.bn" <<'EOF'
package "main"

import "pkg/builtins/testing"
import "pkg/xmfv"

func smallG(g @xmfv.Getter) int { return g.Get() }

func bigG(g @xmfv.Getter) int {
	var a [4000000]int
	a[0] = g.Get()
	return a[0]
}

func main() {
	var b @xmfv.Box = make(xmfv.Box)
	b.N = 6
	testing.Println(xmfv.CallG(smallG, b)) // 0, then 6
	testing.Println(xmfv.CallG(bigG, b)) // 0, then the fault
}
EOF

# ---- a callee wider than the trampoline ----
# The trampolines a compiled caller reaches carry seven argument words: a closure
# taking seven, after its capture, runs with all of them; sum8 takes eight, so the call
# stops the program rather than run sum8 with k = 0 (which printed 28, not 828).
cat > "$TMP/prog6.bn" <<'EOF'
package "main"

import "pkg/builtins/testing"
import "pkg/xmfv"

func sum8(a int, b int, c int, d int, e int, g int, h int, k int) int {
	return a + b + c + d + e + g + h + k * 100
}

func main() {
	var n int = 1000
	var seven @func(int, int, int, int, int, int, int) int = func(a int, b int, c int, d int,
			e int, g int, h int) int {
		return n + a + b + c + d + e + g + h * 100
	}
	testing.Println(xmfv.Call7(seven)) // 1721: the capture and all seven words
	testing.Println(xmfv.Call8(sum8))
}
EOF

# ---- build gen1, then the host (with the fixture on the search paths) ----
build_gen1
IFACES="$("$BINATE_DIR/scripts/binate-paths.sh" --iface --base "$BINATE_DIR" --prepend "$I_ROOT")"
IMPLS="$("$BINATE_DIR/scripts/binate-paths.sh" --impl --base "$BINATE_DIR" --prepend "$L_ROOT")"
HOST_BIN="$TMP/host-bin"
echo "Building cross-mode func-value host..."
build_out=$("$GEN1_COMPILER" -I "$IFACES" -L "$IMPLS" \
    --build-dir "$BUILD_DIR" -o "$HOST_BIN" "$HOST_DIR" 2>&1) || true
if [ ! -x "$HOST_BIN" ]; then
    echo "FAIL: host build"
    echo "$build_out"
    exit 1
fi

PASSES=0
FAILS=0
FAIL_NAMES=""

check_eq() {
    label="$1"; actual="$2"; expected="$3"
    if [ "$actual" = "$expected" ]; then
        echo "PASS: $label"
        PASSES=$((PASSES + 1))
    else
        echo "FAIL: $label"
        echo "  expected: $(printf '%s' "$expected" | tr '\n' '|')"
        echo "  actual:   $(printf '%s' "$actual" | tr '\n' '|')"
        FAILS=$((FAILS + 1))
        FAIL_NAMES="$FAIL_NAMES $label"
    fi
}

# The multi-return line (11022) is the pinned path: if producerMR's func value
# carries the one-word TrampolineScalar, the native retbuf-shape call lands its
# retbuf pointer in `data` and the run aborts with a closure-record-tag vmPanic
# (no 11022 line).  The scalar line (7) is the control.
out=$("$HOST_BIN" "$TMP/prog.bn" "$IFACES" "$IMPLS" 2>&1) || true
check_eq "cross-mode-funcvalue-dispatch" "$out" "11022
7"

# Captured-@func refcount balance: the trampoline round-trip for a
# native call to a captured bytecode @func must not perturb the captured managed
# value's refcount.  A stray RefDec per call would drop the final sample below 2
# (and, at 5 calls, free the Box mid-run -> wrong 42 / crash); a stray RefInc
# would push it above 2.
out=$("$HOST_BIN" "$TMP/prog2.bn" "$IFACES" "$IMPLS" 2>&1) || true
check_eq "cross-mode-captured-funcvalue-refcount-balance" "$out" "1
2
42
2"

# Native code releasing a bytecode closure's last reference calls the destructor
# in its vtable slot 0; a slot holding no callable handle faults after the 42 line.
out=$("$HOST_BIN" "$TMP/prog3.bn" "$IFACES" "$IMPLS" 2>&1) || true
check_eq "cross-mode-closure-last-release-native" "$out" "2
42
1
8
0
10"

# A bytecode callee that never starts (its first frame does not fit): the
# trampoline releases the W / @Getter it was handed, so the Box's refcount moves by
# 0, as after smallW / smallG; without the release it moves by 1 (a leak).
out=$("$HOST_BIN" "$TMP/prog4.bn" "$IFACES" "$IMPLS" 2>&1) || true
check_eq "cross-mode-unstarted-callee-releases-struct-arg" "$out" "0
5
0
runtime error: stack overflow"
out=$("$HOST_BIN" "$TMP/prog5.bn" "$IFACES" "$IMPLS" 2>&1) || true
check_eq "cross-mode-unstarted-callee-releases-iface-arg" "$out" "0
6
0
runtime error: stack overflow"

# A callee taking more argument words than the trampoline carries stops the program
# (vmPanic) instead of running with zeroes for the words past the seventh.
out=$("$HOST_BIN" "$TMP/prog6.bn" "$IFACES" "$IMPLS" 2>&1) || true
check_eq "cross-mode-callee-wider-than-trampoline-stops" "$out" "1721
panic: vm: a compiled caller passes a bytecode function at most 7 argument words, and this one \
takes more: main.sum8"

echo ""
echo "=== Summary: $PASSES passed, $FAILS failed ==="
if [ "$FAILS" -ne 0 ]; then
    echo "Failed:$FAIL_NAMES"
    exit 1
fi
