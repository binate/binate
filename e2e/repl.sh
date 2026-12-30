#!/bin/sh
# e2e/repl.sh — End-to-end test for `bni --repl`.
#
# Builds bni via builder-comp, creates a tiny fixture module that defines a
# `helper` function, then drives the REPL via piped stdin and
# compares output byte-for-byte against expectations.
#
# Covers, among others:
#   - bare-statement evaluation against the loaded module's scope
#     (calling a func defined in the loaded file)
#   - multi-statement single-line input (locals visible across
#     semicolon-separated stmts in the same turn)
#   - error recovery: an undefined-name error is reported and the
#     session continues working on the next turn
#   - declarations typed at the prompt, forward references that park
#     until the missing name arrives, redefinition, and mid-session
#     imports
#
# Exit 0 on full pass; non-zero with per-case diagnostics on
# failure.

set -u

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BINATE_DIR="$(dirname "$SCRIPT_DIR")"

if [ ! -d "$BINATE_DIR/pkg" ]; then
    echo "FAIL: BINATE_DIR not a binate repo: $BINATE_DIR" >&2
    exit 1
fi

TMP="$(mktemp -d "${TMPDIR:-/tmp}/binate_e2e_repl.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

BNI_BIN="$TMP/bni"
BUILD_DIR="$TMP/build"
mkdir -p "$BUILD_DIR"
FIXTURE="$TMP/fixture.bn"

# ----- Build bni via BUILDER → gen1 → bni -----
# Two-stage to keep current-source's mangled-symbol literals out of
# the BUILDER's emit shape; gen1 is BUILDER-built (linked against
# the BUILDER's C runtime) but its codegen is CURRENT source's, so
# gen1's bni output uses current literals + the checkout's runtime.
# See scripts/build-bni.sh for the same pattern.
echo "Building bni via builder-comp (BUILDER → gen1 → bni)..."
BUILDER="$("$BINATE_DIR/scripts/fetch-builder.sh")"
BUILDER_LIB="$("$BINATE_DIR/scripts/fetch-builder.sh" --lib)"
GEN1_DIR="$BUILD_DIR/gen1"
GEN1_BNC="$GEN1_DIR/bnc"
mkdir -p "$GEN1_DIR/build"

# Stage 1's -I/-L resolve cmd/bnc's builtin + stdlib deps from the
# BUILDER's frozen bundle only (--base "$BUILDER_LIB" --prepend "$BINATE_DIR"):
# the bnc source cone may only use features the BUILDER has, so source copies
# aren't used and there is no fallback (a not-yet-in-BUILDER feature like `same`
# in std/errors would otherwise fail the build).  Full rationale + lockstep:
# scripts/lib/build-compilers.sh build_gen1.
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

build_log=$("$GEN1_BNC" \
    -I "$("$BINATE_DIR/scripts/binate-paths.sh" --iface --base "$BINATE_DIR")" \
    -L "$("$BINATE_DIR/scripts/binate-paths.sh" --impl --base "$BINATE_DIR")" \
    --build-dir "$BUILD_DIR" \
    -o "$BNI_BIN" "$BINATE_DIR/cmd/bni" 2>&1)
if [ ! -x "$BNI_BIN" ]; then
    echo "FAIL: bni build failed:"
    echo "$build_log"
    exit 1
fi
echo "Built: $BNI_BIN"

# ----- Fixture: tiny module with a callable helper plus a
# loaded-module struct type so REPL cases can attach methods
# to it without first declaring a fresh prompt-defined type. ---
cat > "$FIXTURE" <<'EOF'
package "main"

import "pkg/builtins/testing"

type Box struct { V int }

func helper(x int) int {
    return x * 2
}

func main() {
    // Unused — REPL never invokes main.  Defined to satisfy the
    // loader's expectation of a main entry point.
    testing.Println(helper(0))
}
EOF

# ----- Sibling package fixture for the mid-session
# imports cases.  The main fixture above does NOT import
# pkg/repldemo — that's the whole point: the user types
# `import "pkg/repldemo"` at the prompt and the loader pulls
# it in lazily.  The package lives under $TMP so the test's
# -I/-L paths see it. ---
mkdir -p "$TMP/pkg/repldemo"
cat > "$TMP/pkg/repldemo.bni" <<'EOF'
package "pkg/repldemo"

func Double(x int) int
EOF
cat > "$TMP/pkg/repldemo/repldemo.bn" <<'EOF'
package "pkg/repldemo"

func Double(x int) int {
    return x + x
}
EOF

# ----- A package whose floating-point constant expression names its own import,
# which the session does not import: read at the prompt, it has its value. ---
mkdir -p "$TMP/pkg/rcbase" "$TMP/pkg/rcexpr"
cat > "$TMP/pkg/rcbase.bni" <<'EOF'
package "pkg/rcbase"

const B float64 = 1.5
EOF
cat > "$TMP/pkg/rcbase/rcbase.bn" <<'EOF'
package "pkg/rcbase"
EOF
cat > "$TMP/pkg/rcexpr.bni" <<'EOF'
package "pkg/rcexpr"

import "pkg/rcbase"

const X float64 = rcbase.B * 2.0
EOF
cat > "$TMP/pkg/rcexpr/rcexpr.bn" <<'EOF'
package "pkg/rcexpr"
EOF
mkdir -p "$TMP/pkg/rcother"
cat > "$TMP/pkg/rcother.bni" <<'EOF'
package "pkg/rcother"

const B float64 = 100.25
EOF
cat > "$TMP/pkg/rcother/rcother.bn" <<'EOF'
package "pkg/rcother"
EOF

# ----- Two packages declaring the same names differently, for an import that
# takes the name of another. ---
mkdir -p "$TMP/pkg/replpa" "$TMP/pkg/replpb"
cat > "$TMP/pkg/replpa.bni" <<'EOF'
package "pkg/replpa"

type T struct { A int }

func F() int

func (t *T) Get() int
EOF
cat > "$TMP/pkg/replpa/replpa.bn" <<'EOF'
package "pkg/replpa"

func F() int { return 1 }

func (t *T) Get() int { return t.A }
EOF
cat > "$TMP/pkg/replpb.bni" <<'EOF'
package "pkg/replpb"

type T struct { A int; B int }

func F() int

func (t *T) Get() int
EOF
cat > "$TMP/pkg/replpb/replpb.bn" <<'EOF'
package "pkg/replpb"

func F() int { return 2 }

func (t *T) Get() int { return t.A + 100 }
EOF

# ----- A package with a generic struct and a function returning one of its
# instantiations: a prompt variable inferred from it is typed as that
# instantiation. ---
mkdir -p "$TMP/pkg/replgen"
cat > "$TMP/pkg/replgen.bni" <<'EOF'
package "pkg/replgen"

type Cell[T any] struct {
    v T
}

func (c *Cell[T]) Get() T { return c.v }

func MkCell(v int) Cell[int]
EOF
cat > "$TMP/pkg/replgen/replgen.bn" <<'EOF'
package "pkg/replgen"

func MkCell(v int) Cell[int] {
    var c Cell[int]
    c.v = v
    return c
}
EOF

# ----- A package importing one that does not exist (pkg/replnosuch), so it never
# loads. ---
mkdir -p "$TMP/pkg/replbaddep"
cat > "$TMP/pkg/replbaddep.bni" <<'EOF'
package "pkg/replbaddep"

func F() int
EOF
cat > "$TMP/pkg/replbaddep/replbaddep.bn" <<'EOF'
package "pkg/replbaddep"

import "pkg/replnosuch"

func F() int { return replnosuch.G() }
EOF

# ----- A package whose generic function's body calls into another package
# that the session never imports — a struct-returning function, a constant and
# an impl the body upcasts through: the body monomorphized at the prompt needs
# that package's signatures, constants and impls. ---
mkdir -p "$TMP/pkg/replgdep" "$TMP/pkg/replgbody"
cat > "$TMP/pkg/replgdep.bni" <<'EOF'
package "pkg/replgdep"

type Pt struct {
    X int
    Y int
}

func Inner(n int) Pt

const K int = 40

interface Sizer {
    Size() int
}

type Box struct {
    N int
}

func (b *Box) Size() int

impl *Box : Sizer
EOF
cat > "$TMP/pkg/replgdep/replgdep.bn" <<'EOF'
package "pkg/replgdep"

func Inner(n int) Pt { return Pt{X: n, Y: n + 1} }

func (b *Box) Size() int { return b.N * 100 }
EOF
cat > "$TMP/pkg/replgbody.bni" <<'EOF'
package "pkg/replgbody"

import "pkg/replgdep"

func Outer[T any](n int) int {
    var p replgdep.Pt = replgdep.Inner(n)
    var b replgdep.Box = replgdep.Box{N: n}
    var s *replgdep.Sizer = &b
    return p.X + p.Y + replgdep.K + s.Size()
}
EOF
cat > "$TMP/pkg/replgbody/replgbody.bn" <<'EOF'
package "pkg/replgbody"
EOF
GBODY_FIXTURE="$TMP/gbody_fixture.bn"
cat > "$GBODY_FIXTURE" <<'EOF'
package "main"

import "pkg/builtins/testing"
import "pkg/replgbody"

func main() {
    testing.Println(replgbody.Outer[int](1))
}
EOF

# ----- Two packages whose names share the last segment `lib`: the local
# single-segment package "lib" and pkg/other/lib.  A prompt import of one must
# rebind `lib` away from the other, and an explicit alias must be honored. ---
mkdir -p "$TMP/lib" "$TMP/pkg/other/lib"
cat > "$TMP/lib.bni" <<'EOF'
package "lib"

type T struct { X int }

const K int = 1000
EOF
cat > "$TMP/lib/lib.bn" <<'EOF'
package "lib"
EOF
cat > "$TMP/pkg/other/lib.bni" <<'EOF'
package "pkg/other/lib"

type T struct {
    A int
    B int
    C int
}

const K int = 7
EOF
cat > "$TMP/pkg/other/lib/lib.bn" <<'EOF'
package "pkg/other/lib"
EOF
OTHERLIB_FIXTURE="$TMP/otherlib_fixture.bn"
cat > "$OTHERLIB_FIXTURE" <<'EOF'
package "main"

import "pkg/builtins/testing"
import "pkg/other/lib"

func main() {
    testing.Println(lib.K)
}
EOF
# A main file with a generic type its parameterized impls cover, and an instance of
# it, for the cases on a redefinition of a method an impl covers.
PIMPL_FIXTURE="$TMP/pimpl_fixture.bn"
cat > "$PIMPL_FIXTURE" <<'EOF'
package "main"

import "pkg/builtins/testing"

interface Sizer { Size() int }

interface Namer { Name() int }

type Cell[T any] struct { v T }

func (b *Cell[T]) Size() int { return 1 }

func (b Cell[T]) Name() int { return 3 }

impl *Cell[T] : Sizer

impl *Cell[T] : Namer

interface Ager { Age() int }

interface Big : Sizer, Ager { Extra() int }

type Pair[T any] struct { k int }

func (p *Pair[T]) Size() int { return 1 + p.k }

func (p *Pair[T]) Age() int { return 200 + p.k }

func (p *Pair[T]) Extra() int { return 4 }

impl *Pair[T] : Big

var a Cell[int]

func main() {
    testing.Println(0)
}
EOF
# A main file with generic types whose value-receiver methods implement an
# interface -- a named int, and a struct holding a managed pointer -- and an
# instance of one, for the cases on an interface call through an instance whose
# methods are emitted at the prompt.
RECV_FIXTURE="$TMP/recv_fixture.bn"
cat > "$RECV_FIXTURE" <<'EOF'
package "main"

import "pkg/builtins/testing"

interface Sizer { Size() int }

type Num[T any] int

func (n Num[T]) Size() int { return 1 + cast(int, n) }

impl Num[T] : Sizer

type Holder[T any] struct { p @int }

func (h Holder[T]) Size() int { return *h.p }

impl Holder[T] : Sizer

var a Num[int]

func main() {
    testing.Println(0)
}
EOF
# A package with such a generic type, for a prompt import of it.
mkdir -p "$TMP/pkg/replrecv"
cat > "$TMP/pkg/replrecv.bni" <<'EOF'
package "pkg/replrecv"

interface Sizer { Size() int }

type G[T any] int

func (g G[T]) Size() int { return 10 + cast(int, g) }

impl G[T] : Sizer
EOF
cat > "$TMP/pkg/replrecv/replrecv.bn" <<'EOF'
package "pkg/replrecv"
EOF
ALIASLIB_FIXTURE="$TMP/aliaslib_fixture.bn"
cat > "$ALIASLIB_FIXTURE" <<'EOF'
package "main"

import "pkg/builtins/testing"
import L "lib"

func main() {
    testing.Println(L.K)
}
EOF

# ----- An impl whose receiver is spelled through the package's own alias of
# another package's type: pkg/aliaslib's `type LS = aliashome.S; impl *LS : Loc`
# is aliashome.S's impl. ---
mkdir -p "$TMP/pkg/aliashome" "$TMP/pkg/aliaslib"
cat > "$TMP/pkg/aliashome.bni" <<'EOF'
package "pkg/aliashome"

type S struct { N int }

func (s *S) Label() int

func MkS(n int) S
EOF
cat > "$TMP/pkg/aliashome/aliashome.bn" <<'EOF'
package "pkg/aliashome"

func (s *S) Label() int { return s.N * 10 }

func MkS(n int) S { return S{N: n} }
EOF
cat > "$TMP/pkg/aliaslib.bni" <<'EOF'
package "pkg/aliaslib"

import "pkg/aliashome"

type LS = aliashome.S

interface Loc {
    Label() int
}

impl *LS : Loc
EOF
cat > "$TMP/pkg/aliaslib/aliaslib.bn" <<'EOF'
package "pkg/aliaslib"
EOF

# ----- A package whose interface names an INDIRECTLY loaded package's generic
# interface as its parent — directly (pkg/gsub → pkg/gbase) and through an
# `expose` forwarder (pkg/gsubf → pkg/gfwd → pkg/gbase). ---
mkdir -p "$TMP/pkg/gbase" "$TMP/pkg/gsub" "$TMP/pkg/gfwd" "$TMP/pkg/gsubf"
cat > "$TMP/pkg/gbase.bni" <<'EOF'
package "pkg/gbase"

interface Base[T any] {
    Get() T
}
EOF
cat > "$TMP/pkg/gbase/gbase.bn" <<'EOF'
package "pkg/gbase"
EOF
cat > "$TMP/pkg/gfwd.bni" <<'EOF'
package "pkg/gfwd"

expose "pkg/gbase"
EOF
cat > "$TMP/pkg/gfwd/gfwd.bn" <<'EOF'
package "pkg/gfwd"
EOF
for sub in gsub gsubf; do
    if [ "$sub" = gsub ]; then dep=gbase; else dep=gfwd; fi
    cat > "$TMP/pkg/$sub.bni" <<EOF
package "pkg/$sub"

import "pkg/$dep"

interface Sub : $dep.Base[int] {
    Extra() int
}

type S struct { v int }

func (s *S) Get() int

func (s *S) Extra() int

impl *S : Sub

func MkS(n int) S
EOF
    cat > "$TMP/pkg/$sub/$sub.bn" <<EOF
package "pkg/$sub"

func (s *S) Get() int { return s.v }

func (s *S) Extra() int { return s.v + 1 }

func MkS(n int) S { return S{v: n} }
EOF
done

# ----- A forwarder (pkg/vfwd) exposing a package (pkg/vlib) with a function, a
# variable, a constant and a type with a method and an impl, and a forwarder
# (pkg/vfwd2) exposing pkg/vfwd, all imported only at the prompt. ---
mkdir -p "$TMP/pkg/vlib" "$TMP/pkg/vfwd" "$TMP/pkg/vfwd2"
cat > "$TMP/pkg/vlib.bni" <<'EOF'
package "pkg/vlib"

func Add(a int, b int) int

var Version int

const MAX int = 42

type S struct { v int }

func (s *S) Get() int

interface Getter {
    Get() int
}

impl *S : Getter

func MkS(n int) S
EOF
cat > "$TMP/pkg/vlib/vlib.bn" <<'EOF'
package "pkg/vlib"

func Add(a int, b int) int { return a + b }

var Version int = 9

func (s *S) Get() int { return s.v }

func MkS(n int) S { return S{v: n} }
EOF
cat > "$TMP/pkg/vfwd.bni" <<'EOF'
package "pkg/vfwd"

expose "pkg/vlib"
EOF
cat > "$TMP/pkg/vfwd/vfwd.bn" <<'EOF'
package "pkg/vfwd"
EOF
cat > "$TMP/pkg/vfwd2.bni" <<'EOF'
package "pkg/vfwd2"

expose "pkg/vfwd"
EOF
cat > "$TMP/pkg/vfwd2/vfwd2.bn" <<'EOF'
package "pkg/vfwd2"
EOF

# ----- A package (pkg/valias) that imports pkg/vlib under another name and
# declares a type alias named vlib, and a fixture importing the forwarder
# pkg/vfwd. ---
mkdir -p "$TMP/pkg/valias"
cat > "$TMP/pkg/valias.bni" <<'EOF'
package "pkg/valias"

func Run() int
EOF
cat > "$TMP/pkg/valias/valias.bn" <<'EOF'
package "pkg/valias"

import v "pkg/vlib"

type P struct { x int }

func (p P) Add(a int, b int) int { return p.x + a + b }

type vlib = P

// vlib.Add is P's method: this package names pkg/vlib v.
func Run() int {
    var g *func(P, int, int) int = vlib.Add
    return g(P{x: 1}, 2, 3) + v.Add(0, 0)
}
EOF
# ----- A package with a single-segment path (locv), a forwarder exposing it
# (pkg/lfwd), and a package (pkg/lalias) that imports it under another name and
# declares a type alias named locv. ---
mkdir -p "$TMP/locv" "$TMP/pkg/lfwd" "$TMP/pkg/lalias"
cat > "$TMP/locv.bni" <<'EOF'
package "locv"

func Add(a int, b int) int

var Mul *func(int, int) int
EOF
cat > "$TMP/locv/locv.bn" <<'EOF'
package "locv"

func Add(a int, b int) int { return a + b + 1000 }

func mul(a int, b int) int { return a * b + 5000 }

var Mul *func(int, int) int = mul
EOF
cat > "$TMP/pkg/lfwd.bni" <<'EOF'
package "pkg/lfwd"

expose "locv"
EOF
cat > "$TMP/pkg/lfwd/lfwd.bn" <<'EOF'
package "pkg/lfwd"
EOF
cat > "$TMP/pkg/lalias.bni" <<'EOF'
package "pkg/lalias"

func Run() int
EOF
cat > "$TMP/pkg/lalias/lalias.bn" <<'EOF'
package "pkg/lalias"

import v "locv"

type P struct { x int }

func (p P) Add(a int, b int) int { return p.x * 100 + a + b }

func (p P) Mul(a int, b int) int { return p.x * 1000 + a * b }

type locv = P

// locv.Add and locv.Mul are P's methods: this package names its import of locv v.
func Run() int {
    var g *func(P, int, int) int = locv.Add
    return g(P{x: 1}, 2, 3) + v.Add(0, 0) + locv.Mul(P{x: 2}, 3, 4)
}
EOF
VFWD_FIXTURE="$TMP/vfwd_fixture.bn"
cat > "$VFWD_FIXTURE" <<'EOF'
package "main"

import "pkg/builtins/testing"
import "pkg/vfwd"

func main() {
    testing.Println(vfwd.MAX)
}
EOF

# ----- A generic type with a generic-receiver impl of pkg/gbase's generic
# interface: boxing an instantiation at the prompt mints its impl row on the
# session module. ---
mkdir -p "$TMP/pkg/gcur"
cat > "$TMP/pkg/gcur.bni" <<'EOF'
package "pkg/gcur"

import "pkg/gbase"

type Cursor[T any] struct { v T }

func (c *Cursor[T]) Get() T { return c.v }

impl *Cursor[T] : gbase.Base[T]

func MkInt(n int) Cursor[int]
EOF
cat > "$TMP/pkg/gcur/gcur.bn" <<'EOF'
package "pkg/gcur"

func MkInt(n int) Cursor[int] { return Cursor[int]{v: n} }
EOF

# ----- A package exporting a generic function (its body in the .bni). ---
mkdir -p "$TMP/pkg/gfn"
cat > "$TMP/pkg/gfn.bni" <<'EOF'
package "pkg/gfn"

func Pick[T any](x T) T { return x }
EOF
cat > "$TMP/pkg/gfn/gfn.bn" <<'EOF'
package "pkg/gfn"
EOF

# ----- A package that fails type-checking (its interface names an undefined
# generic parent) next to a clean dependency (pkg/gbase) that is lowered. ---
mkdir -p "$TMP/pkg/gbad"
cat > "$TMP/pkg/gbad.bni" <<'EOF'
package "pkg/gbad"

import "pkg/gbase"

interface Bad : gbase.Nope[int] {
    X() int
}
EOF
cat > "$TMP/pkg/gbad/gbad.bn" <<'EOF'
package "pkg/gbad"
EOF

# ----- pkg/rsecret names a `secret` it neither declares nor imports, in its .bn
# and in its interface's generic body: it fails type-checking even when the
# session has declared a `secret` at the prompt. ---
mkdir -p "$TMP/pkg/rsecret"
cat > "$TMP/pkg/rsecret.bni" <<'EOF'
package "pkg/rsecret"

// Get returns 5.
func Get() int

// Echo returns x, holding a secret meanwhile.
func Echo[T any](x T) T {
    var s secret
    _ = s
    return x
}
EOF
cat > "$TMP/pkg/rsecret/rsecret.bn" <<'EOF'
package "pkg/rsecret"

func use(x @secret) {}

func Get() int { return 5 }
EOF

# ----- pkg/gbaddep imports the failing pkg/gbad; pkg/xa/x and pkg/xb/x share
# the short name `x`, and pkg/xb/x fails type-checking. ---
mkdir -p "$TMP/pkg/gbaddep" "$TMP/pkg/xa/x" "$TMP/pkg/xb/x"
cat > "$TMP/pkg/gbaddep.bni" <<'EOF'
package "pkg/gbaddep"

import "pkg/gbad"

func G() int
EOF
cat > "$TMP/pkg/gbaddep/gbaddep.bn" <<'EOF'
package "pkg/gbaddep"

func G() int { return 1 }
EOF
cat > "$TMP/pkg/xa/x.bni" <<'EOF'
package "pkg/xa/x"

func G(n int) int
EOF
cat > "$TMP/pkg/xa/x/x.bn" <<'EOF'
package "pkg/xa/x"

func G(n int) int { return n + 100 }
EOF
cat > "$TMP/pkg/xb/x.bni" <<'EOF'
package "pkg/xb/x"

func G(a int, b int) int

func F() int
EOF
cat > "$TMP/pkg/xb/x/x.bn" <<'EOF'
package "pkg/xb/x"

func G(a int, b int) int { return a + b }

func F() int { return "not an int" }
EOF

# ----- Bad fixture: a module with a setup-time type error (a
# top-level var whose initializer references an undefined name).
# NewReplSession surfaces this as a ReplError VALUE that the CLI
# shell prints and exits on, BEFORE the banner — see the
# setup-type-error case below. ---
BAD_FIXTURE="$TMP/bad_fixture.bn"
cat > "$BAD_FIXTURE" <<'EOF'
package "main"

import "pkg/builtins/testing"

var bad int = undefinedThing

func main() {
    testing.Println(bad)
}
EOF

# ----- Twice-importing fixture: its file imports pkg/builtins/testing twice,
# which is an error (spec pkg.import.once) though the loader's merge of the
# program's files holds the import once — see the setup-import-twice case. ---
TWICE_FIXTURE="$TMP/twice_fixture.bn"
cat > "$TWICE_FIXTURE" <<'EOF'
package "main"

import "pkg/builtins/testing"
import "pkg/builtins/testing"

func main() {
    testing.Println(1)
}
EOF

# ----- No-`testing` fixture: it does NOT import pkg/builtins/testing, so a
# prompt `import "pkg/builtins/testing"` is a genuine FIRST-time mid-session
# import of that injected package (exercises RegisterImportFuncSigs — the
# prompt then knows testing.Println is `...*any` variadic). ---
NOTESTING_FIXTURE="$TMP/notesting_fixture.bn"
cat > "$NOTESTING_FIXTURE" <<'EOF'
package "main"

func helper(x int) int {
    return x * 2
}

func main() {
}
EOF

# ----- A fixture whose generic prints through the file's own import. -----
IMPFILE_FIXTURE="$TMP/impfile_fixture.bn"
cat > "$IMPFILE_FIXTURE" <<'EOF'
package "main"

import "pkg/builtins/testing"

func show[X any](x X) {
    testing.Println(x)
}

func main() {
}
EOF

# ----- Forward-declaring fixture: its file declares `type T` and `type U` and
# defines them nowhere, so a prompt may define them; hold drops a nil `@T`, and
# release drops the `@U` keep held. ---
FWD_FIXTURE="$TMP/fwd_fixture.bn"
cat > "$FWD_FIXTURE" <<'EOF'
package "main"

import "pkg/builtins/rt"
import "pkg/builtins/testing"

type T

type U

var held @U

func hold() int {
    var p @T = nil
    _ = p
    return 1
}

func keep(p @U) {
    held = p
}

func release() {
    held = nil
}

func main() {
}
EOF

PASSES=0
FAILS=0
FAIL_NAMES=""

# Run a REPL session with `input` piped on stdin, compare combined
# stdout+stderr against `expected` (exact match including trailing
# newlines and prompt spaces).
run_repl() {
    label="$1"
    input="$2"
    expected="$3"
    fixture="${4:-$FIXTURE}"
    actual=$(printf '%s' "$input" | "$BNI_BIN" --repl \
        -I "$("$BINATE_DIR/scripts/binate-paths.sh" --iface --base "$BINATE_DIR")" -L "$("$BINATE_DIR/scripts/binate-paths.sh" --impl --base "$BINATE_DIR")" \
        -I "$TMP" -L "$TMP" \
        -main-file "$fixture" 2>&1)
    if [ "$actual" = "$expected" ]; then
        echo "PASS: $label"
        PASSES=$((PASSES + 1))
    else
        echo "FAIL: $label"
        echo "  expected:"
        printf '%s\n' "$expected" | sed 's/^/    /'
        echo "  actual:"
        printf '%s\n' "$actual" | sed 's/^/    /'
        FAILS=$((FAILS + 1))
        FAIL_NAMES="$FAIL_NAMES $label"
    fi
}

# run_repl_setup_error runs the REPL against a fixture with a setup-time
# error.  NewReplSession returns such errors as VALUES; the
# CLI shell prints them and exits non-zero BEFORE the banner.  Assert the
# error fragment appears, the banner does NOT (proving the prompt was
# never reached), and the exit status is non-zero.  (loadBuiltinBNIs
# reads .bni files from disk, so this path can't be reached from a unit
# test — e2e is its home.)
run_repl_setup_error() {
    label="$1"
    fixture="$2"
    expect_fragment="$3"
    actual=$(printf '' | "$BNI_BIN" --repl \
        -I "$("$BINATE_DIR/scripts/binate-paths.sh" --iface --base "$BINATE_DIR")" -L "$("$BINATE_DIR/scripts/binate-paths.sh" --impl --base "$BINATE_DIR")" \
        -I "$TMP" -L "$TMP" \
        -main-file "$fixture" 2>&1)
    ec=$?
    if printf '%s' "$actual" | grep -qF "$expect_fragment" \
            && ! printf '%s' "$actual" | grep -qF "$BANNER" \
            && [ "$ec" -ne 0 ]; then
        echo "PASS: $label"
        PASSES=$((PASSES + 1))
    else
        echo "FAIL: $label (exit=$ec)"
        echo "  expected: output contains '$expect_fragment', no banner, nonzero exit"
        echo "  actual:"
        printf '%s\n' "$actual" | sed 's/^/    /'
        FAILS=$((FAILS + 1))
        FAIL_NAMES="$FAIL_NAMES $label"
    fi
}

# run_repl_import_rejected drives a mid-session `import` of a package the VM
# cannot interpret (a __c_call package like pkg/std/os).  The import must surface
# the clean frontend type error (err_fragment) WITHOUT aborting the session — a
# follow-up turn still evaluates (survive_fragment).  Fragment-based (not exact)
# because the error enumerates every os __c_call site with absolute .bn paths.
run_repl_import_rejected() {
    label="$1"
    input="$2"
    err_fragment="$3"
    survive_fragment="$4"
    actual=$(printf '%s' "$input" | "$BNI_BIN" --repl \
        -I "$("$BINATE_DIR/scripts/binate-paths.sh" --iface --base "$BINATE_DIR")" -L "$("$BINATE_DIR/scripts/binate-paths.sh" --impl --base "$BINATE_DIR")" \
        -I "$TMP" -L "$TMP" \
        -main-file "$FIXTURE" 2>&1)
    if printf '%s' "$actual" | grep -qF "$err_fragment" \
            && printf '%s' "$actual" | grep -qF "$survive_fragment"; then
        echo "PASS: $label"
        PASSES=$((PASSES + 1))
    else
        echo "FAIL: $label"
        echo "  expected: output contains '$err_fragment' AND '$survive_fragment'"
        echo "  actual:"
        printf '%s\n' "$actual" | sed 's/^/    /'
        FAILS=$((FAILS + 1))
        FAIL_NAMES="$FAIL_NAMES $label"
    fi
}

# Banner + trailing prompt are constant across cases.  REPL emits
# "> " before each line read; on EOF it prints a final newline and
# exits, so every transcript ends with `> \n`.
BANNER="Binate REPL. Ctrl-D to exit."

# --- Case 1: basic call into the loaded module. ---
run_repl "basic-call" \
"import \"pkg/builtins/testing\"
testing.Println(helper(7))
" \
"$BANNER
> package pkg/builtins/testing loaded
> 14
> "

# --- Case 2: multi-statement single-line input.  Locals (declared
# via short-var `:=`) are visible to later stmts in the same turn.
# Note: a leading `var` would route to the decl path rather than the
# stmt-list path; short-var stays on the stmt path. ---
run_repl "multi-stmt" \
"import \"pkg/builtins/testing\"
x := 5; x = x + 10; testing.Println(x)
" \
"$BANNER
> package pkg/builtins/testing loaded
> 15
> "

# --- Case 3: error recovery.  An undefined-name error is reported
# and the next turn still works against the loaded module. ---
run_repl "error-recovery" \
"import \"pkg/builtins/testing\"
undefined_name
testing.Println(helper(3))
" \
"$BANNER
> package pkg/builtins/testing loaded
> <repl>:1:1: undefined: undefined_name
> 6
> "

# --- An import's name is no value: a prompt declaration reading one as a value is
# an error, and the session goes on. ---
run_repl "package-name-not-a-value" \
"import \"pkg/builtins/testing\"
var v = testing
w := testing
testing.Println(helper(3))
" \
"$BANNER
> package pkg/builtins/testing loaded
> <repl>:1:9: testing is a package, not a value
> <repl>:1:6: testing is a package, not a value
> 6
> "

# --- Case 4: multi-line input.  Lines accumulate while brace
# depth is positive; continuation prompt is `... `; evaluation
# fires once `}` closes the block.  Output of the loop body
# concatenates onto the same prompt line as the leading `... `s. ---
run_repl "multi-line-for" \
"import \"pkg/builtins/testing\"
for i := 0; i < 3; i++ {
testing.Println(helper(i))
}
" \
"$BANNER
> package pkg/builtins/testing loaded
> ... ... 0
2
4
> "

# --- Case 5: braces inside a string literal must NOT trigger
# multi-line accumulation.  This input is one balanced line. ---
run_repl "braces-in-string" \
'import "pkg/builtins/testing"
testing.Println("hello {world}")
' \
"$BANNER
> package pkg/builtins/testing loaded
> hello {world}
> "

# --- Case 6: top-level `func` decl typed at the prompt
# persists, and a subsequent turn can call it. ---
run_repl "func-persists" \
"import \"pkg/builtins/testing\"
func double(x int) int { return x * 2 }
testing.Println(double(7))
" \
"$BANNER
> package pkg/builtins/testing loaded
> > 14
> "

# --- Case 7: two prompt-defined funcs where the second
# calls the first.  Verifies cross-decl call resolution works for
# REPL-introduced VMFuncs (not just for funcs from the loaded
# module). ---
run_repl "cross-decl-call" \
"import \"pkg/builtins/testing\"
func a(x int) int { return x + 1 }
func b(x int) int { return a(x) * 10 }
testing.Println(b(4))
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > 50
> "

# --- Case 8: struct-type decl (no managed fields)
# at the prompt registers the type so subsequent var decls
# and field reads work against it. ---
run_repl "type-struct" \
"import \"pkg/builtins/testing\"
type Point struct { X int; Y int }
var p Point
p.X = 10
p.Y = 20
testing.Println(p.X + p.Y)
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > 30
> "

# --- Case 8a: managed-field structs work end-to-end.
# `type T struct { S @[]int }` triggers dedup-aware emission
# of __dtor_T + __copy_T (and the field-type's __dtor_) into
# the module; the REPL driver lowers each new helper. ---
run_repl "type-managed-field" \
"import \"pkg/builtins/testing\"
type Bag struct { items @[]int }
var b Bag
b.items = make_slice(int, 3)
b.items[0] = 10; b.items[1] = 20; b.items[2] = 30
testing.Println(b.items[0] + b.items[1] + b.items[2])
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > 60
> "

# --- Case 8a1: an alias of a struct literal at the prompt is the
# anonymous struct itself: a value of the alias passes where the literal type is
# expected, and its fields read back. ---
run_repl "type-struct-alias" \
"import \"pkg/builtins/testing\"
type Anon = struct { a int8; b int8 }
func getB(s struct { a int8; b int8 }) int8 { return s.b }
var x Anon
x.b = 7
testing.Println(getB(x), x.b)
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > 7 7
> "

# --- Case 8a2: a top-level var initialized with a raw-slice
# literal keeps its elements: the literal's backing is a hidden module
# global (materialized before the var-init synthetic runs), not a slot on
# that one-shot function's stack — plain and managed elements alike, read
# after a later prompt entry has reused the stack. ---
run_repl "var-raw-slice-literal" \
"import \"pkg/builtins/testing\"
type Cell struct { b @int }
var gb *[]readonly Cell = *[]readonly Cell{Cell{b: box(5)}, Cell{b: box(6)}}
var g *[]readonly int = *[]readonly int{1, 2, 3}
var a [64]int = [64]int{9, 9, 9, 9}
testing.Println(g[0], g[1], g[2], *gb[0].b, *gb[1].b)
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > 1 2 3 5 6
> "

# --- Case 8b: methods on a prompt-defined type
# work end-to-end.  Pointer receiver mutates; value receiver
# reads.  Both invoked via the obj.M() selector path. ---
run_repl "method-on-prompt-type" \
"import \"pkg/builtins/testing\"
type Counter struct { n int }
func (c *Counter) Inc() { c.n = c.n + 1 }
func (c Counter) Get() int { return c.n }
var k Counter
k.Inc(); k.Inc(); k.Inc()
testing.Println(k.Get())
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > > 3
> "

# --- Case 8c: methods can also attach to a type
# defined in the loaded module (Box, from the fixture above),
# not just to types declared at the prompt.  The receiver
# resolution path is the same — type checker accepts any
# local named type. ---
run_repl "method-on-loaded-type" \
"import \"pkg/builtins/testing\"
func (b *Box) Doubled() int { return b.V * 2 }
var b Box
b.V = 21
testing.Println(b.Doubled())
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > 42
> "

# --- Case 8d: named non-struct type
# (`type Celsius int`).  No new IR-side state needed — the
# type checker owns the symbol via collectTypeDecl; reads
# / writes go through the underlying int. ---
run_repl "type-named-nonstruct" \
"import \"pkg/builtins/testing\"
type Celsius int
var t Celsius
t = 100
testing.Println(t)
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > 100
> "

# --- Case 9: a func decl with a body type error reports
# the error and does NOT register the symbol.  A subsequent turn
# is unaffected: helpers from the loaded module still work. ---
run_repl "bad-body-recovery" \
"import \"pkg/builtins/testing\"
func bad() bool { return 1 }
testing.Println(helper(11))
" \
"$BANNER
> package pkg/builtins/testing loaded
> <repl>:1:26: cannot assign untyped int to bool
> 22
> "

# --- Case 10 (const): single typed const persists and is
# usable from a subsequent stmt-list turn. ---
run_repl "const-typed" \
"import \"pkg/builtins/testing\"
const K int = 42
testing.Println(K)
" \
"$BANNER
> package pkg/builtins/testing loaded
> > 42
> "

# --- Case 11 (const): single untyped const persists and
# is usable in arithmetic combined with a later untyped const. ---
run_repl "const-untyped" \
"import \"pkg/builtins/testing\"
const A = 7
const B = 35
testing.Println(A + B)
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > 42
> "

# --- Case 12 (const): single-line grouped const block;
# both members register and are usable.  (Case 14 covers the
# multi-line const(...) form.) ---
run_repl "const-group-inline" \
"import \"pkg/builtins/testing\"
const ( A = 10; B = 20 )
testing.Println(A); testing.Println(B)
" \
"$BANNER
> package pkg/builtins/testing loaded
> > 10
20
> "

# --- Case 13 (const): a const can be referenced inside a
# func decl typed at the prompt.  Registration ordering: const
# first, then func, then call. ---
run_repl "const-then-func" \
"import \"pkg/builtins/testing\"
const SCALE int = 3
func tripled(x int) int { return x * SCALE }
testing.Println(tripled(11))
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > 33
> "

# --- Case 14: multi-line const ( ... ) is recognized as a
# continuation by the paren-aware accumulator (computeOpenDepth
# tracks `(` / `)` in addition to `{` / `}`).  Each non-final
# input line that leaves depth > 0 yields a `... ` continuation
# prompt; the closing `)` triggers evaluation. ---
run_repl "multi-line-const-group" \
"import \"pkg/builtins/testing\"
const (
A = 100
B = 200
)
testing.Println(A); testing.Println(B)
" \
"$BANNER
> package pkg/builtins/testing loaded
> ... ... ... > 100
200
> "

# --- Case 15 (var): a typed var registers a global,
# zero-initialized when no initializer is given.  Reads and
# writes from subsequent prompt entries see the same storage. ---
run_repl "var-readwrite" \
"import \"pkg/builtins/testing\"
var x int
testing.Println(x)
x = 42
testing.Println(x)
" \
"$BANNER
> package pkg/builtins/testing loaded
> > 0
> > 42
> "

# --- Case 15b (var-init): `var x T = expr` at the prompt
# runs the initializer right after registration, so the
# global has its declared value before the next prompt entry
# sees it.  Inter-decl references work too (b reads a). ---
run_repl "var-init-eval" \
"import \"pkg/builtins/testing\"
var a int = 5
var b int = a * 10 + 1
testing.Println(a); testing.Println(b)
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > 5
51
> "

# --- Case 16 (var): a func defined at the prompt can
# read AND mutate a previously-declared var.  Verifies that the
# func's lowered bytecode wires up to the same global storage
# as bare-expr reads. ---
run_repl "var-func-mutates" \
"import \"pkg/builtins/testing\"
var counter int
func bump() { counter = counter + 1 }
bump(); bump(); bump()
testing.Println(counter)
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > 3
> "

# --- Case 17 (var-untyped): `var x = expr` infers the type
# from the initializer — a literal (int / bool / char-slice / etc.)
# or any other expression (`var x = i + 100` is an int), and a
# composite literal gives the struct type itself. ---
run_repl "var-untyped" \
"import \"pkg/builtins/testing\"
var i = 7
var s = \"hi\"
testing.Println(i)
testing.Println(s)
var x = i + 100
testing.Println(x)
var b = Box{V: 5}
testing.Println(b.V + helper(7))
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > 7
> hi
> > 107
> > 19
> "

# --- Case 18 (redef): redefining a func with the same
# signature replaces the old body.  The fixture's `helper` is
# x*2; the new one is x*3.  Subsequent calls hit the new body. ---
run_repl "redef-replace" \
"import \"pkg/builtins/testing\"
testing.Println(helper(7))
func helper(x int) int { return x * 3 }
testing.Println(helper(7))
" \
"$BANNER
> package pkg/builtins/testing loaded
> 14
> > 21
> "

# --- Case 19 (redef): a previously-defined caller continues
# to work, but its calls now route to the redefined body.  Verifies
# the in-place vm.Funcs rebind keeps cached call indices valid. ---
run_repl "redef-caller-sees-new" \
"import \"pkg/builtins/testing\"
func caller() int { return helper(10) }
testing.Println(caller())
func helper(x int) int { return x * 5 }
testing.Println(caller())
" \
"$BANNER
> package pkg/builtins/testing loaded
> > 20
> > 50
> "

# --- Case 20 (shadow): redefining with a DIFFERENT
# signature SHADOWS rather than rejects.  The OLD helper stays
# callable through any caller whose CallCache already resolved
# it — they invoke the old shape via the still-live old idx.
# A direct call from a fresh prompt entry (lowered AFTER the
# shadow) routes through the new sig.  The warning surfaces
# explicitly so the user knows it happened. ---
run_repl "shadow-diff-sig" \
"import \"pkg/builtins/testing\"
func caller() int { return helper(5) }
testing.Println(caller())
func helper(a int, b int) int { return a + b }
testing.Println(caller())
testing.Println(helper(3, 4))
" \
"$BANNER
> package pkg/builtins/testing loaded
> > 10
> warning: helper shadowed (incompatible signature); existing callers retain old definition
> 10
> 7
> "

# --- A constant redefined shadows the old one, with a warning: code already
# lowered keeps the old value, code written afterwards reads the new one. ---
run_repl "shadow-const" \
"import \"pkg/builtins/testing\"
const K int = 1
func k1() int { return K }
const K int8 = 2
testing.Println(k1())
testing.Println(K)
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > warning: constant K shadowed; existing references retain the old constant
> 1
> 2
> "

# --- A floating-point constant's initializer, lowered again at each read, reads
# the constants it was declared against, not the ones that shadow them later; a
# group member's repeated initializer, with its iota, alike. ---
run_repl "shadow-const-float-initializer" \
"import \"pkg/builtins/testing\"
const H float64 = 2.5
const J float64 = H + 1.0
const H float64 = 0.5
func hj() int { return cast(int, J * 10.0) }
testing.Println(hj())
testing.Println(cast(int, J * 10.0))
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > warning: constant H shadowed; existing references retain the old constant
> > 35
> 35
> "

run_repl "shadow-const-float-group-initializer" \
"import \"pkg/builtins/testing\"
const F float64 = 1.5
const ( A float64 = F * cast(float64, iota + 1); B )
func ab0() int { return cast(int, (A + B) * 10.0) }
const F int = 7
func ab1() int { return cast(int, (A + B) * 10.0) }
testing.Println(ab0(), ab1())
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > warning: constant F shadowed; existing references retain the old constant
> > 45 45
> "

# --- A generic function redefined with another signature shadows the old one:
# a use afterwards emits its instance from the new definition. ---
run_repl "shadow-generic-func" \
"import \"pkg/builtins/testing\"
func f[T any](x T) int { return 1 }
testing.Println(f[int](1))
func f[T any](x T) int8 { return 2 }
testing.Println(f[int](1))
" \
"$BANNER
> package pkg/builtins/testing loaded
> > 1
> warning: f shadowed (incompatible signature); existing callers retain old definition
> 2
> "

# --- A generic function resolves its names as of its declaration: an instance
# checked after they are shadowed reads the bindings the generic was declared
# against.  A generic shadowed in turn stays the one the code written before
# instantiates, under its hidden name. ---
run_repl "shadow-generic-reads-declared-names" \
"import \"pkg/builtins/testing\"
var x int = 5
const K int = 6
func h() int { return 7 }
func f[T any](v T) int { return x + K + h() }
func w[T any](v T) int { return f[T](v) }
testing.Println(f[int](1))
var x bool = true
const K bool = false
func h() int8 { return 1 }
testing.Println(f[bool](true), w[int8](1))
func f[T any](v T) bool { return x }
testing.Println(f[int](1), w[int16](2), w[int](3))
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > > 18
> warning: variable x shadowed (incompatible type); existing references retain the old variable
> warning: constant K shadowed; existing references retain the old constant
> warning: h shadowed (incompatible signature); existing callers retain old definition
> 18 18
> warning: f shadowed (incompatible signature); existing callers retain old definition
> true 18 18
> "

# --- A generic function redefined with the same signature replaces the old one:
# the code checked before the redefinition and emitted after it calls the new
# one, and still does once the new one is shadowed in turn. ---
run_repl "replaced-generic-reached-by-earlier-code" \
"import \"pkg/builtins/testing\"
func f[T any](v T) int { return 1 }
func w[T any](v T) int { return f[T](v) + 10 }
type Bag[T any] struct { v T }
func (b *Bag[T]) get() int { return w[T](b.v) + 100 }
var bx Bag[int]
var by Bag[int8]
func f[T any](v T) int { return 2 }
testing.Println(bx.get())
func f[T any](v T) int8 { return 3 }
testing.Println(by.get(), f[int](1))
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > > > > 112
> warning: f shadowed (incompatible signature); existing callers retain old definition
> 112 3
> "

# --- A generic selects a method of a type it names as of its declaration too:
# an instance checked after the method is redefined with another signature calls
# the method the generic was declared against -- by a call, a method value or a
# method expression -- as the instances emitted before do. ---
run_repl "shadow-method-generic-keeps-declared-method" \
"import \"pkg/builtins/testing\"
type T struct { v int }
func (t *T) M() int { return t.v + 1 }
func (t T) N() int { return t.v + 2 }
func call[X any](t *T, x X) int { return t.M() }
func val[X any](t *T, x X) int { var f *func() int = t.M; return f() }
func expr[X any](t *T, x X) int { return T.N(*t) }
var t T
t.v = 10
testing.Println(call[int](&t, 1), val[int](&t, 1), expr[int](&t, 1))
func (t *T) M(k int) int { return k }
func (t T) N(k int) int { return k }
testing.Println(t.M(5), t.N(6))
testing.Println(call[int](&t, 1), val[int](&t, 1), expr[int](&t, 1))
testing.Println(call[bool](&t, true), val[bool](&t, true), expr[bool](&t, true))
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > > > > > 11 11 12
> warning: T.M shadowed (incompatible signature); existing callers retain old definition
> warning: T.N shadowed (incompatible signature); existing callers retain old definition
> 5 6
> 11 11 12
> 11 11 12
> "

# --- A method of a generic type redefined with another signature is superseded:
# the methods declared before it -- Twice -- call the method they were declared
# against on every instance, those formed before and after the redefinition, and
# code written after it calls the new one. ---
run_repl "shadow-generic-method-keeps-declared-sibling" \
"import \"pkg/builtins/testing\"
type Cur[T any] struct { v T }
func (c *Cur[T]) Get() T { return c.v }
func (c *Cur[T]) Twice() T { return c.Get() }
var a Cur[int]
a.v = 5
testing.Println(a.Twice())
func (c *Cur[T]) Get(k int) int { return k }
testing.Println(a.Twice(), a.Get(7))
var b Cur[bool]
b.v = true
testing.Println(b.Twice(), b.Get(8))
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > > 5
> warning: Cur.Get shadowed (incompatible signature); existing callers retain old definition
> 5 7
> > > true 8
> "

# --- A method of a generic type calls the function it was declared against:
# after g is redefined with another signature, get still calls the old g, on an
# instance formed before the redefinition or after it, beside a method declared
# since. ---
run_repl "shadow-generic-method-reads-declared-names" \
"import \"pkg/builtins/testing\"
func g() int { return 1000 }
type Cell[T any] struct { v T }
func (b *Cell[T]) get() int { return g() }
func use() int { var b Cell[int]; return b.get() }
testing.Println(use())
func g() int8 { return 3 }
func (b *Cell[T]) get2() int { return 7 }
var cb Cell[int]
testing.Println(cb.get(), cb.get2())
var cc Cell[bool]
testing.Println(cc.get())
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > 1000
> warning: g shadowed (incompatible signature); existing callers retain old definition
> > > 1000 7
> > 1000
> "

# --- A method expression on an instance of a generic type, in a generic declared
# before the method was superseded, names the method it was declared against --
# called and taken as a function value, on an instance formed before the
# redefinition and on one formed after it. ---
run_repl "shadow-generic-method-expression-keeps-declared-method" \
"import \"pkg/builtins/testing\"
type Cur[T any] struct { v T }
func (c Cur[T]) Get() T { return c.v }
func me[X any](c Cur[X]) X { return Cur[X].Get(c) }
func mf[X any](c Cur[X]) X { var f *func(Cur[X]) X = Cur[X].Get; return f(c) }
var a Cur[int]
a.v = 5
func (c Cur[T]) Get(k int) int { return k + 1000 }
var b Cur[int16]
b.v = 77
testing.Println(me[int](a), mf[int](a), me[int16](b), mf[int16](b), a.Get(1))
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > > > warning: Cur.Get shadowed (incompatible signature); existing callers retain old definition
> > > 5 5 77 77 1001
> "

# --- A parameterized impl binds the methods of its generation: after the methods
# it covers are redefined with other signatures -- with a pointer receiver and a
# value one -- an instance formed before or after the redefinition calls the old
# method through the interface, and the new one directly. ---
run_repl "shadow-generic-method-parameterized-impl-keeps-its-method" \
"import \"pkg/builtins/testing\"
func (b *Cell[T]) Size() int8 { return 2 }
var c Cell[bool]
var s *Sizer = &c
var t *Sizer = &a
func (b Cell[T]) Name() int8 { return 20 }
var n *Namer = &c
testing.Println(s.Size(), t.Size(), c.Size(), a.Size(), n.Name(), c.Name())
" \
"$BANNER
> package pkg/builtins/testing loaded
> warning: Cell.Size shadowed (incompatible signature); existing callers retain old definition
> > > > warning: Cell.Name shadowed (incompatible signature); existing callers retain old definition
> > 1 1 2 2 3 20
> " "$PIMPL_FIXTURE"

# --- A function declared while a redefinition of a method a parameterized impl
# covers is parked boxes an instance with the impl's method; the redefinition
# resolves later, and the function still calls the impl's method through it. ---
run_repl "shadow-generic-method-parameterized-impl-parked-redefinition" \
"import \"pkg/builtins/testing\"
func (b *Cell[T]) Size() int8 { return cast(int8, Q(0)) }
func f() int { var b Cell[bool]; var s *Sizer = &b; return s.Size() }
func Q(n int) int { return 2 }
var c Cell[int8]
var s *Sizer = &c
testing.Println(f(), s.Size(), c.Size(), a.Size())
" \
"$BANNER
> package pkg/builtins/testing loaded
> method Cell.Size parked (pending: Q)
> > method Cell.Size resolved
warning: Cell.Size shadowed (incompatible signature); existing callers retain old definition
> > > 1 1 2 2
> " "$PIMPL_FIXTURE"

# --- A parameterized impl of an interface with parents binds the methods of its
# generation in the parents' slots of its vtable too: after Size and Age are
# redefined with other signatures, Big's Size and Age, and Sizer's through an
# upcast, call the old methods. ---
run_repl "shadow-generic-method-parameterized-impl-inherited-methods" \
"import \"pkg/builtins/testing\"
func (p *Pair[T]) Size() int8 { return 2 }
func (p *Pair[T]) Age() int8 { return 3 }
var d Pair[int16]
d.k = 300
var bg *Big = &d
var sz *Sizer = bg
testing.Println(bg.Size(), bg.Age(), bg.Extra(), sz.Size(), d.Size(), d.Age())
" \
"$BANNER
> package pkg/builtins/testing loaded
> warning: Pair.Size shadowed (incompatible signature); existing callers retain old definition
> warning: Pair.Age shadowed (incompatible signature); existing callers retain old definition
> > > > > 301 500 4 301 2 3
> " "$PIMPL_FIXTURE"

# --- An interface call on a value-receiver method of a generic type's instance
# whose methods are emitted at the prompt passes the method the receiver's value
# (its dispatch thunk loads it): instances boxed by a statement and by a
# variable's initializer, and the main file's instance boxed at the prompt. ---
run_repl "generic-value-receiver-dispatch-at-prompt" \
"import \"pkg/builtins/testing\"
a = 100
var q Num[bool] = 5
var s *Sizer = &q
var t *Sizer = &a
testing.Println(s.Size(), t.Size(), q.Size(), a.Size())
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > 6 101 6 101
> " "$RECV_FIXTURE"

# --- The same for a struct receiver holding a managed pointer: each call through
# the interface takes the reference the method releases, so the pointer stays
# live. ---
run_repl "generic-managed-value-receiver-dispatch-at-prompt" \
"import \"pkg/builtins/testing\"
var h Holder[bool]
h.p = make(int)
*h.p = 7
var hs *Sizer = &h
testing.Println(hs.Size(), hs.Size(), hs.Size(), hs.Size())
var other @int = make(int)
*other = 9
testing.Println(*h.p, *other, h.Size())
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > 7 7 7 7
> > > 7 9 7
> " "$RECV_FIXTURE"

# --- The same for an instance boxed in a function (one parked until Q is
# defined), through a redefinition of the method with the same signature (the
# functions call the new one) and with another (the impl keeps the old one), and
# for an instance of a generic type of a package imported at the prompt. ---
run_repl "generic-value-receiver-dispatch-in-declarations" \
"import \"pkg/builtins/testing\"
func g() int { var q Num[int16] = cast(Num[int16], Q(0)); var s *Sizer = &q; return s.Size() }
func f() int { var q Num[int8] = 40; var s *Sizer = &q; return s.Size() }
func Q(n int) int { return 60 }
testing.Println(f(), g())
func (n Num[T]) Size() int { return 2 + cast(int, n) }
testing.Println(f(), g())
func (n Num[T]) Size() int8 { return 3 }
var r Num[uint8] = 50
var s2 *Sizer = &r
testing.Println(f(), g(), s2.Size(), r.Size())
import \"pkg/replrecv\"
var x replrecv.G[int] = 4
var xs *replrecv.Sizer = &x
testing.Println(xs.Size())
" \
"$BANNER
> package pkg/builtins/testing loaded
> function g parked (pending: Q)
> > function g resolved
> 41 61
> > 42 62
> warning: Num.Size shadowed (incompatible signature); existing callers retain old definition
> > > 42 62 52 3
> package pkg/replrecv loaded
> > > 14
> " "$RECV_FIXTURE"

# --- A call through a type parameter's constraint calls the method bound by the
# impl that makes the type argument satisfy the constraint: after T's M is
# redefined with another signature, the impl of I made before still binds the old
# M -- for an instance of a generic declared before or after the redefinition and
# of a generic type's method, and beside a parameter whose constraint J an impl
# made after the redefinition satisfies with the new M. ---
run_repl "shadow-method-constraint-call-calls-impl-method" \
"import \"pkg/builtins/testing\"
interface I { M() int }
interface J { M(k int) int }
type T struct { v int }
func (t T) M() int { return t.v }
impl T : I
func h[X I](x X) int { return x.M() }
type Holder[X I] struct { v X }
func (b Holder[X]) Get() int { return b.v.M() }
var t T
t.v = 7
func (t T) M(k int) int { return k }
impl T : J
func h2[X I](x X) int { return x.M() }
func j[X I, Y J](x X, y Y) int { return x.M() + y.M(100) }
var i *I = &t
var b Holder[T]
b.v = t
testing.Println(h[T](t), h2[T](t), i.M(), j[T, T](t, t), b.Get())
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > > > > > > > warning: T.M shadowed (incompatible signature); existing callers retain old definition
> > > > > > > 7 7 7 107 7
> "

# --- An import that takes the name of another keeps the package the name named
# for the generics declared before it, as a variable's shadowing does: an
# instance made after it calls the old package's function and its type's method,
# with a warning.  An import of the package the name already names changes
# nothing, and a declaration that takes an import's name keeps it the same way. ---
run_repl "shadow-import-generic-keeps-declared-package" \
"import \"pkg/builtins/testing\"
import s \"pkg/replpa\"
func g[X any](x X) int { var t s.T; t.A = 5; return s.F() * 1000 + t.Get() }
func k() int { return s.F() }
testing.Println(g[int](1), k())
import s \"pkg/replpb\"
testing.Println(g[bool](true), g[int](1), k(), s.F())
import s \"pkg/replpb\"
var s int = 4
testing.Println(g[int8](1), s)
" \
"$BANNER
> package pkg/builtins/testing loaded
> package pkg/replpa loaded
> > > 1005 1
> package pkg/replpb loaded
warning: import s shadowed; existing references retain the old package
> 1005 1005 1 2
> package pkg/replpb loaded
> warning: import s shadowed; existing references retain the old package
> 1005 4
> "

# --- An import's binding outlasts an input that took its name and failed: a
# declaration that takes it then keeps the package for the generics declared
# before it, with a warning. ---
run_repl "shadow-import-after-failed-input" \
"import \"pkg/builtins/testing\"
func pr[X any](x X) int { testing.Println(7); return 0 }
var testing int = \"x\"
var testing int = 3
var b int = pr[bool](true)
" \
"$BANNER
> package pkg/builtins/testing loaded
> > <repl>:1:19: cannot assign [1]readonly uint8 to int
> warning: import testing shadowed; existing references retain the old package
> 7
> "

# --- A main file's import is the file's alone (pkg.import.scope): the prompt does
# not see it and may take its name, and a generic the file declares keeps the
# file's package for it. ---
run_repl "main-file-import-is-the-files" \
"testing.Println(1)
var testing int = 3
show[int](testing)
" \
"$BANNER
> <repl>:1:1: undefined: testing
> > 3
> " "$IMPFILE_FIXTURE"

# --- A generic type, its methods and a generic alias resolve their names as of
# their declaration: an instance formed after the constant, the variable and the
# function they use are shadowed reads those it was declared with. ---
run_repl "shadow-generic-type-reads-declared-names" \
"import \"pkg/builtins/testing\"
const K int = 3
var x int = 10
func h() int { return 7 }
type Arr[T any] struct { a [K]T }
func (b *Arr[T]) get() int { return h() + x + K }
type A[T any] = [K]T
testing.Println(sizeof(Arr[int8]), sizeof(A[int8]))
const K bool = true
var x bool = false
func h() int8 { return 1 }
testing.Println(sizeof(Arr[int16]), sizeof(A[int16]))
func u() int { var b Arr[uint8]; return b.get() }
testing.Println(u())
var bb Arr[int32]
testing.Println(bb.get(), len(bb.a))
var aa A[int64]
testing.Println(len(aa))
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > > > 3 3
> warning: constant K shadowed; existing references retain the old constant
> warning: variable x shadowed (incompatible type); existing references retain the old variable
> warning: h shadowed (incompatible signature); existing callers retain old definition
> 6 6
> > 20
> > 20 3
> > 3
> "

# --- A generic interface resolves its names as of its declaration: an instance
# formed after the constant its method's result uses is shadowed takes the
# array length it was declared with. ---
run_repl "shadow-generic-interface-reads-declared-names" \
"import \"pkg/builtins/testing\"
const K int = 3
interface I[T any] { M() [K]T }
type S struct { v int }
func (s *S) M() [3]int { var r [3]int; r[0] = s.v; return r }
impl *S : I[int]
const K int = 4
func use(i *I[int]) int { return len(i.M()) }
var s S
testing.Println(use(&s))
type S2 struct { v int }
func (s *S2) M() [3]int8 { var r [3]int8; return r }
impl *S2 : I[int8]
func use2(i *I[int8]) int { return len(i.M()) }
var s2 S2
testing.Println(use2(&s2))
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > > warning: constant K shadowed; existing references retain the old constant
> > > 3
> > > > > > 3
> "

# --- An import takes the name of a variable and of a function: each is shadowed
# at the import (the variable with a warning), so the code written before it
# keeps them, and a later declaration of the name is a new one, which shadows
# the import (with a warning). ---
run_repl "shadow-by-import" \
"import \"pkg/builtins/testing\"
var strings int = 5
func gs() int { return strings }
import \"pkg/std/strings\"
var strings bool = true
testing.Println(gs(), strings)
func strconv() int { return 1 }
func cs() int { return strconv() }
import \"pkg/std/strconv\"
func strconv() int8 { return 2 }
testing.Println(cs(), strconv())
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > package pkg/std/strings loaded
warning: variable strings shadowed (redeclared as an import); existing references retain the old variable
> warning: import strings shadowed; existing references retain the old package
> 5 true
> > > package pkg/std/strconv loaded
> warning: import strconv shadowed; existing references retain the old package
> 1 2
> "

# --- A warning that a declaration shadows a binding names the parked declarations
# that use the name: checked when they complete, they take the new binding, as the
# code checked before does not -- f, which then fails against the new x while e
# keeps the old one, and k, using the variable strings that an import shadows. ---
run_repl "shadow-warning-names-parked-users" \
"import \"pkg/builtins/testing\"
var x int = 1
func f() int { return x + g() }
func e() int { return x }
var x @[]char = \"s\"
var strings int = 2
func k() int { return strings + g() }
import \"pkg/std/strings\"
func g() int { return 2 }
testing.Println(e())
" \
"$BANNER
> package pkg/builtins/testing loaded
> > function f parked (pending: g)
> > warning: variable x shadowed (incompatible type); existing references retain the old variable; parked declarations will see the new one: function f
> > function k parked (pending: g)
> package pkg/std/strings loaded
warning: variable strings shadowed (redeclared as an import); existing references retain the old variable; parked declarations will see the new one: function k
> function f still parked (it does not check)
function k still parked (it does not check)
<repl>:1:25: arithmetic op requires numeric operands
<repl>:1:23: strings is a package, not a value
> 1
> "

# --- A parked declaration that the rest of the input drops is not named: the
# import's next spec binds strconv, dropping the parked function strconv, which
# so never sees the import's a; k, parked too, does. ---
run_repl "shadow-warning-leaves-out-superseded-import" \
"import \"pkg/builtins/testing\"
var a int = 1
func strconv() int { return a + g() }
func k() int { return a + g() }
import (
	a \"pkg/std/strings\"
	\"pkg/std/strconv\"
)
func g() int { return 2 }
testing.Println(strconv.Itoa(3))
" \
"$BANNER
> package pkg/builtins/testing loaded
> > function strconv parked (pending: g)
> function k parked (pending: g)
> ... ... ... package pkg/std/strings loaded
warning: variable a shadowed (redeclared as an import); existing references retain the old variable; parked declarations will see the new one: function k
package pkg/std/strconv loaded
> function k still parked (it does not check)
<repl>:1:23: a is a package, not a value
> 3
> "

# --- A package name used as a qualifier is a use of the import: a warning that a declaration
# shadows the import names the parked declarations qualifying a name with it -- f, which then
# fails against the new strings, while e, checked before, keeps the package. ---
run_repl "shadow-warning-names-qualifier-users" \
"import \"pkg/builtins/testing\"
import \"pkg/std/strings\"
func f() int { return strings.NewBuilder().Len() + g() }
func e() int { return strings.NewBuilder().Len() }
var strings int = 3
func g() int { return 2 }
testing.Println(e(), strings)
" \
"$BANNER
> package pkg/builtins/testing loaded
> package pkg/std/strings loaded
> function f parked (pending: g)
> > warning: import strings shadowed; existing references retain the old package; parked declarations will see the new one: function f
> function f still parked (it does not check)
<repl>:1:31: cannot access field on this type
> 0 3
> "

# --- A declaration qualifying a name with an import waits for a parked redefinition of the
# import's name, as one using any other binding does, and is checked against it. ---
run_repl "qualifier-waits-for-parked-redefinition" \
"import \"pkg/builtins/testing\"
import \"pkg/std/strings\"
var strings int = h()
func f() int { return strings.NewBuilder().Len() }
func h() int { return 7 }
testing.Println(strings)
" \
"$BANNER
> package pkg/builtins/testing loaded
> package pkg/std/strings loaded
> variable strings parked (pending: h)
> function f parked (pending: strings)
> variable strings resolved
warning: import strings shadowed; existing references retain the old package; parked declarations will see the new one: function f
function f still parked (it does not check)
<repl>:1:31: cannot access field on this type
> 7
> "

# --- A use of a type with no definition yet is one: f, parked while F was only declared, is
# named when F, defined since, is shadowed, and takes the new F, as e, checked before, does not. ---
run_repl "shadow-warning-names-forward-type-users" \
"import \"pkg/builtins/testing\"
type F
func f(p *F) int { return g() }
type F struct { a int }
func e(p *F) int { return 1 }
type F struct { b int }
func g() int { return 3 }
var v F
testing.Println(f(&v))
testing.Println(e(&v))
" \
"$BANNER
> package pkg/builtins/testing loaded
> > function f parked (pending: g)
> > > warning: type F shadowed (incompatible definition); existing values and code keep the old type; parked declarations will see the new one: function f
> function f resolved
> > 3
> <repl>:1:19: cannot assign *F to *F (shadowed)
> "

# --- A by-value use of a forward-declared type whose definition is parked waits for that
# definition and resolves with it; a use through a pointer needs no layout and resolves at once. ---
run_repl "forward-type-by-value-waits-for-parked-definition" \
"import \"pkg/builtins/testing\"
type F
type F struct { u U }
var v F
func k(x F) int { return 2 }
var p *F
type U int
testing.Println(k(v))
testing.Println(p == nil)
" \
"$BANNER
> package pkg/builtins/testing loaded
> > type F parked (pending: U)
> variable v parked (pending: F)
> function k parked (pending: F)
> > type F resolved
variable v resolved
function k resolved
> 2
> true
> "

# --- A declaration qualifying a type with an import, typed after a parked declaration that
# redefines the import's name as a type, waits for it and is checked against it: f's
# strings is then not a package, while e, checked before, keeps the package. ---
run_repl "qualified-type-checked-against-parked-redefinition" \
"import \"pkg/builtins/testing\"
import \"pkg/std/strings\"
func e(b *strings.Builder) int { return 2 }
type strings struct { x int; g G }
func f(b *strings.Builder) int { return 1 }
type G struct { y int }
testing.Println(e(nil))
" \
"$BANNER
> package pkg/builtins/testing loaded
> package pkg/std/strings loaded
> > type strings parked (pending: G)
> function f parked (pending: strings)
> type strings resolved
warning: import strings shadowed; existing references retain the old package; parked declarations will see the new one: function f
function f still parked (it does not check)
<repl>:1:11: strings is not a package
> 2
> "

# --- Case 21 (forward refs): a func decl whose body
# references an undefined name parks rather than erroring.
# When the missing dep arrives, the parked func is auto-
# resolved and lowered.  Subsequent calls work normally. ---
run_repl "forward-ref" \
"import \"pkg/builtins/testing\"
func f() int { return g() + 1 }
func g() int { return 41 }
testing.Println(f())
" \
"$BANNER
> package pkg/builtins/testing loaded
> function f parked (pending: g)
> function f resolved
> 42
> "

# --- Case 22: chain forward refs (a → b → c), all
# parked, all resolve when c arrives — dependencies first. ---
run_repl "forward-ref-chain" \
"import \"pkg/builtins/testing\"
func a() int { return b() + 1 }
func b() int { return c() + 10 }
func c() int { return 100 }
testing.Println(a())
" \
"$BANNER
> package pkg/builtins/testing loaded
> function a parked (pending: b)
> function b parked (pending: c)
> function b resolved
function a resolved
> 111
> "

# --- Case 23: calling a still-parked func surfaces
# a clean type-checker error (rather than letting the runtime
# hit \"extern not found\"). ---
run_repl "pending-use-site-error" \
"import \"pkg/builtins/testing\"
func f() int { return g() }
testing.Println(f())
testing.Println(helper(7))
" \
"$BANNER
> package pkg/builtins/testing loaded
> function f parked (pending: g)
> <repl>:1:17: function f is unresolved (pending: g)
> 14
> "

# --- Case 24 (method redef): redefining a method with
# the same signature replaces the old body.  Same property as
# the free-func replace path, keyed on the qualified
# <pkg>.<TypeName>.<Method> name.  Subsequent calls hit the new
# body. ---
# --- A function literal in a prompt function: the function's body is
# the last function generating it appends (after the literal), and both
# are lowered. ---
run_repl "func-literal-in-prompt-func" \
"import \"pkg/builtins/testing\"
func k() int { var f @func(int) int = func(x int) int { return x + 1 }; return f(5) }
testing.Println(k())
" \
"$BANNER
> package pkg/builtins/testing loaded
> > 6
> "

# --- A redefinition with a different signature shadows the old one; a
# function literal in it that calls the function calls the NEW one (it is
# lowered after the shadow re-points the name). ---
run_repl "shadow-literal-calls-new" \
"import \"pkg/builtins/testing\"
func k() int { return 7 }
func k(n int) int { var f @func(int) int = func(x int) int { if x <= 0 { return 100 }; return k(x - 1) }; return f(n) }
testing.Println(k(3))
" \
"$BANNER
> package pkg/builtins/testing loaded
> > warning: k shadowed (incompatible signature); existing callers retain old definition
> 100
> "

run_repl "method-redef-replace" \
"import \"pkg/builtins/testing\"
type Counter struct { n int }
func (c *Counter) Inc() { c.n = c.n + 1 }
var k Counter
k.Inc(); k.Inc()
testing.Println(k.n)
func (c *Counter) Inc() { c.n = c.n + 10 }
k.Inc()
testing.Println(k.n)
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > 2
> > > 12
> "

# --- Case 25 (method redef): redefining a method with
# a DIFFERENT signature shadows.  Old callers retain the old
# shape via their eager-filled CallCache; fresh calls route
# through the new sig.  Warning prints with the qualified
# Type.Method name. ---
run_repl "method-shadow-diff-sig" \
"import \"pkg/builtins/testing\"
type Counter struct { n int }
func (c *Counter) Add() { c.n = c.n + 1 }
var k Counter
k.Add()
testing.Println(k.n)
func (c *Counter) Add(amt int) { c.n = c.n + amt }
k.Add(7)
testing.Println(k.n)
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > 1
> warning: Counter.Add shadowed (incompatible signature); existing callers retain old definition
> > 8
> "

# --- Case 26 (body-introduced shape): a prompt-typed
# func body introduces a managed-aggregate shape with a
# DESTRUCTIBLE element type — `@[]@Box`, where Box is the loaded
# fixture struct.  The element `@Box` is a managed pointer and
# requires RefDec at slice-free time, so `__dtor_ms_mp_Box` must
# exist; the loaded module never uses this shape so the helper
# is missing without EnsureReplBodyHelpers, which emits and
# lowers the helper before the body (else the func's
# end-of-statement cleanup hits a missing extern). ---
run_repl "body-introduces-managed-slice-of-managed-ptr" \
"import \"pkg/builtins/testing\"
func g() { var s @[]@Box = make_slice(@Box, 2); testing.Println(len(s)) }
g()
" \
"$BANNER
> package pkg/builtins/testing loaded
> > 2
> "

# --- Case 27 (body-introduced shape, stmt-list path):
# same shape, but typed as a bare statement list at the prompt
# (short-var `:=` keeps the parser on the stmt-list path; a
# leading `var` would route to the decl path instead).  Verifies
# the drain runs on the evalReplStmtList synthetic too. ---
run_repl "body-stmt-list-managed-slice-of-managed-ptr" \
"import \"pkg/builtins/testing\"
s := make_slice(@Box, 3); testing.Println(len(s))
" \
"$BANNER
> package pkg/builtins/testing loaded
> 3
> "

# --- Case 28 (body-introduced shape, var-init path):
# var-initializer evaluation runs through runReplVarInit's
# synthetic.  A managed-slice-of-managed-ptr initializer
# registers a pending dtor; the drain emits the helper before
# the synthetic is lowered.  Read-back through a subsequent
# bare-stmt testing.Println. ---
run_repl "body-var-init-managed-slice-of-managed-ptr" \
"import \"pkg/builtins/testing\"
var t @[]@Box = make_slice(@Box, 4)
testing.Println(len(t))
" \
"$BANNER
> package pkg/builtins/testing loaded
> > 4
> "

# --- Case 29 (declaration + forward-reference interaction): a parked func
# whose body introduces a new managed-aggregate shape works
# end-to-end when the missing name arrives.  retryPending's
# IR-gen registers the new shape's dtor in pendingMsDtors;
# retryPending's drain emits the helper before f is lowered,
# so its eager CallCache fills the helper slot directly.
# (Note: even without retryPending's drain, the test would
# pass — the next prompt entry's drain plus
# backfillExternCachesForName would upgrade f's -1 cache
# slot.  The drain in retryPending is an optimization that
# keeps the paths consistent; correctness does not rest on it.) ---
run_repl "body-introduced-shape-via-retry" \
"import \"pkg/builtins/testing\"
func f() { var s @[]@Box = make_slice(@Box, 2); h(); testing.Println(len(s)) }
func h() {}
f()
" \
"$BANNER
> package pkg/builtins/testing loaded
> function f parked (pending: h)
> function f resolved
> 2
> "

# --- Case 30 (method body-introduced shape): a method
# whose body introduces a new managed-aggregate shape goes
# through evalReplDecl's DECL_FUNC drain just like a free
# func.  Verifies the drain runs on the genMethod IR path
# (not just genFunc) — the call site is the same, the IR-
# gen routine is different. ---
run_repl "method-body-introduced-shape" \
"import \"pkg/builtins/testing\"
func (b *Box) Reset() { var s @[]@Box = make_slice(@Box, 2); b.V = len(s) }
var k Box
k.Reset()
testing.Println(k.V)
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > 2
> "

# --- Case 31 (pending var): a typed var
# whose initializer references an undefined name parks
# rather than erroring.  Subsequent definition of the
# missing name resolves the var; its initializer runs
# (via runReplVarInit's synthetic in retryPending) and
# the value is observable on next read. ---
run_repl "pending-var-resolves" \
"import \"pkg/builtins/testing\"
var x int = g() + 1
func g() int { return 41 }
testing.Println(x)
" \
"$BANNER
> package pkg/builtins/testing loaded
> variable x parked (pending: g)
> variable x resolved
> 42
> "

# --- Ordering pin: a parked var whose initializer PRINTS, resolved in ONE
# turn.  Notices are returned as Result data and rendered AFTER a turn's
# evaluated-code output, so the "resolved" notice prints AFTER the
# initializer's "7", not before.  Pins that ordering; a future edit that
# reverts it reddens here. ---
run_repl "kernel-notice-renders-after-eval-output" \
"import \"pkg/builtins/testing\"
var x int = f()
func f() int { testing.Println(7); return 41 }
" \
"$BANNER
> package pkg/builtins/testing loaded
> variable x parked (pending: f)
> 7
variable x resolved
> "

# --- A prompt import resolves the declarations parked on the name it binds, as a
# declaration does: a variable and a function resolve, and one that then fails to
# check stays parked, its error shown -- the error is not the import's, so the
# unit goes on (the 7 prints). ---
run_repl "pending-resolves-on-prompt-import" \
"import \"pkg/builtins/testing\"
var x replpa.T
func f() int { return replpa.F() + 10 }
var y int = replpa.F() + true
import \"pkg/replpa\"; testing.Println(7)
x.A = 5
testing.Println(x.Get(), f())
" \
"$BANNER
> package pkg/builtins/testing loaded
> variable x parked (pending: replpa)
> function f parked (pending: replpa)
> variable y parked (pending: replpa)
> 7
package pkg/replpa loaded
variable x resolved
function f resolved
variable y still parked (it does not check)
<repl>:1:24: arithmetic op requires numeric operands
> > 5 11
> "

# --- A generic type named through a package not imported yet waits on the
# package's name too, not the type's, so the import resolves it. ---
run_repl "pending-generic-type-resolves-on-prompt-import" \
"import \"pkg/builtins/testing\"
var c replgen.Cell[int]
func get(x *replgen.Cell[bool]) bool { return x.Get() }
import \"pkg/replgen\"
c = replgen.MkCell(4)
testing.Println(c.Get())
" \
"$BANNER
> package pkg/builtins/testing loaded
> variable c parked (pending: replgen)
> function get parked (pending: replgen)
> package pkg/replgen loaded
variable c resolved
function get resolved
> > 4
> "

# --- An import after one that failed to load is checked and lowered like any
# other: the loader's errors from the failed one do not keep its packages out of
# the load order (pkg/replpa, which the session has not loaded, was never
# checked, and the session aborted). ---
run_repl "import-after-failed-import" \
"import \"pkg/builtins/testing\"
import \"pkg/replnosuch\"
import \"pkg/replpa\"
testing.Println(replpa.F())
" \
"$BANNER
> package pkg/builtins/testing loaded
> package \"pkg/replnosuch\" not found
> package pkg/replpa loaded
> 1
> "

# --- A failed import keeps none of the packages it loaded: pkg/replbaddep, whose
# dependency is missing, is not checked with the next import, and importing it
# again loads it afresh, failing the same way. ---
run_repl "failed-import-keeps-no-package" \
"import \"pkg/builtins/testing\"
import \"pkg/replbaddep\"
import \"pkg/replpa\"
testing.Println(replpa.F())
import \"pkg/replbaddep\"
" \
"$BANNER
> package pkg/builtins/testing loaded
> package \"pkg/replnosuch\" not found
> package pkg/replpa loaded
> 1
> package \"pkg/replnosuch\" not found
> "

# --- Case 32 (pending const): a typed const whose value expression
# references an undefined name parks; defining the missing
# name resolves it.  Consts are folded at IR-gen time so
# retryPending only re-runs GenDecl (no synthetic, no slot
# materialization). ---
run_repl "pending-const-resolves" \
"import \"pkg/builtins/testing\"
const N int = M + 1
const M int = 41
testing.Println(N)
" \
"$BANNER
> package pkg/builtins/testing loaded
> constant N parked (pending: M)
> constant N resolved
> 42
> "

# --- Case 33 (pending var use site): reading a still-pending var from
# non-tentative code surfaces a clean "variable x is
# unresolved" type-checker error.  Mirrors the pending-func
# use-site error case (Case 23). ---
run_repl "pending-var-use-site-error" \
"import \"pkg/builtins/testing\"
var x int = g() + 1
testing.Println(x)
" \
"$BANNER
> package pkg/builtins/testing loaded
> variable x parked (pending: g)
> <repl>:1:17: variable x is unresolved (pending: g)
> "

# --- Case 34 (per-member group parking):
# a const group with one member whose value references an
# undefined name parks ONLY that member (groups are syntactic
# sugar with no semantic effect).  A's clean value lands
# immediately; B parks alone with its iota position preserved
# (so retry computes B = M + iota_at_position).  Defining M
# resolves B independently. ---
run_repl "pending-const-group-resolves" \
"import \"pkg/builtins/testing\"
const (
A int = 1
B int = M + 1
)
const M int = 40
testing.Println(A); testing.Println(B)
" \
"$BANNER
> package pkg/builtins/testing loaded
> ... ... ... constant B parked (pending: M)
> constant B resolved
> 1
41
> "

# --- Case 35 (per-member group parking): iota position is preserved across
# parking.  In `const (A=iota; B=M+iota; C=iota)`, B parks at
# position 1 with iota=1 recorded.  A's iota=0 and C's iota=2
# land immediately.  When M=10 arrives, B's retry uses
# iota=1, giving B = 10 + 1 = 11 (not 10 + 0 = 10).  This
# verifies parkPendingDeclMember + RetryPendingDecls iota
# restoration + GenConstMember's positional iota correctness
# end-to-end. ---
run_repl "pending-const-group-iota-positional" \
"import \"pkg/builtins/testing\"
const (
A int = iota
B int = M + iota
C int = iota
)
const M int = 10
testing.Println(A); testing.Println(B); testing.Println(C)
" \
"$BANNER
> package pkg/builtins/testing loaded
> ... ... ... ... constant B parked (pending: M)
> constant B resolved
> 0
11
2
> "

# --- A const group's bare members repeat the previous initializer at their own
# iota, typed or untyped, and after a later explicit value. ---
run_repl "const-group-bare-members-iota" \
"import \"pkg/builtins/testing\"
const ( A = iota * 10; B; C )
testing.Println(A, B, C)
const ( D int = iota * 15; E; F )
testing.Println(D, E, F)
const ( G = 3 * (iota + 1); H; I )
testing.Println(G, H, I)
const ( J = 100 + iota; K; L = 7; M )
testing.Println(J, K, L, M)
" \
"$BANNER
> package pkg/builtins/testing loaded
> > 0 10 20
> > 0 15 30
> > 3 6 9
> > 100 101 7 7
> "

# --- A type the session's file only forward-declares is defined at a prompt —
# as a named type or as a struct — and prompt code sees the definition; before
# that, the file's code drops a nil `@T` through T's placeholder destructor. ---
run_repl "file-forward-type-defined-at-prompt" \
"import \"pkg/builtins/testing\"
testing.Println(hold())
type T int
var x T = 3
testing.Println(x + 4)
type U struct { n int }
var u @U = make(U)
u.n = 5
testing.Println(u.n)
" \
"$BANNER
> package pkg/builtins/testing loaded
> 1
> > > 7
> > > > 5
> " "$FWD_FIXTURE"

# --- The file's code releases a value of a type the file only forward-declares,
# defined at a prompt with a managed field, through the definition's destructor
# (the prompt's definition replaces the placeholder the file was compiled
# against): both blocks are freed, measured within one call (release is called
# once first, with nothing held). ---
run_repl "file-forward-type-dtor-replaced" \
"import \"pkg/builtins/rt\"
import \"pkg/builtins/testing\"
type U struct { n int; s @[]int }
func mk() @U { var x @U = make(U); x.s = make_slice(int, 4); return x }
func measure() int { var base int = rt.LiveBlocks(); release(); return base - rt.LiveBlocks() }
release()
keep(mk())
testing.Println(measure())
" \
"$BANNER
> package pkg/builtins/rt loaded
> package pkg/builtins/testing loaded
> > > > > > 2
> " "$FWD_FIXTURE"

# --- Case 36 (pending types):
# a struct type whose field type references an undefined name
# parks rather than erroring.  When the missing type arrives,
# the parked type is auto-resolved.  After resolution a var of
# that type works end-to-end. ---
run_repl "pending-struct-type-resolves" \
"import \"pkg/builtins/testing\"
type T struct { F Bag }
type Bag struct { N int }
var x T
x.F.N = 42
testing.Println(x.F.N)
" \
"$BANNER
> package pkg/builtins/testing loaded
> type T parked (pending: Bag)
> type T resolved
> > > 42
> "

# --- Case 37 (pending types: use-site propagation): a var of a
# pending type propagates the pending dependency — the var
# itself parks.  Resolving the pending type also resolves the
# parked var. ---
run_repl "pending-type-use-site-propagates" \
"import \"pkg/builtins/testing\"
type T struct { F Bag }
var x T
type Bag struct { N int }
testing.Println(\"resolved\")
" \
"$BANNER
> package pkg/builtins/testing loaded
> type T parked (pending: Bag)
> variable x parked (pending: T)
> type T resolved
variable x resolved
> resolved
> "

# --- Case 38 (pending types: alias forward-ref): `type R = X`
# where X is undefined parks the alias.  Defining X resolves
# it.  Mirrors the struct-type parking flow for the alias
# branch of collectTypeDecl. ---
run_repl "pending-alias-resolves" \
"import \"pkg/builtins/testing\"
type R = Bag
type Bag struct { N int }
var x R
x.N = 7
testing.Println(x.N)
" \
"$BANNER
> package pkg/builtins/testing loaded
> type R parked (pending: Bag)
> type R resolved
> > > 7
> "

# --- Case 39 (pending types: named-non-struct forward-ref):
# `type C Heat` where Heat is undefined parks; defining Heat
# resolves it.  Covers the named-non-struct branch of
# collectTypeDecl. ---
run_repl "pending-named-nonstruct-resolves" \
"import \"pkg/builtins/testing\"
type Celsius Heat
type Heat int
var t Celsius
testing.Println(t)
" \
"$BANNER
> package pkg/builtins/testing loaded
> type Celsius parked (pending: Heat)
> type Celsius resolved
> > 0
> "

# --- Case 40: a pointer to a parked type parks too — a parked
# declaration binds nothing, so `var p *T` waits for T — and
# resolves after it. ---
run_repl "pending-type-pointer-use-parks" \
"import \"pkg/builtins/testing\"
type T struct { F Bag }
var p *T
type Bag struct { N int }
testing.Println(\"reached\")
" \
"$BANNER
> package pkg/builtins/testing loaded
> type T parked (pending: Bag)
> variable p parked (pending: T)
> type T resolved
variable p resolved
> reached
> "

# --- Case 41: mutual recursion via managed pointers.  `type A
# struct { Next @B }` parks waiting on B; `type B struct { Next @A }`
# parks waiting on A; the two resolve together at that prompt. ---
run_repl "pending-mutual-recursion-resolves" \
"import \"pkg/builtins/testing\"
type A struct { Next @B }
type B struct { Next @A }
testing.Println(\"resolved\")
" \
"$BANNER
> package pkg/builtins/testing loaded
> type A parked (pending: B)
> type B parked (pending: A)
type A resolved
type B resolved
> resolved
> "

# --- Case 42: a function whose signature names a parked type
# parks on it.  T parks (waiting on Bag); `func f(x T) int`
# parks waiting on T.  When Bag arrives, T resolves, then f. ---
run_repl "pending-func-sig-parks-func" \
"import \"pkg/builtins/testing\"
type T struct { F Bag }
func f(x T) int { return 0 }
type Bag struct { N int }
testing.Println(\"done\")
" \
"$BANNER
> package pkg/builtins/testing loaded
> type T parked (pending: Bag)
> function f parked (pending: T)
> type T resolved
function f resolved
> done
> "

# --- Case 43: a method on a parked type parks.  T parks
# (waiting on Bag); a method on *T parks waiting on T.  When
# Bag arrives: T resolves, then the method.  After that the
# method is callable. ---
run_repl "pending-method-on-pending-receiver" \
"import \"pkg/builtins/testing\"
type T struct { F Bag }
func (t *T) M() int { return 7 }
type Bag struct { N int }
var x T
testing.Println(x.M())
" \
"$BANNER
> package pkg/builtins/testing loaded
> type T parked (pending: Bag)
> method T.M parked (pending: T)
> type T resolved
method T.M resolved
> > 7
> "

# --- Case 44: a by-value type cycle.  `type A struct { B B }`
# parks A waiting on B; `type B struct { A A }` parks B waiting
# on A.  The two are checked together, as a file's types are, so
# the by-value cycle is reported, and both stay parked (a
# redefinition that breaks the cycle — e.g. a pointer field —
# replaces the parked one). ---
run_repl "pending-cycle-detected" \
"type A struct { B B }
type B struct { A A }
" \
"$BANNER
> type A parked (pending: B)
> type B parked (pending: A)
type A still parked (it does not check)
type B still parked (it does not check)
<repl>:1:1: recursive type: a type cannot contain itself by value (hold the recursive field via a pointer -- *T or @T)
> "

# --- Case 45 (mid-session imports).  pkg/repldemo
# isn't imported by the loaded fixture; user types
# `import "pkg/repldemo"` at the prompt and the loader pulls
# it in.  After the load + type-check + lower, subsequent
# prompt entries can call repldemo.Double. ---
# --- A prompt import REBINDS its name, with a warning: after `import "lib"`,
# `lib` is the local package "lib", not pkg/other/lib, which the prompt imported
# first — its T and K. ---
run_repl "prompt-import-rebinds-alias" \
"import \"pkg/builtins/testing\"
import \"pkg/other/lib\"
testing.Println(lib.K)
import \"lib\"
var t lib.T = lib.T{X: 8}
testing.Println(t.X)
testing.Println(lib.K)
" \
"$BANNER
> package pkg/builtins/testing loaded
> package pkg/other/lib loaded
> 7
> package lib loaded
warning: import lib shadowed; existing references retain the old package
> > 8
> 1000
> " "$OTHERLIB_FIXTURE"

# --- A fixture's import alias (`import L "lib"`) is the fixture's alone: the
# prompt has no L until it imports lib as L itself. ---
run_repl "fixture-alias-not-at-prompt" \
"import \"pkg/builtins/testing\"
testing.Println(L.K)
import L \"lib\"
testing.Println(L.K)
" \
"$BANNER
> package pkg/builtins/testing loaded
> <repl>:1:17: undefined: L
> package lib loaded
> 1000
> " "$ALIASLIB_FIXTURE"

# --- A mid-session import's impl whose receiver is the package's own alias
# (`impl *LS : Loc`, LS = aliashome.S) keys on aliashome.S — even with a
# same-named `LS` already declared at the prompt. ---
run_repl "mid-session-alias-receiver-impl" \
"import \"pkg/builtins/testing\"
type LS struct { Q int }
import \"pkg/aliashome\"
import \"pkg/aliaslib\"
var s aliashome.S = aliashome.MkS(4)
var l *aliaslib.Loc = &s
testing.Println(l.Label())
" \
"$BANNER
> package pkg/builtins/testing loaded
> > package pkg/aliashome loaded
> package pkg/aliaslib loaded
> > > 40
> "

# --- A mid-session import whose interface extends an indirectly loaded
# package's generic interface (directly, and through an `expose` forwarder):
# the parent's methods dispatch. ---
run_repl "mid-session-indirect-generic-parent" \
"import \"pkg/builtins/testing\"
import \"pkg/gsub\"
var s gsub.S = gsub.MkS(7)
var sub *gsub.Sub = &s
testing.Println(sub.Get())
testing.Println(sub.Extra())
" \
"$BANNER
> package pkg/builtins/testing loaded
> package pkg/gsub loaded
> > > 7
> 8
> "

# --- Boxing an imported generic type's instantiation into the generic
# interface its generic-receiver impl satisfies: the impl row IR-gen mints
# at the box, and the instantiated method, reach the VM before the prompt
# runs (not "interface vtable not found" / "interface method slot is
# empty"). ---
run_repl "box-generic-receiver-impl-instantiation" \
"import \"pkg/builtins/testing\"
import \"pkg/gcur\"
import \"pkg/gbase\"
var c gcur.Cursor[int] = gcur.MkInt(5)
var bb *gbase.Base[int] = &c
testing.Println(bb.Get())
" \
"$BANNER
> package pkg/builtins/testing loaded
> package pkg/gcur loaded
> package pkg/gbase loaded
> > > 5
> "

# --- Functions IR-gen appends while generating a prompt entry are lowered
# with it: a generic type's instantiated method used in a prompt function,
# and an imported generic function called from a statement, a function
# and a variable initializer (each panicked "extern not found"). ---
run_repl "generic-instantiation-in-prompt-func" \
"import \"pkg/builtins/testing\"
import \"pkg/gcur\"
func f() int { var c gcur.Cursor[int] = gcur.MkInt(3); return c.Get() }
testing.Println(f())
" \
"$BANNER
> package pkg/builtins/testing loaded
> package pkg/gcur loaded
> > 3
> "

run_repl "imported-generic-func-at-prompt" \
"import \"pkg/builtins/testing\"
import \"pkg/gfn\"
testing.Println(gfn.Pick[int](6))
func q() int { return gfn.Pick[int](7) }
testing.Println(q())
var z int = gfn.Pick[int](8)
testing.Println(z)
" \
"$BANNER
> package pkg/builtins/testing loaded
> package pkg/gfn loaded
> 6
> > 7
> > 8
> "

run_repl "mid-session-indirect-generic-parent-forwarder" \
"import \"pkg/builtins/testing\"
import \"pkg/gsubf\"
var s gsubf.S = gsubf.MkS(7)
var sub *gsubf.Sub = &s
testing.Println(sub.Get())
testing.Println(sub.Extra())
" \
"$BANNER
> package pkg/builtins/testing loaded
> package pkg/gsubf loaded
> > > 7
> 8
> "

# --- A forwarder imported at the prompt: a call, a function value, a constant,
# a variable, a method and an interface of the package it exposes, all through
# the forwarder. ---
run_repl "mid-session-forwarder-members" \
"import \"pkg/builtins/testing\"
import \"pkg/vfwd\"
testing.Println(vfwd.Add(2, 3))
var f *func(int, int) int = vfwd.Add
testing.Println(f(4, 5))
testing.Println(vfwd.MAX)
testing.Println(vfwd.Version)
vfwd.Version = 11
testing.Println(vfwd.Version)
var s vfwd.S = vfwd.MkS(4)
testing.Println(s.Get())
var gt *vfwd.Getter = &s
testing.Println(gt.Get())
" \
"$BANNER
> package pkg/builtins/testing loaded
> package pkg/vfwd loaded
> 5
> > 9
> 42
> 9
> > 11
> > 4
> > 4
> "

# --- The same with the exposed package imported first: the forwarder's members
# are that package's own (one variable, written through either name). ---
run_repl "mid-session-forwarder-after-home" \
"import \"pkg/builtins/testing\"
import \"pkg/vlib\"
import \"pkg/vfwd\"
vfwd.Version = 11
testing.Println(vlib.Version)
testing.Println(vfwd.Add(vlib.MAX, 1))
" \
"$BANNER
> package pkg/builtins/testing loaded
> package pkg/vlib loaded
> package pkg/vfwd loaded
> > 11
> 43
> "

# --- A chain of forwarders imported at the prompt and used, then the package at
# its end. ---
run_repl "mid-session-forwarder-chain-then-home" \
"import \"pkg/builtins/testing\"
import \"pkg/vfwd2\"
testing.Println(vfwd2.Add(vfwd2.MAX, 1))
vfwd2.Version = 11
import \"pkg/vlib\"
testing.Println(vlib.Version)
" \
"$BANNER
> package pkg/builtins/testing loaded
> package pkg/vfwd2 loaded
> 43
> > package pkg/vlib loaded
> 11
> "

# --- A type alias named like a package the session holds but binds no name to
# (one an import exposes, pkg/builtins/lang, pkg/builtins/rt) is a method
# expression's receiver like any other: here at startup. ---
run_repl "prompt-type-alias-named-like-exposed-pkg" \
"import \"pkg/builtins/testing\"
type P struct { x int }
func (p P) Add(a int, b int) int { return p.x + a + b }
type vlib = P
var g *func(P, int, int) int = vlib.Add
testing.Println(g(P{x: 1}, 2, 3))
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > 6
> " "$VFWD_FIXTURE"

# --- The same after a forwarder imported at the prompt. ---
run_repl "prompt-type-alias-named-like-pkg-exposed-at-prompt" \
"import \"pkg/builtins/testing\"
import \"pkg/vfwd\"
type P struct { x int }
func (p P) Add(a int, b int) int { return p.x + a + b }
type vlib = P
var g *func(P, int, int) int = vlib.Add
testing.Println(g(P{x: 1}, 2, 3))
" \
"$BANNER
> package pkg/builtins/testing loaded
> package pkg/vfwd loaded
> > > > > 6
> "

# --- The same named lang. ---
run_repl "prompt-type-alias-named-lang" \
"import \"pkg/builtins/testing\"
type P struct { x int }
func (p P) Add(a int, b int) int { return p.x + a + b }
type lang = P
var g *func(P, int, int) int = lang.Add
testing.Println(g(P{x: 1}, 2, 3))
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > 6
> "

# --- The same named rt. ---
run_repl "prompt-type-alias-named-rt" \
"import \"pkg/builtins/testing\"
type P struct { x int }
func (p P) Add(a int, b int) int { return p.x + a + b }
type rt = P
var g *func(P, int, int) int = rt.Add
testing.Println(g(P{x: 1}, 2, 3))
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > 6
> "

# --- A loaded package's type alias named like a package it imports under
# another name. ---
run_repl "loaded-pkg-type-alias-named-like-aliased-import" \
"import \"pkg/builtins/testing\"
import \"pkg/valias\"
testing.Println(valias.Run())
" \
"$BANNER
> package pkg/builtins/testing loaded
> package pkg/valias loaded
> 6
> "

# --- A type alias named like a package whose path is a single segment, which a
# forwarder imported at the prompt exposes. ---
run_repl "prompt-type-alias-named-like-single-segment-pkg" \
"import \"pkg/builtins/testing\"
import \"pkg/lfwd\"
type P struct { x int }
func (p P) Add(a int, b int) int { return p.x + a + b }
func (p P) Mul(a int, b int) int { return p.x * 100 + a * b }
type locv = P
var g *func(P, int, int) int = locv.Add
testing.Println(g(P{x: 1}, 2, 3))
testing.Println(locv.Mul(P{x: 1}, 2, 3))
testing.Println(lfwd.Add(1, 2))
" \
"$BANNER
> package pkg/builtins/testing loaded
> package pkg/lfwd loaded
> > > > > > 6
> 106
> 1003
> "

# --- A loaded package's type alias named like a single-segment package it
# imports under another name. ---
run_repl "loaded-pkg-type-alias-named-like-single-segment-import" \
"import \"pkg/builtins/testing\"
import \"pkg/lalias\"
testing.Println(lalias.Run())
" \
"$BANNER
> package pkg/builtins/testing loaded
> package pkg/lalias loaded
> 3117
> "

# --- The alias-receiver impl again, with pkg/aliashome loaded only indirectly
# (by pkg/aliaslib's import) before it is imported at the prompt. ---
run_repl "mid-session-alias-receiver-indirect" \
"import \"pkg/builtins/testing\"
import \"pkg/aliaslib\"
import \"pkg/aliashome\"
var s aliashome.S = aliashome.MkS(4)
var l *aliaslib.Loc = &s
testing.Println(l.Label())
" \
"$BANNER
> package pkg/builtins/testing loaded
> package pkg/aliaslib loaded
> package pkg/aliashome loaded
> > > 40
> "

# --- Type and var groups at the prompt: each member is declared as if typed on
# its own (a const group stays whole). ---
run_repl "type-and-var-groups" \
"import \"pkg/builtins/testing\"
type ( PS struct { q int }; PA = int )
var p PS
p.q = 3
var ( v1 PA = 5; v2 int = 6 )
testing.Println(p.q + v1 + v2)
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > 14
> "

run_repl "mid-session-import-call" \
'import "pkg/builtins/testing"
import "pkg/repldemo"
testing.Println(repldemo.Double(21))
' \
"$BANNER
> package pkg/builtins/testing loaded
> package pkg/repldemo loaded
> 42
> "

run_repl "imported-const-expr-own-import" \
'import "pkg/builtins/testing"
import "pkg/rcexpr"
testing.Println(cast(int, rcexpr.X * 10.0))
' \
"$BANNER
> package pkg/builtins/testing loaded
> package pkg/rcexpr loaded
> 30
> "

# --- A prompt constant expression names the package `a` meant when it was
# declared, though a later prompt import rebinds `a`. ---
run_repl "const-expr-keeps-its-binding" \
'import "pkg/builtins/testing"
import a "pkg/rcbase"
const X float64 = a.B * 2.0
import a "pkg/rcother"
testing.Println(cast(int, X * 10.0), cast(int, a.B))
' \
"$BANNER
> package pkg/builtins/testing loaded
> package pkg/rcbase loaded
> > package pkg/rcother loaded
warning: import a shadowed; existing references retain the old package
> 30 100
> "

# --- A line of several entries — an import, declarations, statements — is
# evaluated entry by entry, in order, as if each were entered on its own. ---
run_repl "unit-several-entries" \
'import "pkg/builtins/testing"
import "pkg/repldemo"; var a int = repldemo.Double(4); func twice(n int) int { return n + n }; testing.Println(a, twice(a))
var b int = 1; var c int = b + 1
testing.Println(b, c)
' \
"$BANNER
> package pkg/builtins/testing loaded
> 8 16
package pkg/repldemo loaded
> > 1 2
> "

# --- A variable inferred from a call returning an imported generic
# instantiation — typed at the prompt, and parked on its initializer's function
# then resolved — has that type: its fields and methods work. ---
run_repl "inferred-var-imported-generic" \
'import "pkg/builtins/testing"
import "pkg/replgen"
var c = replgen.MkCell(5)
var d = e()
func e() replgen.Cell[int] { return replgen.MkCell(6) }
testing.Println(c.v, d.v, c.Get(), d.Get())
' \
"$BANNER
> package pkg/builtins/testing loaded
> package pkg/replgen loaded
> > variable d parked (pending: e)
> variable d resolved
> 5 6 5 6
> "

# --- A generic function's body monomorphized at the prompt calls a package the
# session never imports (pkg/replgbody's body reaches pkg/replgdep): its
# struct-returning callee, constant and impl are registered — whether the
# generic's package was loaded with the main file, which imports it, or by the
# prompt's import. ---
run_repl "generic-body-deps-startup-import" \
'import "pkg/builtins/testing"
import "pkg/replgbody"
testing.Println(replgbody.Outer[int](1))
' \
"$BANNER
> package pkg/builtins/testing loaded
> package pkg/replgbody loaded
> 143
> " "$GBODY_FIXTURE"

run_repl "generic-body-deps-prompt-import" \
'import "pkg/builtins/testing"
import "pkg/replgbody"
testing.Println(replgbody.Outer[int](2))
' \
"$BANNER
> package pkg/builtins/testing loaded
> package pkg/replgbody loaded
> 245
> "

# --- A named type that names itself (`type Tree @[]Tree`) and two that name
# each other (parked until both are declared, then resolved together) have those
# types at the prompt. ---
run_repl "named-type-self-reference" \
'import "pkg/builtins/testing"
type Tree @[]Tree
func depth(t Tree) int { var d int = 0; for i := 0; i < len(t); i++ { var c int = depth(t[i]); if c > d { d = c } }; return d + 1 }
var leaf Tree = make_slice(Tree, 0)
var top Tree = make_slice(Tree, 1)
top[0] = leaf
testing.Println(depth(top))
type SA @[]SB
type SB @[]SA
var sa SA = make_slice(SB, 2)
sa[1] = make_slice(SA, 3)
testing.Println(len(sa), len(sa[1]))
' \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > > 2
> type SA parked (pending: SB)
> type SB parked (pending: SA)
type SA resolved
type SB resolved
> > > 2 3
> "

# --- A named type that names an alias declared after it, parked as a group with
# it (the alias is built first), and a function whose recursive local is
# destroyed at the prompt. ---
run_repl "named-type-alias-cycle-and-local" \
'import "pkg/builtins/testing"
type TN2 @[]TA2
type TA2 = @[]TN2
var tn TN2 = make_slice(TA2, 1)
tn[0] = make_slice(TN2, 2)
tn[0][1] = make_slice(TA2, 3)
testing.Println(len(tn), len(tn[0]), len(tn[0][1]))
type Tree @[]Tree
func f() int { var t Tree = make_slice(Tree, 2); t[0] = make_slice(Tree, 1); t[0][0] = make_slice(Tree, 3); return len(t) + len(t[0]) + len(t[0][0]) }
testing.Println(f(), f())
' \
"$BANNER
> package pkg/builtins/testing loaded
> type TN2 parked (pending: TA2)
> type TA2 parked (pending: TN2)
type TN2 resolved
type TA2 resolved
> > > > 1 2 3
> > > 6 6
> "

# --- Case 46 (import alias): `import alt "pkg/repldemo"`
# binds the package to `alt` rather than the default last-segment
# name.  Calls through the alias work; the default name `repldemo`
# does NOT (would be an undefined identifier).  Verifies the
# alias-bearing branch of evalReplImport. ---
run_repl "mid-session-import-alias" \
'import "pkg/builtins/testing"
import alt "pkg/repldemo"
testing.Println(alt.Double(11))
' \
"$BANNER
> package pkg/builtins/testing loaded
> package pkg/repldemo loaded
> 22
> "

# --- Case 47 (re-import idempotence): importing the same
# package twice in a session is a no-op on the second attempt —
# replProcessedPkgs.containsPath skips re-processing.  The
# session scope still has the alias defined, so the call works.
# ---
run_repl "mid-session-reimport-idempotent" \
'import "pkg/builtins/testing"
import "pkg/repldemo"
import "pkg/repldemo"
testing.Println(repldemo.Double(5))
' \
"$BANNER
> package pkg/builtins/testing loaded
> package pkg/repldemo loaded
> package pkg/repldemo loaded
> 10
> "

# --- Case 47b (a top-level `var` decl AFTER a mid-session import).  The
# import's per-package LowerModule leaves the VM's module-lowering context at the
# imported package; a following `var g` must be qualified under the SESSION module
# (SetModuleContext restores it) — else MaterializeOneGlobal registers the global
# under the import's package while the init synthetic stores under "main", a
# null-address SIGSEGV.  testing comes from the fixture, so this exercises
# SetModuleContext independent of the prompt-import-of-testing path. ---
run_repl "var-decl-after-mid-session-import" \
'import "pkg/builtins/testing"
import "pkg/repldemo"
var g int = 42
testing.Println(g)
' \
"$BANNER
> package pkg/builtins/testing loaded
> package pkg/repldemo loaded
> > 42
> "

# --- Case 47c (mid-session import of testing, an injected VARIADIC
# package, then boxing a PROMPT-DEFINED type into it).  Against NOTESTING_FIXTURE
# so `import "pkg/builtins/testing"` is a genuine first-time mid-session import:
# the prompt then knows testing.Println is `...*any` (RegisterImportFuncSigs) and a
# subsequent prompt-defined `type Fahr int` value boxes + prints.  Exercises the
# whole prompt-import-and-use-testing path. ---
run_repl "mid-session-import-testing-box-prompt-type" \
'import "pkg/builtins/testing"
type Fahr int
var f Fahr
f = 451
testing.Println(f)
' \
"$BANNER
> package pkg/builtins/testing loaded
> > > > 451
> " \
"$NOTESTING_FIXTURE"

# --- Case 47a (mid-session import of a __c_call package is rejected
# cleanly, WITHOUT killing the session).  pkg/std/os uses native-only __c_call,
# which the VM cannot interpret; importing it at the prompt must surface the
# frontend "cannot be interpreted" type error and leave the session alive so a
# follow-up turn still evaluates (helper(7) -> 14).  Regression guard: the
# frontend check records the error on the persisted checker, but the import loop
# must skip lowering the erroring package — else IR-gen's unconditional OP_C_CALL
# reaches lower_instr's default arm and aborts the whole session. ---
# --- A mid-session import that loads a failing package (an undefined generic
# parent) and a clean one: the error is reported, the failing package never
# reaches IR-gen, and the session survives. ---
run_repl_import_rejected "mid-session-import-bad-generic-parent" \
'import "pkg/builtins/testing"
import "pkg/gbad"
testing.Println(helper(7))
' \
    "Nope" \
    "14"

# --- A package imported mid-session is checked apart from the session: a name
# declared at the prompt is not one the package can use, in its .bn or its
# interface's generic bodies; the session survives. ---
run_repl_import_rejected "mid-session-import-no-prompt-names" \
'import "pkg/builtins/testing"
type secret int
import "pkg/rsecret"
testing.Println(helper(7))
' \
    "undefined: secret" \
    "14"

# --- A package importing a failed one is not imported either (and says so);
# the session survives. ---
run_repl_import_rejected "mid-session-import-depends-on-failed" \
'import "pkg/builtins/testing"
import "pkg/gbad"
import "pkg/gbaddep"
testing.Println(helper(7))
' \
    "failed type-checking, loading or initialization): pkg/gbaddep" \
    "14"

# --- An import that fails type-checking does not rebind its alias: `x` still
# names pkg/xa/x, in the checker and in IR-gen alike. ---
run_repl_import_rejected "mid-session-failed-import-keeps-alias" \
'import "pkg/builtins/testing"
import "pkg/xa/x"
import "pkg/xb/x"
testing.Println(x.G(3))
' \
    "failed type-checking, loading or initialization): pkg/xb/x" \
    "103"

# --- An import that fails ends its code unit: the statement after it on the
# same line does not run, and the next line does. ---
actual=$(printf '%s' 'import "pkg/builtins/testing"
import "pkg/xb/x"; testing.Println(4242)
testing.Println(77)
' | "$BNI_BIN" --repl \
    -I "$("$BINATE_DIR/scripts/binate-paths.sh" --iface --base "$BINATE_DIR")" -L "$("$BINATE_DIR/scripts/binate-paths.sh" --impl --base "$BINATE_DIR")" \
    -I "$TMP" -L "$TMP" -main-file "$FIXTURE" 2>&1)
if printf '%s' "$actual" | grep -qF "failed type-checking, loading or initialization): pkg/xb/x" \
        && printf '%s' "$actual" | grep -qF "77" && ! printf '%s' "$actual" | grep -qF "4242"; then
    echo "PASS: unit-failed-import-ends-unit"
    PASSES=$((PASSES + 1))
else
    echo "FAIL: unit-failed-import-ends-unit"
    echo "  expected: the import rejected, 77 printed, 4242 not"
    echo "  actual:"; printf '%s\n' "$actual" | sed 's/^/    /'
    FAILS=$((FAILS + 1))
    FAIL_NAMES="$FAIL_NAMES unit-failed-import-ends-unit"
fi

run_repl_import_rejected "mid-session-import-ccall-rejected" \
'import "pkg/builtins/testing"
import "pkg/std/os"
testing.Println(helper(7))
' \
    "__c_call cannot be interpreted" \
    "14"

# --- Case 48 (parked-member iota-repeat).  B0 = M<<iota
# parks (pending M); the bare B1 repeats B0's M-dependent initializer, so
# it parks too.  When M=2 arrives both resolve, and B1 must be the
# REPEATED value 2<<1 = 4 — NOT the plain iota index 1.
# Transcript verified by driving a gen1-built bni manually. ---
run_repl "pending-const-group-bare-iota-repeat" \
"import \"pkg/builtins/testing\"
const ( B0 int = M << iota; B1 )
const M int = 2
testing.Println(B1)
" \
"$BANNER
> package pkg/builtins/testing loaded
> constant B0 parked (pending: M)
constant B1 parked (pending: M)
> constant B0 resolved
constant B1 resolved
> 4
> "

# --- Case 49: a parked declaration whose missing name arrives with a
# type that does not fit stays parked: its error is shown once, and
# a later declaration that fits resolves it. ---
run_repl "failed-retry-stays-parked" \
"import \"pkg/builtins/testing\"
var x int = y
var y bool = true
var y int = 2
testing.Println(x)
" \
"$BANNER
> package pkg/builtins/testing loaded
> variable x parked (pending: y)
> variable x still parked (it does not check)
<repl>:1:13: cannot assign bool to int
> warning: variable y shadowed (incompatible type); existing references retain the old variable; parked declarations will see the new one: variable x
variable x resolved
> 2
> "

# --- Case 50: a type redefined at the prompt with another definition shadows
# it: the values and code made before keep the old type, its layout and its
# methods, and what follows names the new one, which has methods of its own.  An
# identical redefinition is the type itself.  Both types' runtime names read as
# written. ---
run_repl "type-redefinition-shadows" \
"import \"pkg/builtins/testing\"
type T struct { a int }
func (t T) Get() int { return t.a }
var o T = T{a: 1}
type T struct { a int }
type T struct { b int; c int }
func (t T) Get() int { return t.b + t.c }
var n T = T{b: 2, c: 3}
testing.Println(o.Get())
testing.Println(n.Get())
import \"pkg/builtins/reflect\"
testing.Println(reflect.TypeOf(&o).Name)
testing.Println(reflect.TypeOf(&n).Name)
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > warning: type T shadowed (incompatible definition); existing values and code keep the old type
> > > 1
> 5
> package pkg/builtins/reflect loaded
> main.T
> main.T
> "

# --- A generic type redefined at the prompt with another definition shadows it,
# as a type does: the values and code made before keep the old generic and its
# methods -- a generic function declared before still makes the old one's
# instances, those first made after the shadow too -- and what follows names the
# new one, which has methods of its own.
# An identical redefinition, its type parameter renamed, is the generic itself.
# Both instances' runtime names read as written. ---
run_repl "generic-type-redefinition-shadows" \
"import \"pkg/builtins/testing\"
type B[T any] struct { a T }
func (b @B[T]) Get() T { return b.a }
var o @B[int] = make(B[int])
o.a = 1
func mk[T any](x T) @B[T] { var b @B[T] = make(B[T]); b.a = x; return b }
type B[U any] struct { a U }
type B[T any] struct { b T; c T }
func (b @B[T]) Get() T { return b.c }
var n @B[int] = make(B[int])
n.b = 2
n.c = 3
testing.Println(o.Get())
testing.Println(n.Get())
testing.Println(mk[int16](7).Get())
import \"pkg/builtins/reflect\"
testing.Println(reflect.TypeOf(o).Name)
testing.Println(reflect.TypeOf(n).Name)
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > > > warning: type B shadowed (incompatible definition); existing values and code keep the old type
> > > > > 1
> 3
> 7
> package pkg/builtins/reflect loaded
> main.B__bn_inst__1_N0_3_int
> main.B__bn_inst__1_N0_3_int
> "

# --- A generic interface declared again at the prompt: one with the same methods,
# its type parameter renamed, is the interface itself; one with other methods
# shadows it.  The old interface's values, and a generic function declared before,
# keep it; a value of the old instance is no value of the new one; a bare name is
# rejected.  A declaration parked on a generic interface's name resolves once it is
# declared. ---
run_repl "generic-iface-redefinition-shadows" \
"import \"pkg/builtins/testing\"
func f(x *J[int]) int { return x.Get() }
interface J[T any] { Get() T }
interface I[T any] { Get() T }
type S struct { v int }
func (s *S) Get() int { return s.v }
impl *S : I[int], J[int]
var s S = S{v: 4}
testing.Println(f(&s))
var o *I[int] = &s
func get[T any](x *I[T]) T { return x.Get() }
interface I[U any] { Get() U }
interface I[T any] { Get() T; Put(v T) }
func (s *S) Put(v int) { s.v = v }
impl *S : I[int]
var n *I[int] = &s
n.Put(9)
testing.Println(get[int](o))
testing.Println(n.Get())
o = n
var x *I
" \
"$BANNER
> package pkg/builtins/testing loaded
> function f parked (pending: J)
> function f resolved
> > > > > > 4
> > > > warning: interface I shadowed (incompatible definition); existing impls and values keep the old interface
> > > > > 9
> 9
> <repl>:1:5: cannot assign *I[int] to *I[int] (shadowed)
> <repl>:1:8: generic interface used without type arguments
> "

# --- A struct with a managed field shadowed: each definition's values keep
# their own layout and helpers, and a value of the old type is no value of the
# new one -- the diagnostic names the old type as shadowed. ---
run_repl "type-redefinition-shadows-managed" \
"import \"pkg/builtins/testing\"
type B struct { s @[]char }
var o B = B{s: \"old\"}
type B struct { n int; s @[]char }
var n B = B{n: 2, s: \"new\"}
testing.Println(o.s)
testing.Println(n.s)
var m B = o
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > warning: type B shadowed (incompatible definition); existing values and code keep the old type
> > old
> new
> <repl>:1:11: cannot assign B (shadowed) to B
> "

# --- A type with an impl shadowed: the old impl stays the old type's (its values
# box and dispatch as before), and the new type has none until it declares its
# own -- a boxing of a new value parks on it, as for any session type, and a
# function declared before takes the new type through it. ---
run_repl "type-redefinition-shadows-impls" \
"import \"pkg/builtins/testing\"
interface Sizer { Size() int }
type Crate struct { n int }
func (b *Crate) Size() int { return b.n }
impl *Crate : Sizer
var b Crate
b.n = 4
var s *Sizer = &b
func total(x *Sizer) int { return x.Size() + 1 }
type Crate struct { n int; k int }
var c Crate
c.n = 5
var t *Sizer = &c
func (b *Crate) Size() int { return b.n * 100 }
impl *Crate : Sizer
var u *Sizer = &c
testing.Println(s.Size())
testing.Println(total(&b))
testing.Println(u.Size())
testing.Println(total(&c))
testing.Println(t.Size())
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > > > > > warning: type Crate shadowed (incompatible definition); existing values and code keep the old type
> > > variable t parked (pending: *Crate:Sizer)
> > variable t resolved
> > 4
> 5
> 500
> 501
> 500
> "

# --- A type redefinition that parks is waited for by a declaration typed after it,
# which then takes the new type; the REPL warns of the shadow as the redefinition
# resolves, and a value of the old type is no value of the new one. ---
run_repl "type-redefinition-waited-for" \
"import \"pkg/builtins/testing\"
type T struct { a int }
var o T = T{a: 1}
type T struct { pad int; a int; u U }
func g(t T) int { return t.a + h() }
func h() int { return 1 }
type U int
var n T
n.a = 5
testing.Println(g(n))
n = o
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > type T parked (pending: U)
> function g parked (pending: h, T)
> > type T resolved
warning: type T shadowed (incompatible definition); existing values and code keep the old type; parked declarations will see the new one: function g
function g resolved
> > > 6
> <repl>:1:5: cannot assign T (shadowed) to T
> "

# --- A use of a method the new type does not have yet parks, as for any session
# type, and resolves when the method is declared. ---
run_repl "type-redefinition-forward-method" \
"import \"pkg/builtins/testing\"
type T struct { a int }
func (t T) M() int { return t.a }
type T struct { n int }
func gt(t T) int { return t.M() }
func (t T) M() int { return t.n * 2 }
var vt T = T{n: 21}
testing.Println(gt(vt))
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > warning: type T shadowed (incompatible definition); existing values and code keep the old type
> function gt parked (pending: T.M)
> function gt resolved
> > 42
> "

# --- A diagnostic naming two shadowed versions of a type numbers them among the
# session's definitions; an instance of a shadowed type names it so. ---
run_repl "type-redefinition-versions" \
"type Bx[X any] struct { v X }
type T struct { a int }
var o1 T
var b1 Bx[T]
type T struct { b int }
var o2 T
type T struct { c int }
o2 = o1
var b3 Bx[T] = b1
" \
"$BANNER
> > > > > warning: type T shadowed (incompatible definition); existing values and code keep the old type
> > warning: type T shadowed (incompatible definition); existing values and code keep the old type
> <repl>:1:6: cannot assign T (shadowed #1) to T (shadowed #2)
> <repl>:1:16: cannot assign Bx[T (shadowed)] to Bx[T]
> "

# --- A type group typed at the prompt is read as a file reads one: a member naming a
# later member waits for it, so U, read with the new T, is shadowed too. ---
run_repl "type-redefinition-group-together" \
"import \"pkg/builtins/testing\"
type T struct { a int }
type U struct { t T }
type ( U struct { t T }; T struct { a int; b int } )
var u U
u.t.a = 1
u.t.b = 2
testing.Println(u.t.a + u.t.b)
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > type U parked (pending: T)
warning: type T shadowed (incompatible definition); existing values and code keep the old type; parked declarations will see the new one: type U
type U resolved
warning: type U shadowed (incompatible definition); existing values and code keep the old type
> > > > 3
> "

# --- A group redefining types that name each other redefines them together: the new
# P's q holds a new Q, and the group retyped as it is keeps both.  Generic types too. ---
run_repl "type-redefinition-group-mutual" \
"import \"pkg/builtins/testing\"
type ( P struct { q @Q }; Q struct { p @P } )
type ( P struct { q @Q; x int }; Q struct { p @P; y int } )
var np @P = make(P)
np.q = make(Q)
np.q.y = 7
testing.Println(np.q.y)
type ( P struct { q @Q; x int }; Q struct { p @P; y int } )
type ( B[T any] struct { c @C[T] }; C[T any] struct { b @B[T] } )
type ( B[T any] struct { c @C[T]; x T }; C[T any] struct { b @B[T]; y T } )
var nb @B[int] = make(B[int])
nb.c = make(C[int])
nb.c.y = 5
testing.Println(nb.c.y)
" \
"$BANNER
> package pkg/builtins/testing loaded
> type P parked (pending: Q)
type Q parked (pending: P)
type P resolved
type Q resolved
> type P parked (pending: Q)
type Q parked (pending: P)
type P resolved
type Q resolved
warning: type P shadowed (incompatible definition); existing values and code keep the old type
warning: type Q shadowed (incompatible definition); existing values and code keep the old type
> > > > 7
> type P parked (pending: Q)
type Q parked (pending: P)
type P resolved
type Q resolved
> type B parked (pending: C)
type C parked (pending: B)
type B resolved
type C resolved
> type B parked (pending: C)
type C parked (pending: B)
type B resolved
type C resolved
warning: type B shadowed (incompatible definition); existing values and code keep the old type
warning: type C shadowed (incompatible definition); existing values and code keep the old type
> > > > 5
> "

# --- A definition retyped as it was -- an instance of another package's generic, a
# function value -- is the type itself: nothing is shadowed. ---
run_repl "type-redefinition-identical" \
"import \"pkg/builtins/testing\"
import \"pkg/std/containers/vec\"
type V struct { v @vec.Vec[int]; f *func(int) int }
var o V
type V struct { v @vec.Vec[int]; f *func(int) int }
var n V = o
testing.Println(1)
" \
"$BANNER
> package pkg/builtins/testing loaded
> package pkg/std/containers/vec loaded
> > > > > 1
> "

# --- A parked redefinition resolves in one group with the method and impl typed
# after it, which are the new type's. ---
run_repl "type-redefinition-retried-group" \
"import \"pkg/builtins/testing\"
interface Sizer { Size() int }
type Crate struct { n int }
func (b *Crate) Size() int { return b.n }
impl *Crate : Sizer
type Crate struct { n int; k int; u U }
func (b *Crate) Size() int { return b.n * 100 }
impl *Crate : Sizer
type U int
var c Crate
c.n = 3
var s *Sizer = &c
testing.Println(s.Size())
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > type Crate parked (pending: U)
> method Crate.Size parked (pending: Crate)
> impl *Crate : Sizer parked (pending: Crate)
> type Crate resolved
warning: type Crate shadowed (incompatible definition); existing values and code keep the old type; parked declarations will see the new one: method Crate.Size, impl *Crate : Sizer
method Crate.Size resolved
impl *Crate : Sizer resolved
> > > > 300
> "

# --- An interface redefined at the prompt with another method set shadows it: the
# values and impls made before keep the old interface and dispatch through it, a
# conversion to the new one waits for an impl of it -- shown by the name written --
# and a value of the old one is no value of the new, the diagnostic naming the old
# one as shadowed.  An identical redefinition is the interface itself. ---
run_repl "interface-redefinition-shadows" \
"import \"pkg/builtins/testing\"
interface Shape { Area() int }
type Sq struct { s int }
func (q *Sq) Area() int { return q.s * q.s }
impl *Sq : Shape
func mk(n int) @Sq { var q @Sq = make(Sq); q.s = n; return q }
var a @Shape = mk(3)
interface Shape { Area() int }
var b @Shape = mk(4)
testing.Println(a.Area() + b.Area())
interface Shape { Area() int; Side() int }
func (q *Sq) Side() int { return q.s }
var c @Shape = mk(2)
impl *Sq : Shape
testing.Println(c.Area() + c.Side())
testing.Println(a.Area())
var d @Shape = a
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > > > > > 25
> warning: interface Shape shadowed (incompatible definition); existing impls and values keep the old interface
> > variable c parked (pending: @Sq:Shape)
> variable c resolved
> 6
> 9
> <repl>:1:16: cannot assign @Shape (shadowed) to @Shape
> "

# --- An interface declared again as it was, once its parent's name names an
# interface that shadows the parent, is another interface: it shadows the old one,
# and the old and new interfaces' values each dispatch through their own. ---
run_repl "interface-redefinition-parent-shadowed" \
"import \"pkg/builtins/testing\"
interface J { A() int }
interface I : J { B() int }
type T struct { n int }
func (t *T) A() int { return t.n }
func (t *T) B() int { return t.n * 2 }
impl *T : I
func mk(n int) @T { var t @T = make(T); t.n = n; return t }
var x @I = mk(5)
interface J { A() int; C() int }
interface I : J { B() int }
func (t *T) C() int { return 7 }
impl *T : I
var y @I = mk(1)
testing.Println(x.A() + x.B())
testing.Println(y.A() + y.B() + y.C())
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > > > > > warning: interface J shadowed (incompatible definition); existing impls and values keep the old interface
> warning: interface I shadowed (incompatible definition); existing impls and values keep the old interface
> > > > 15
> 10
> "

# --- An interface redefinition that parks is waited for by the declarations typed
# after it that name the interface -- an impl, a function -- which then take the new
# interface; the REPL warns of the shadow as the redefinition resolves, and a value
# of the old interface keeps dispatching through it. ---
run_repl "interface-redefinition-waited-for" \
"import \"pkg/builtins/testing\"
interface I { M() int }
type T struct { n int }
func (t *T) M() int { return t.n }
impl *T : I
func mk(n int) @T { var t @T = make(T); t.n = n; return t }
var o @I = mk(3)
interface I { M() int; N() U }
func (t *T) N() U { return 4 }
impl *T : I
func g(x @I) int { return x.M() + cast(int, x.N()) }
type U int
testing.Println(g(mk(1)))
testing.Println(o.M())
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > > > interface I parked (pending: U)
> method T.N parked (pending: U)
> impl *T : I parked (pending: I)
> function g parked (pending: I)
> interface I resolved
warning: interface I shadowed (incompatible definition); existing impls and values keep the old interface; parked declarations will see the new one: impl *T : I, function g
method T.N resolved
impl *T : I resolved
function g resolved
> 5
> 3
> "

# --- Case 51: an interface and an impl declared at the prompt: a boxed
# value dispatches, in a statement and in a function; a same-signature
# method redefinition is dispatched to, a shadowing one is not (the impl
# keeps the method it was built with). ---
run_repl "interface-impl-at-prompt" \
"import \"pkg/builtins/testing\"
interface Sizer { Size() int }
type Crate struct { n int }
func (b *Crate) Size() int { return b.n }
impl *Crate : Sizer
var b Crate
b.n = 4
var s *Sizer = &b
testing.Println(s.Size())
func total(x *Sizer) int { return x.Size() + 1 }
testing.Println(total(&b))
func (b *Crate) Size() int { return b.n * 10 }
testing.Println(s.Size())
func (b *Crate) Size(k int) int { return k }
testing.Println(s.Size())
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > > > > 4
> > 5
> > 40
> warning: Crate.Size shadowed (incompatible signature); existing callers retain old definition
> 40
> "

# --- Case 52: impls at the prompt on a value receiver, on a named
# managed slice, and of a generic interface. ---
run_repl "impl-receivers-and-generic-interface" \
"import \"pkg/builtins/testing\"
interface Sizer { Size() int }
type V struct { n int }
func (v V) Size() int { return v.n + 100 }
impl V : Sizer
var v V
v.n = 2
var s *Sizer = &v
testing.Println(s.Size())
type MS @[]int
func (m MS) Size() int { return len(m) }
impl MS : Sizer
var ms MS = make_slice(int, 3)
var sm *Sizer = &ms
testing.Println(sm.Size())
interface Getter[T any] { Get() T }
type IntBox struct { v int }
func (b *IntBox) Get() int { return b.v }
impl *IntBox : Getter[int]
var ib IntBox
ib.v = 9
var g *Getter[int] = &ib
testing.Println(g.Get())
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > > > > 102
> > > > > > 3
> > > > > > > > 9
> "

# --- Case 53: a name redefined at the prompt across kinds, a type or an interface on
# one side, shadows the old binding, with a warning saying why: the values and code
# made before keep it -- a type's values and methods, an interface's boxes and impls,
# a variable's global -- and the name means the new binding. ---
run_repl "across-kinds-shadow" \
"import \"pkg/builtins/testing\"
interface Sizer { Size() int }
type Crate struct { n int }
func (c *Crate) Size() int { return c.n }
impl *Crate : Sizer
func mk(n int) @Crate { var c @Crate = make(Crate); c.n = n; return c }
var s @Sizer = mk(4)
var o Crate = Crate{n: 5}
func size() int { return s.Size() + o.n }
var Crate int = 10
const Sizer = 20
testing.Println(size() + Crate + Sizer)
var vv int = 1
func getv() int { return vv }
type vv struct { a int }
var x vv = vv{a: 2}
testing.Println(getv() + x.a)
interface vv { M() int }
type Sizer int
var y Sizer = 7
testing.Println(cast(int, y))
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > > > > > warning: type Crate shadowed (redeclared as a variable); existing values and code keep the old type
> warning: interface Sizer shadowed (redeclared as a constant); existing impls and values keep the old interface
> 39
> > > warning: variable vv shadowed (redeclared as a type); existing references retain the old variable
> > 3
> warning: type vv shadowed (redeclared as an interface); existing values and code keep the old type
> warning: constant Sizer shadowed; existing references retain the old constant
> > 7
> "

# --- A function over a type keeps the type's values and methods for the code made
# before; a type over a function keeps the function for its callers (a function
# shadowed by another kind of name gets no warning, as by an import); a type over a
# name once a type is another type, with its own methods. ---
run_repl "across-kinds-shadow-functions" \
"import \"pkg/builtins/testing\"
type P struct { n int }
func (p P) Get() int { return p.n }
var a P = P{n: 3}
func ga() int { return a.Get() }
func P() int { return 100 }
testing.Println(ga() + P())
func f() int { return 5 }
func cf() int { return f() }
type f struct { k int }
var b f = f{k: 6}
testing.Println(cf() + b.k)
type P struct { m int }
func (p P) Get() int { return p.m * 2 }
var c P = P{m: 8}
testing.Println(c.Get() + ga())
var u int = 1
func gu() int { return u }
interface u { M() int }
testing.Println(gu())
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > warning: type P shadowed (redeclared as a function); existing values and code keep the old type
> 103
> > > > > 11
> > > > 19
> > > warning: variable u shadowed (redeclared as an interface); existing references retain the old variable
> 1
> "

# --- A type and an interface redefining variables across kinds that park are
# waited for by the declarations typed after them that use the name as a type -- a
# method's receiver, a result, a pointer -- which then take the new type and
# interface; code written before keeps the variable. ---
run_repl "across-kinds-waited-for" \
"import \"pkg/builtins/testing\"
var vv int = 2
func gv() int { return vv }
type vv struct { a U }
func (x vv) Get() int { return cast(int, x.a) + 1 }
func mk() vv { var r vv; r.a = 4; return r }
var u int = 1
interface u { M() U }
var p *u
type U int
testing.Println(gv() + mk().Get())
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > type vv parked (pending: U)
> method vv.Get parked (pending: vv)
> function mk parked (pending: vv)
> > interface u parked (pending: U)
> variable p parked (pending: u)
> type vv resolved
warning: variable vv shadowed (redeclared as a type); existing references retain the old variable; parked declarations will see the new one: method vv.Get, function mk
method vv.Get resolved
function mk resolved
interface u resolved
warning: variable u shadowed (redeclared as an interface); existing references retain the old variable; parked declarations will see the new one: variable p
variable p resolved
> 7
> "

# --- Across kinds, an alias is not declared over a generic function, nor anything
# over a generic alias. ---
run_repl "across-kinds-generic-aliases-rejected" \
"func F[X any](x X) X { return x }
type F = int
type L[T any] = @[]T
type L struct { a int }
interface L { M() }
" \
"$BANNER
> > <repl>:1:1: cannot redefine function F as a type
> > <repl>:1:1: cannot redefine type L
> <repl>:1:1: cannot redefine type L as an interface
> "

# --- A generic function across kinds: a type over one leaves the code declared
# before calling it; a generic function over a type or a generic interface shadows
# it, the values made before keeping the type. ---
run_repl "generic-functions-across-kinds-shadow" \
"import \"pkg/builtins/testing\"
func G[X any](x X) X { return x }
func useG() int { return G[int](3) }
type G struct { a int }
var g G
g.a = 4
testing.Println(g.a + useG())
type H struct { b int }
var h H
h.b = 5
func H[X any](x X) X { return x }
testing.Println(H[int](h.b) + 1)
interface J[T any] { Get() T }
func J[X any](x X) X { return x }
testing.Println(J[int](2))
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > > 7
> > > > warning: type H shadowed (redeclared as a function); existing values and code keep the old type
> 6
> > warning: interface J shadowed (redeclared as a function); existing impls and values keep the old interface
> 2
> "

# --- A generic type or interface across kinds: a variable over a generic type
# leaves its values and the code declared before with it; a generic type over the
# variable takes the name again; a type over a generic interface, an interface over
# a type, and an import over a generic type shadow as across other kinds. ---
run_repl "generics-across-kinds-shadow" \
"import \"pkg/builtins/testing\"
type B[T any] struct { v T }
var o B[int]
o.v = 4
func get[T any](b B[T]) T { return b.v }
var B int = 7
testing.Println(get[int](o) + B)
type B[T any] struct { w T }
var n B[int]
n.w = 5
testing.Println(n.w + get[int](o))
interface G[T any] { Get() T }
type G struct { a int }
var g G
g.a = 3
testing.Println(g.a)
type V int
interface V[T any] { Get() T }
import B \"pkg/std/strings\"
var sb = B.NewBuilder()
testing.Println(sb.Len() + get[int](o))
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > warning: type B shadowed (redeclared as a variable); existing values and code keep the old type
> 11
> warning: variable B shadowed (redeclared as a type); existing references retain the old variable
> > > 9
> > warning: interface G shadowed (redeclared as a type); existing impls and values keep the old interface
> > > 3
> > warning: type V shadowed (redeclared as an interface); existing values and code keep the old type
> package pkg/std/strings loaded
warning: type B shadowed (redeclared as an import); existing values and code keep the old type
> > 4
> "

# --- An import at the prompt is rejected where a variable declaration would be:
# over an alias or a forward-declared type.  A rejected import binds none of its
# specs (`ok` stays unbound), and the names keep their meaning. ---
run_repl "import-rejected-where-a-variable-is" \
"import \"pkg/builtins/testing\"
type A = int
type F
import A \"pkg/std/strings\"
import ( ok \"pkg/std/strings\"; F \"pkg/std/strings\" )
var o = ok.NewBuilder()
type F struct { n int }
var a A = 3
var f F
f.n = 4
testing.Println(a + f.n)
import strs \"pkg/std/strings\"
var sb = strs.NewBuilder()
testing.Println(sb.Len())
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > <repl>:1:8: cannot redefine type A as an import
> <repl>:1:32: cannot redefine type F as an import
> variable o parked (pending: ok)
> > > > > 7
> package pkg/std/strings loaded
> > 0
> "

# --- An import at the prompt replaces a declaration parked under its name, as a
# declaration does: the parked type Gp is dropped, so declaring what it waits on
# resolves only o, and Gp stays the package. ---
run_repl "import-drops-parked-declaration-of-its-name" \
"import \"pkg/builtins/testing\"
var o Und
type Gp struct { a int; b Und }
import Gp \"pkg/std/strings\"
type Und int
var sb = Gp.NewBuilder()
testing.Println(sb.Len())
testing.Println(o)
" \
"$BANNER
> package pkg/builtins/testing loaded
> variable o parked (pending: Und)
> type Gp parked (pending: Und)
> package pkg/std/strings loaded
> variable o resolved
> > 0
> 0
> "

# --- Case 54: an impl whose type lacks a method parks on it (`C.Size`); a
# conversion needing the impl parks on the impl (`*C:Sizer`); declaring the
# method resolves both. ---
run_repl "impl-parks-on-method" \
"import \"pkg/builtins/testing\"
interface Sizer { Size() int }
type C struct { n int }
impl *C : Sizer
var c C
c.n = 4
var s *Sizer = &c
func (c *C) Size() int { return c.n }
var s2 *Sizer = &c
testing.Println(s2.Size())
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > impl *C : Sizer parked (pending: C.Size)
> > > variable s parked (pending: *C:Sizer)
> impl *C : Sizer resolved
variable s resolved
> > 4
> "

# --- Case 55: functions converting to an interface and to its parent
# wait on an impl; an impl of the child interface resolves both. ---
run_repl "conversion-waits-on-impl-of-child" \
"import \"pkg/builtins/testing\"
interface P { A() int }
interface Q : P { B() int }
type D struct { n int }
func asP(d *D) *P { return d }
func asQ(d *D) *Q { return d }
func (d *D) A() int { return d.n }
func (d *D) B() int { return d.n + 1 }
impl *D : Q
var dd D
dd.n = 10
testing.Println(asP(&dd).A(), asQ(&dd).B())
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > function asP parked (pending: *D:P)
> function asQ parked (pending: *D:Q)
> > > function asP resolved
function asQ resolved
> > > 10 11
> "

# --- Case 56: an impl waiting on a method, and the method converting its
# receiver to the impl's interface, resolve together. ---
run_repl "impl-and-method-resolve-together" \
"import \"pkg/builtins/testing\"
interface Sizer { Size() int }
type E struct { n int }
impl *E : Sizer
func (e *E) Size() int { var s *Sizer = e; _ = s; return e.n }
var ee E
ee.n = 3
var se *Sizer = &ee
testing.Println(se.Size())
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > impl *E : Sizer parked (pending: E.Size)
> method E.Size parked (pending: *E:Sizer)
impl *E : Sizer resolved
method E.Size resolved
> > > > 3
> "

# --- Case 57: an impl and a method that boxes its receiver into the
# impl's interface and dispatches through it resolve together: the impl's
# row is registered before the method is generated. ---
run_repl "impl-group-boxes-in-method" \
"import \"pkg/builtins/testing\"
interface I { M() int; N() int }
type K struct { n int }
func (k *K) N() int { return k.n }
impl *K : I
func (k *K) M() int { var i *I = k; return i.N() + 100 }
var k K
k.n = 5
testing.Println(k.M())
var j *I = &k
testing.Println(j.M())
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > impl *K : I parked (pending: K.M)
> method K.M parked (pending: *K:I)
impl *K : I resolved
method K.M resolved
> > > 105
> > 105
> "

# --- Case 58: an interface whose method returns an alias of a struct that
# points back at the interface: the three resolve together, the alias
# registered before the interface's method set. ---
run_repl "interface-alias-struct-group" \
"import \"pkg/builtins/testing\"
interface I { M() SV }
type SV = S
type S struct { i *I; a int; b int; c int }
type K struct { n int }
func (k *K) M() SV { var s S; s.a = k.n; s.b = 2; s.c = 3; return s }
impl *K : I
var k K
k.n = 12
var ii *I = &k
var r SV = ii.M()
testing.Println(r.a, r.b, r.c)
" \
"$BANNER
> package pkg/builtins/testing loaded
> interface I parked (pending: SV)
> type SV parked (pending: S)
> type S parked (pending: I)
interface I resolved
type SV resolved
type S resolved
> > > > > > > > 12 2 3
> "

# --- Case 59: an impl of an imported interface does not stand for an
# impl of the session's interface of the same name. ---
run_repl "impl-keys-by-package" \
"import \"pkg/builtins/testing\"
import \"pkg/builtins/lang\"
interface Stringer { String() @[]char }
type Q struct { n int }
func asMine(q *Q) *Stringer { return q }
impl *Q : lang.Stringer
func (q *Q) String() @[]char { return \"q\" }
impl *Q : Stringer
var q Q
testing.Println(asMine(&q).String())
" \
"$BANNER
> package pkg/builtins/testing loaded
> package pkg/builtins/lang loaded
> > > function asMine parked (pending: *Q:Stringer)
> impl *Q : lang.Stringer parked (pending: Q.String)
> impl *Q : lang.Stringer resolved
> function asMine resolved
> > q
> "

# --- Case 60: an impl of a parent interface does not replace a parked
# impl of a child interface; both resolve. ---
run_repl "impl-of-parent-keeps-child-impl" \
"import \"pkg/builtins/testing\"
interface A { M() int }
interface B : A { N() int }
type Crate struct { n int }
impl *Crate : B
func asB(b *Crate) *B { return b }
impl *Crate : A
func (b *Crate) M() int { return b.n }
func (b *Crate) N() int { return b.n + 1 }
var bb Crate
bb.n = 1
testing.Println(asB(&bb).N())
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > impl *Crate : B parked (pending: Crate.M, Crate.N)
> function asB parked (pending: *Crate:B)
> impl *Crate : A parked (pending: Crate.M)
> impl *Crate : A resolved
> impl *Crate : B resolved
function asB resolved
> > > 2
> "

# --- Case 61: a cast to an interface waits on an impl written through an
# alias of a pointer to the type; at the prompt the function and the impl
# report themselves unresolved; the method resolves both. ---
run_repl "cast-waits-on-alias-receiver-impl" \
"import \"pkg/builtins/testing\"
interface Sizer { Size() int }
type Crate struct { n int }
type PC = *Crate
impl PC : Sizer
func sz(c *Crate) int { return cast(*Sizer, c).Size() }
var cr Crate
cr.n = 7
testing.Println(sz(&cr))
_ = cast(*Sizer, &cr)
func (c *Crate) Size() int { return c.n * 2 }
testing.Println(sz(&cr))
var t *Sizer = &cr
testing.Println(t.Size())
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > impl PC : Sizer parked (pending: Crate.Size)
> function sz parked (pending: *Crate:Sizer)
> > > <repl>:1:17: function sz is unresolved (pending: *Crate:Sizer)
> <repl>:1:5: impl PC : Sizer is unresolved (pending: Crate.Size)
> impl PC : Sizer resolved
function sz resolved
> 14
> > 14
> "

# --- Case 62: an impl of a generic interface's instance parks on its
# method, and resolves together with a method converting its receiver to
# that instance. ---
run_repl "impl-of-generic-interface-instance-parks" \
"import \"pkg/builtins/testing\"
interface Getter[T any] { Get() T }
type Cell struct { v int }
impl *Cell : Getter[int]
func (c *Cell) Get() int { var g *Getter[int] = c; _ = g; return c.v + 1 }
var ce Cell
ce.v = 8
var g *Getter[int] = &ce
testing.Println(g.Get())
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > impl *Cell : Getter[int] parked (pending: Cell.Get)
> method Cell.Get parked (pending: *Cell:Getter[int])
impl *Cell : Getter[int] resolved
method Cell.Get resolved
> > > > 9
> "

# --- Case 63: an impl at the prompt on value receivers of a named scalar,
# a struct and a named bool: dispatch goes through the receiver thunk
# (the interface value holds the data by pointer). ---
run_repl "impl-scalar-value-receivers" \
"import \"pkg/builtins/testing\"
interface Sizer { Size() int }
type N int
func (n N) Size() int { return cast(int, n) + 1000 }
impl N : Sizer
var x N = 5
var s *Sizer = &x
testing.Println(s.Size())
type Pair struct { a int; b int }
func (p Pair) Size() int { return p.a * 10 + p.b }
impl Pair : Sizer
var pr Pair
pr.a = 3
pr.b = 4
var sp *Sizer = &pr
testing.Println(sp.Size())
type Flag bool
func (f Flag) Size() int { if f { return 1 }; return 0 }
impl Flag : Sizer
var fl Flag = true
var sf *Sizer = &fl
testing.Println(sf.Size())
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > > > 1005
> > > > > > > > 34
> > > > > > 1
> "

# --- Case 64: a value receiver with a managed field: dispatch through the
# thunk copies the value properly, so the field's refcount holds. ---
run_repl "impl-value-receiver-managed-fields" \
"import \"pkg/builtins/testing\"
import \"pkg/builtins/rt\"
type Inner struct { v int }
var inner @Inner = make(Inner)
var ptr *uint8 = bit_cast(*uint8, inner)
interface Sizer { Size() int }
type V struct { p @Inner }
func (v V) Size() int { return 3 }
impl V : Sizer
var v V
v.p = inner
testing.Println(rt.Refcount(ptr))
var s *Sizer = &v
testing.Println(s.Size(), rt.Refcount(ptr))
testing.Println(s.Size(), rt.Refcount(ptr))
" \
"$BANNER
> package pkg/builtins/testing loaded
> package pkg/builtins/rt loaded
> > > > > > > > > > 2
> > 3 2
> 3 2
> "

# --- Case 65: a method shadowed after its impl, before any value is boxed:
# the impl's vtable was built when the impl was declared, so it keeps the
# method it was declared with. ---
run_repl "shadow-before-first-box" \
"import \"pkg/builtins/testing\"
interface Sizer { Size() int }
type C struct { n int }
func (c *C) Size() int { return c.n }
impl *C : Sizer
func (c *C) Size(k int) int { return k * 1000 + 7 }
var c C
c.n = 4
var s *Sizer = &c
testing.Println(s.Size())
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > warning: C.Size shadowed (incompatible signature); existing callers retain old definition
> > > > 4
> "

# --- Case 66: an impl at the prompt of an interface alias whose target
# extends a parent, and of an imported interface: dispatch through the
# child, the parent, and the imported interface. ---
run_repl "impl-parent-alias-imported-interfaces" \
"import \"pkg/builtins/testing\"
import \"pkg/builtins/lang\"
interface Named { Name() int }
interface Full : Named { Extra() int }
interface FullA = Full
type Q struct { n int }
func (q *Q) Name() int { return q.n }
func (q *Q) Extra() int { return q.n + 1 }
func (q *Q) String() @[]char { return \"q\" }
impl *Q : FullA, lang.Stringer
var q Q
q.n = 7
var f *Full = &q
testing.Println(f.Name(), f.Extra())
var nm *Named = &q
testing.Println(nm.Name())
var st *lang.Stringer = &q
testing.Println(st.String())
" \
"$BANNER
> package pkg/builtins/testing loaded
> package pkg/builtins/lang loaded
> > > > > > > > > > > > 7 8
> > 7
> > q
> "

# --- Case 67: a named type over a struct, declared at the prompt and boxed
# into a user interface and into @any: dropping the box releases the
# struct's managed field (its slot-0 destructor is the struct's). ---
run_repl "named-struct-box-releases-fields" \
"import \"pkg/builtins/testing\"
import \"pkg/builtins/rt\"
interface Sizer { Size() int }
type Inner struct { v int }
type S struct { p @Inner }
type S2 S
func (s *S2) Size() int { return s.p.v }
impl *S2 : Sizer
var inr @Inner = make(Inner)
var before int = rt.Refcount(bit_cast(*uint8, inr))
func boxIt() { var b @S2 = make(S2); b.p = inr; var s @Sizer = b; _ = s; var a @any = b; _ = a }
boxIt()
testing.Println(rt.Refcount(bit_cast(*uint8, inr)) - before)
" \
"$BANNER
> package pkg/builtins/testing loaded
> package pkg/builtins/rt loaded
> > > > > > > > > > > 0
> "

# --- Case 68: a type and a function that use a forward-declared type before
# its struct definition: dropping a value through either releases the
# struct's managed field. ---
run_repl "forward-type-defined-as-struct" \
"import \"pkg/builtins/testing\"
import \"pkg/builtins/rt\"
type Inner struct { v int }
type S5
type MPP @@S5
func clearIt(pp @@S5) { var e @S5; *pp = e }
type S5 struct { p @Inner }
var inr @Inner = make(Inner)
var before int = rt.Refcount(bit_cast(*uint8, inr))
func dropM() { var s @S5 = make(S5); s.p = inr; var m MPP = make(@S5); *m = s }
dropM()
testing.Println(rt.Refcount(bit_cast(*uint8, inr)) - before)
func mk() @@S5 { var s @S5 = make(S5); s.p = inr; var pp @@S5 = make(@S5); *pp = s; return pp }
func run() { var pp @@S5 = mk(); clearIt(pp) }
run()
testing.Println(rt.Refcount(bit_cast(*uint8, inr)) - before)
" \
"$BANNER
> package pkg/builtins/testing loaded
> package pkg/builtins/rt loaded
> > > > > > > > > > 0
> > > > 0
> "

# --- Case 69: forward-declared types defined as a managed pointer, an array,
# a managed slice, a named type over a struct and a scalar: functions lowered
# before the definitions release what the values hold. ---
run_repl "forward-type-defined-as-other-types" \
"import \"pkg/builtins/testing\"
import \"pkg/builtins/rt\"
type Inner struct { v int }
type Wr struct { n int; p @Inner }
type FL
type FA
type FS
type FW
type FN
func clrL(pp @@FL) { var e @FL; *pp = e }
func clrA(pp @@FA) { var e @FA; *pp = e }
func clrS(pp @@FS) { var e @FS; *pp = e }
func clrW(pp @@FW) { var e @FW; *pp = e }
func clrN(pp @@FN) { var e @FN; *pp = e }
type FL @Inner
type FA [2]@Inner
type FS @[]@Inner
type FW Wr
type FN int
var inr @Inner = make(Inner)
var before int = rt.Refcount(bit_cast(*uint8, inr))
func mkL() @@FL { var c @FL = make(FL); *c = inr; var pp @@FL = make(@FL); *pp = c; return pp }
func mkA() @@FA { var c @FA = make(FA); (*c)[0] = inr; (*c)[1] = inr; var pp @@FA = make(@FA); *pp = c; return pp }
func mkS() @@FS { var c @FS = make(FS); var es @[]@Inner = make_slice(@Inner, 2); es[0] = inr; es[1] = inr; *c = es; var pp @@FS = make(@FS); *pp = c; return pp }
func mkW() @@FW { var c @FW = make(FW); c.p = inr; var pp @@FW = make(@FW); *pp = c; return pp }
func mkN() @@FN { var c @FN = make(FN); *c = 4; var pp @@FN = make(@FN); *pp = c; return pp }
func run() { clrL(mkL()); clrA(mkA()); clrS(mkS()); clrW(mkW()); var n @@FN = mkN(); testing.Println(cast(int, **n)); clrN(n) }
run()
testing.Println(rt.Refcount(bit_cast(*uint8, inr)) - before)
" \
"$BANNER
> package pkg/builtins/testing loaded
> package pkg/builtins/rt loaded
> > > > > > > > > > > > > > > > > > > > > > > > > > 4
> 0
> "

# --- Case 70: functions using forward-declared types run before the types
# are defined (dropping only nil values) and after: once defined, the same
# function releases what the value holds; a type never defined stays
# usable. ---
run_repl "forward-type-used-before-definition" \
"import \"pkg/builtins/testing\"
import \"pkg/builtins/rt\"
type Inner struct { v int }
type N
func clr(pp @@N) { var e @N; *pp = e }
func pre() int { var pp @@N = make(@N); clr(pp); return 1 }
testing.Println(pre())
type N struct { p @Inner }
var inr @Inner = make(Inner)
var before int = rt.Refcount(bit_cast(*uint8, inr))
func mk() @@N { var s @N = make(N); s.p = inr; var pp @@N = make(@N); *pp = s; return pp }
func run() { var pp @@N = mk(); clr(pp) }
run()
testing.Println(rt.Refcount(bit_cast(*uint8, inr)) - before)
testing.Println(pre())
type X
func clrX(pp @@X) { var e @X; *pp = e }
func t() int { var pp @@X = make(@X); clrX(pp); return 2 }
testing.Println(t())
" \
"$BANNER
> package pkg/builtins/testing loaded
> package pkg/builtins/rt loaded
> > > > > 1
> > > > > > > 0
> 1
> > > > 2
> "

# --- Case 71: an alias cannot define a forward-declared type, a named type
# over the struct can; forward-declared types defined as a func value and as a
# managed slice of themselves. ---
run_repl "forward-type-alias-rejected-func-value-or-itself" \
"import \"pkg/builtins/testing\"
type Inner struct { v int }
type F
type F = Inner
type F Inner
func g() int { var c @F = make(F); c.v = 3; return c.v }
testing.Println(g())
type FV
func clrF(pp @@FV) int { var e @FV; *pp = e; return 7 }
type FV @func(int) int
func dbl(x int) int { return x * 2 }
func mkc() @FV { var c @FV = make(FV); *c = dbl; return c }
func callIt(c @FV, x int) int { return (*c)(x) }
testing.Println(callIt(mkc(), 21))
func sl() int { var fs @[]FV = make_slice(FV, 1); fs[0] = dbl; return fs[0](5) }
testing.Println(sl())
func run() int { var pp @@FV = make(@FV); *pp = mkc(); return clrF(pp) }
testing.Println(run())
type Tr
type Tr @[]Tr
func f() int { var t Tr = make_slice(Tr, 2); return len(t) }
testing.Println(f())
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > <repl>:1:1: type F is forward-declared; its definition cannot be an alias
> > > 3
> > > > > > > 42
> > 10
> > 7
> > > > 2
> "

# --- Case 72: a forward-declared type defined over another one not defined
# yet releases what its values hold once that one is defined. ---
run_repl "forward-type-defined-over-undefined-forward-type" \
"import \"pkg/builtins/testing\"
import \"pkg/builtins/rt\"
type Inner struct { v int }
type G
type F
type F G
type G struct { p @Inner }
var inr @Inner = make(Inner)
var before int = rt.Refcount(bit_cast(*uint8, inr))
func run2() { var f @F = make(F); f.p = inr }
run2()
testing.Println(rt.Refcount(bit_cast(*uint8, inr)) - before)
func run3() { var g @G = make(G); g.p = inr }
run3()
testing.Println(rt.Refcount(bit_cast(*uint8, inr)) - before)
" \
"$BANNER
> package pkg/builtins/testing loaded
> package pkg/builtins/rt loaded
> > > > > > > > > > 0
> > > 0
> "

# --- Case 73: closures created at the prompt — in a variable initializer, a
# function body, a block, a raw func value and a method value — release
# what they capture when dropped (their closure structs' dtors exist). ---
run_repl "closure-captures-released-at-prompt" \
"import \"pkg/builtins/testing\"
import \"pkg/builtins/rt\"
type F @func() int
var bx @Box = make(Box)
var before int = rt.Refcount(bit_cast(*uint8, bx))
var g F = func() int { return bx.V + 1 }
testing.Println(g())
g = func() int { return 2 }
testing.Println(rt.Refcount(bit_cast(*uint8, bx)) - before)
func mk() F { var b @Box = bx; return func() int { return b.V + 3 } }
{ var h F = mk(); testing.Println(h()) }
testing.Println(rt.Refcount(bit_cast(*uint8, bx)) - before)
func raw() int { var b @Box = bx; var r *func() int = func() int { return b.V + 4 }; return r() }
testing.Println(raw())
testing.Println(rt.Refcount(bit_cast(*uint8, bx)) - before)
func (b @Box) Get() int { return b.V + 5 }
func mv() int { var b @Box = bx; var m *func() int = b.Get; return m() }
testing.Println(mv())
testing.Println(rt.Refcount(bit_cast(*uint8, bx)) - before)
" \
"$BANNER
> package pkg/builtins/testing loaded
> package pkg/builtins/rt loaded
> > > > > 1
> > 0
> > 3
> 0
> > 4
> 0
> > > 5
> 0
> "

# --- Case 74: a variable redeclared at the prompt — with its own type it is
# replaced (same storage: earlier functions see the new value; without an
# initializer it is reset, releasing what it held, a struct's or an array's
# managed fields and elements too), with another type it is shadowed (earlier
# functions keep the old variable), as it is when a constant or function takes
# its name; also when the redeclaration parks and resolves later.  A constant a
# variable takes the name of is shadowed, with a warning. ---
run_repl "variable-redeclared-replaced-or-shadowed" \
"import \"pkg/builtins/testing\"
import \"pkg/builtins/rt\"
var x int = 1
var x bool = true
testing.Println(x)
var q int = 1
var q int = 2
testing.Println(q)
var s @[]char = \"ab\"
var s int = 7
testing.Println(s)
var y bool = false
var y int = 9
testing.Println(y)
func useX() bool { return x }
testing.Println(useX())
var n int = 1
func getN() int { return n }
var n int = 5
testing.Println(getN())
var m int = 1
func getM() int { return m }
var m bool = true
testing.Println(getM(), m)
var z int = 5
var z int
testing.Println(z)
var inr @Box = make(Box)
var before int = rt.Refcount(bit_cast(*uint8, inr))
var h @Box = inr
testing.Println(rt.Refcount(bit_cast(*uint8, inr)) - before)
var h @Box = make(Box)
testing.Println(rt.Refcount(bit_cast(*uint8, inr)) - before)
var h @Box = inr
var h @Box
testing.Println(rt.Refcount(bit_cast(*uint8, inr)) - before, h == nil)
var h2 @Box = inr
var h2 int = 3
testing.Println(rt.Refcount(bit_cast(*uint8, inr)) - before, h2)
var p int = 1
var p bool = later()
func later() bool { return true }
testing.Println(p)
var r int = 1
var r int = val()
func val() int { return 9 }
testing.Println(r)
var q int = 1
func readQ() int { return q }
const q = 2
testing.Println(q, readQ())
var q [4]int = [4]int{5, 6, 7, 8}
testing.Println(q[0], q[3], readQ())
var u int = 1
func u() int { return 2 }
testing.Println(u())
var u @[]char = make_slice(char, 9)
testing.Println(len(u))
const (
	k1 = 1
	cx = 2
)
var cx @[]char = make_slice(char, 4)
testing.Println(len(cx))
type Pair struct { b @Box; n int }
var pv Pair = Pair{b: inr, n: 3}
var pa [2]@Box = [2]@Box{inr, inr}
testing.Println(rt.Refcount(bit_cast(*uint8, inr)) - before)
var pv Pair
var pa [2]@Box
testing.Println(rt.Refcount(bit_cast(*uint8, inr)) - before, pv.n, pv.b == nil, pa[1] == nil)
var ms @[]char = make_slice(char, 3)
var ms @[]char
testing.Println(len(ms))
" \
"$BANNER
> package pkg/builtins/testing loaded
> package pkg/builtins/rt loaded
> > warning: variable x shadowed (incompatible type); existing references retain the old variable
> true
> > > 2
> > warning: variable s shadowed (incompatible type); existing references retain the old variable
> 7
> > warning: variable y shadowed (incompatible type); existing references retain the old variable
> 9
> > true
> > > > 5
> > > warning: variable m shadowed (incompatible type); existing references retain the old variable
> 1 true
> > > 0
> > > > 1
> > 0
> > > 0 true
> > warning: variable h2 shadowed (incompatible type); existing references retain the old variable
> 1 3
> > variable p parked (pending: later)
> variable p resolved
warning: variable p shadowed (incompatible type); existing references retain the old variable
> true
> > variable r parked (pending: val)
> variable r resolved
> 9
> > > warning: variable q shadowed (redeclared as a constant); existing references retain the old variable
> 2 1
> warning: constant q shadowed; existing references retain the old constant
> 5 8 1
> > warning: variable u shadowed (redeclared as a function); existing references retain the old variable
> 2
> > 9
> ... ... ... > warning: constant cx shadowed; existing references retain the old constant
> 4
> > > > 4
> > > 1 0 true true
> > > 0
> "

# --- A group typed at the prompt that declares a name twice is rejected, as in a
# file, and binds nothing: its members are taken one at a time (a var group's as
# entries of their own), and the later would otherwise be taken for a
# redefinition of the earlier. ---
run_repl "group-name-declared-twice" \
"import \"pkg/builtins/testing\"
const ( X float64 = 1.5; Y float64 = X * 2.0; X float64 = 9.0 )
var ( b int = 1; b int = 2 )
const X int = 4
var b bool = true
testing.Println(X, b)
" \
"$BANNER
> package pkg/builtins/testing loaded
> <repl>:1:47: X redeclared in this block
> <repl>:1:18: b redeclared in this block
> > > 4 true
> "

# --- Case 75: generic struct types declared at the prompt are instantiated
# where used — the right size and fields, also over a type declared after,
# through an alias, in a global — and an instance's destructor and copy exist,
# also for an imported generic's instance.  A method of a generic type is
# emitted per instance, and a redefinition replaces the instances emitted
# before it. ---
run_repl "generic-struct-types-at-prompt" \
"import \"pkg/builtins/testing\"
import \"pkg/builtins/rt\"
import \"pkg/std/containers/vec\"
type G[T any] struct { v T; w Missing }
type Missing struct { a int; b int }
testing.Println(sizeof(G[int]))
var g G[int]
g.w.b = 7
testing.Println(g.w.b)
type Cur[T any] struct { v T }
type CI = Cur[int]
var cc CI
cc.v = 4
cc.v++
testing.Println(cc.v)
func (c *Cur[T]) Get() T { return c.v }
func old() int { return cc.Get() }
testing.Println(old())
func (c *Cur[T]) Get() T { var z T; return z }
testing.Println(old())
type GB[T any] struct { v T; p @Box }
var bx @Box = make(Box)
var before int = rt.Refcount(bit_cast(*uint8, bx))
func useGB() int { var x GB[int]; x.p = bx; return x.p.V }
func useP() int { var x @GB[int] = make(GB[int]); x.p = bx; return x.v }
testing.Println(useGB(), useP())
var gp @GB[bool] = make(GB[bool])
gp.p = bx
testing.Println(rt.Refcount(bit_cast(*uint8, bx)) - before)
gp = nil
func useV() int { var v @vec.Vec[@Box] = vec.New[@Box](); v.Push(bx); v.Push(bx); return v.Len() }
testing.Println(useV())
testing.Println(rt.Refcount(bit_cast(*uint8, bx)) - before)
func copyV() int { var p @vec.Vec[@Box] = vec.New[@Box](); p.Push(bx); var c vec.Vec[@Box] = *p; return rt.Refcount(bit_cast(*uint8, bx)) - before }
testing.Println(copyV(), rt.Refcount(bit_cast(*uint8, bx)) - before)
" \
"$BANNER
> package pkg/builtins/testing loaded
> package pkg/builtins/rt loaded
> package pkg/std/containers/vec loaded
> type G parked (pending: Missing)
> type G resolved
> 24
> > > 7
> > > > > > 5
> > > 5
> > 0
> > > > > > 0 0
> > > 1
> > > 2
> 0
> > 1 0
> "

# --- Case 76: generic functions declared at the prompt are instantiated where
# used, also over a generic type declared at the prompt; a redefinition
# replaces the instances emitted before it (its type parameters renamed or
# not), or shadows them when its signature differs — as rebinding the name to
# a non-generic function does, so a later generic function emits its own. ---
run_repl "generic-funcs-at-prompt" \
"import \"pkg/builtins/testing\"
func id[T any](x T) T { return x }
testing.Println(id[int](3), id[bool](true))
type Cur[T any] struct { v T }
func gen[T any](x T) T { var c Cur[T]; c.v = x; return c.v }
func old() int { return id[int](5) + cast(int, gen[uint8](9)) }
testing.Println(old())
func id[U any](y U) U { var z U; return z }
testing.Println(old())
func id[T any](x T, k int) int { return k }
testing.Println(old(), id[int](4, 8))
func id(x int) int { return x + 100 }
func id[T any](x T, k int) int { return k * 2 }
testing.Println(old(), id[int](4, 8))
" \
"$BANNER
> package pkg/builtins/testing loaded
> > 3 true
> > > > 14
> > 9
> warning: id shadowed (incompatible signature); existing callers retain old definition
> 9 8
> warning: id shadowed (incompatible signature); existing callers retain old definition
> warning: id shadowed (incompatible signature); existing callers retain old definition
> 9 16
> "

# --- Case 77: the builtin packages the driver injects run as their native
# instances, not lowered: reflect.TypeOf called through a func value runs
# natively (a lowered copy read a VM vtable index as a pointer and crashed the
# session), and lang's descriptor is the native one, with its satisfaction
# entries. ---
run_repl "injected-builtins-native" \
"import \"pkg/builtins/testing\"
import \"pkg/builtins/reflect\"
import \"pkg/builtins/lang\"
var n int = 3
var ti *reflect.TypeInfo = reflect.TypeOf(&n)
var f *func(*any) *reflect.TypeInfo = reflect.TypeOf
testing.Println(ti == f(&n))
testing.Println(len(lang.__Package().SatEntries) > 0)
" \
"$BANNER
> package pkg/builtins/testing loaded
> package pkg/builtins/reflect loaded
> package pkg/builtins/lang loaded
> > > > true
> true
> "

# --- A parked declaration's retry checks its syntax afresh: y's first attempt
# reads `v.Inc()` with v a T value (an implicit `&v` for the *T method); by the
# retry v is a *T, and the call takes v itself.  An `&v` left from the first
# attempt passed a **T, and the VM found no method `main..Inc`. ---
run_repl "retry-reads-syntax-afresh" \
"import \"pkg/builtins/testing\"
type T struct { n int }
func (t *T) Inc() int { t.n = t.n + 1; return t.n }
func add(a int, b int) int { return a + b }
var v T
var y int = add(v.Inc(), u)
var w T = T{n: 40}
var v *T = &w
var u int = 1
testing.Println(y)
testing.Println(w.n)
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > variable y parked (pending: u)
> > warning: variable v shadowed (incompatible type); existing references retain the old variable; parked declarations will see the new one: variable y
> variable y resolved
> 42
> 41
> "

# --- Functions that resolve together are all declared before any is generated,
# so a member's call to one generated after it takes the callee's signature: f's
# string literal is converted to g's raw-slice parameter (lowered without g's
# signature, the call passes the literal unconverted and len(s) reads 0). ---
run_repl "group-call-takes-later-member-signature" \
"import \"pkg/builtins/testing\"
func f(n int) int { if n == 0 { return 0 }; return g(\"hello\", n - 1) }
func g(s *[]readonly char, n int) int { if n == 0 { return len(s) }; return f(n - 1) }
testing.Println(f(1))
" \
"$BANNER
> package pkg/builtins/testing loaded
> function f parked (pending: g)
> function g parked (pending: f)
function f resolved
function g resolved
> 5
> "

# --- So too f's *Thing is boxed into g's interface parameter (lowered without
# g's signature, the call passes the bare pointer, and the call through it aborts
# with \"call of nil interface value\"). ---
run_repl "group-call-boxes-into-later-member-interface" \
"import \"pkg/builtins/testing\"
interface Greeter { greet() int }
type Thing struct { x int }
func (t *Thing) greet() int { return t.x }
impl *Thing : Greeter
var th Thing
func f(n int) int { if n == 0 { return 0 }; th.x = 7; return g(&th, n - 1) }
func g(gr *Greeter, n int) int { if n == 0 { return gr.greet() }; return f(n - 1) }
testing.Println(f(1))
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > > function f parked (pending: g)
> function g parked (pending: f)
function f resolved
function g resolved
> 7
> "

# --- And f instantiates g, a generic function of its group declared after it
# (generated before g is stashed, f's call names no instance, and the VM aborts
# with \"extern not found\"). ---
run_repl "group-call-instantiates-later-generic-member" \
"import \"pkg/builtins/testing\"
func f(n int) int { if n == 0 { return 0 }; return g[int](n - 1, 7) }
func g[T any](n int, x T) T { if n == 0 { return x }; var _ int = f(n - 1); return x }
testing.Println(f(1))
" \
"$BANNER
> package pkg/builtins/testing loaded
> function f parked (pending: g)
> function g parked (pending: f)
function f resolved
function g resolved
> 7
> "

# --- So is a generic type's method: f's call instantiates it (generated before
# the method is stashed, the call names no instance, and the VM aborts with
# \"extern not found\"). ---
run_repl "group-call-instantiates-later-generic-method" \
"import \"pkg/builtins/testing\"
type Cell[T any] struct { v T }
func f(n int) int { var b Cell[int]; b.v = 3; if n == 0 { return 0 }; return b.get(\"hello\", n - 1) }
func (b *Cell[T]) get(s *[]readonly char, n int) T { if n == 0 { testing.Println(len(s)); return b.v }; var _ int = f(n - 1); return b.v }
testing.Println(f(1))
" \
"$BANNER
> package pkg/builtins/testing loaded
> > function f parked (pending: Cell.get)
> method Cell.get parked (pending: f)
function f resolved
method Cell.get resolved
> 5
3
> "

# --- A redefinition, generated before the group's new functions, calls one of
# them with its signature (lowered without it, f passes p's string literal
# unconverted and len(s) reads 0). ---
run_repl "group-redefinition-calls-later-new-member" \
"import \"pkg/builtins/testing\"
func p(s *[]readonly char, n int) int { if n == 0 { return f() }; return q(n) + len(s) }
func f() int { return 1 }
func f() int { return p(\"abc\", 1) + 10 }
func q(n int) int { return 100 + n }
testing.Println(f())
testing.Println(p(\"\", 0))
" \
"$BANNER
> package pkg/builtins/testing loaded
> function p parked (pending: f, q)
> > function f parked (pending: p)
> function p resolved
function f resolved
> 114
> 114
> "

# --- A redefined generic function is stashed before any body is generated, so
# the redefinition of f, generated first, instantiates the new g (generated
# before g is stashed, f's g[int8] is instantiated from the old g, which has no
# checked copy for it, and IR-gen panics). ---
run_repl "group-redefinition-instantiates-later-redefined-generic" \
"import \"pkg/builtins/testing\"
func P(n int) int { if n == 0 { return 1 }; var _ int = g[int](n); return f() + q(n) }
func g[T any](x T) T { return x }
testing.Println(g[int](5))
func f() int { return 0 }
func f() int { return cast(int, g[int8](2)) + g[int](10) + P(0) }
func g[T any](x T) T { var _ int = P(0); testing.Println(\"new g\"); return x }
func q(n int) int { return 100 + n }
testing.Println(f())
testing.Println(g[int](4))
testing.Println(P(1))
" \
"$BANNER
> package pkg/builtins/testing loaded
> function P parked (pending: g, f, q)
> > 5
> > function f parked (pending: P)
> function g parked (pending: P)
> function P resolved
function f resolved
function g resolved
> new g
new g
13
> new g
4
> new g
new g
new g
114
> "

# --- Two redefinitions in one group, the later one shadowing (another
# signature): the new h is lowered before the earlier f, so f calls it, while
# useh, lowered before the group, keeps the old h (lowered in the order
# generated, f binds to the old h and reads its 1000 as an int8: -23). ---
run_repl "group-earlier-redefinition-calls-later-shadowing-one" \
"import \"pkg/builtins/testing\"
func P(n int) int { if n == 0 { return 1 }; return f() + cast(int, h()) + q(n) }
func h() int { return 1000 }
func useh() int { return h() }
func f() bool { return false }
func f() int { return cast(int, h()) + P(0) }
func h() int8 { var _ int = P(0); return 2 }
func q(n int) int { return 100 + n }
testing.Println(f())
testing.Println(useh())
testing.Println(P(1))
" \
"$BANNER
> package pkg/builtins/testing loaded
> function P parked (pending: f, h, q)
> > > > function f parked (pending: P)
> function h parked (pending: P)
> function P resolved
function f resolved
function h resolved
warning: f shadowed (incompatible signature); existing callers retain old definition
warning: h shadowed (incompatible signature); existing callers retain old definition
> 3
> 1000
> 106
> "

# --- A generic type's method redefined in a group with another signature: the
# instance emitted before it (Cell[int].get, for use) is forgotten when the group
# is declared, so f, generated before it, emits the new instance and calls it with
# its float64 result, while use keeps the old one (with the instance still
# emitted, f calls it with the old int result). ---
run_repl "group-earlier-redefinition-calls-shadowing-generic-method" \
"import \"pkg/builtins/testing\"
type Cell[T any] struct { v T }
func P(n int) int { if n == 0 { return 1 }; var b Cell[int]; return f() + q(n) + cast(int, b.get()) }
func (b *Cell[T]) get() int { return 1000 }
func use() int { var b Cell[int]; return b.get() }
testing.Println(use())
func f() bool { return false }
func f() int { var b Cell[int]; return cast(int, b.get()) + P(0) }
func (b *Cell[T]) get() float64 { var _ int = P(0); return 2.5 }
func q(n int) int { return 100 + n }
testing.Println(f())
testing.Println(use())
testing.Println(P(1))
" \
"$BANNER
> package pkg/builtins/testing loaded
> > function P parked (pending: f, q, Cell.get)
> > > 1000
> > function f parked (pending: P)
> method Cell.get parked (pending: P)
> function P resolved
function f resolved
method Cell.get resolved
warning: f shadowed (incompatible signature); existing callers retain old definition
warning: Cell.get shadowed (incompatible signature); existing callers retain old definition
> 3
> 1000
> 106
> "

# --- A value-receiver method redefined in a group with another signature: its
# new body and interface-dispatch thunk are lowered before the earlier f, so f
# calls the new method; a vtable built before keeps the old thunk, and one built
# after uses the new one (lowered in the order generated, f reads the old 1000
# as an int8: -23). ---
run_repl "group-earlier-redefinition-calls-shadowing-value-method" \
"import \"pkg/builtins/testing\"
interface Sz { Size() int }
type Vq struct { n int }
func P(n int) int { if n == 0 { return 1 }; var v Vq; return f() + q(n) + cast(int, v.Size()) }
func (v Vq) Size() int { return 1000 }
impl Vq : Sz
func useold() int { var v Vq; return v.Size() }
var vv Vq
var s0 *Sz = &vv
func viaif() int { return s0.Size() }
testing.Println(useold(), viaif())
func f() bool { return false }
func f() int { var v Vq; var x int8 = v.Size(); return cast(int, x) + P(0) }
func (v Vq) Size() int8 { var _ int = P(0); return 2 }
func q(n int) int { return 100 + n }
testing.Println(f())
testing.Println(useold(), viaif())
testing.Println(P(1))
interface Sz8 { Size() int8 }
impl Vq : Sz8
var s8 *Sz8 = &vv
testing.Println(s8.Size())
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > function P parked (pending: f, q, Vq.Size)
> > > > > > > 1000 1000
> > function f parked (pending: P)
> method Vq.Size parked (pending: P)
> function P resolved
function f resolved
method Vq.Size resolved
warning: f shadowed (incompatible signature); existing callers retain old definition
warning: Vq.Size shadowed (incompatible signature); existing callers retain old definition
> 3
> 1000 1000
> 106
> > > > 2
> "

# --- Several redefinitions in one group shadow (another signature) and call one
# another, a generic function among them: each calls the others' new definitions,
# while olds, lowered before the group, keeps the old ones (lowered in the order
# generated, g calls the old h and reads its 2000 as an int8: -38). ---
run_repl "group-shadowing-redefinitions-call-each-other" \
"import \"pkg/builtins/testing\"
func P(n int) int { if n == 0 { return 1 }; return cast(int, g(0)) + cast(int, h(0)) + q(n) + cast(int, gf[int](0)) }
func g(k int) int { return 1000 }
func h(k int) int { return 2000 }
func gf[T any](x T) int { return 3000 }
func olds() int { return g(0) + h(0) + gf[int](0) }
testing.Println(olds())
func g(k int) int8 { var _ int = P(0); if k > 0 { return 1 }; return cast(int8, h(1)) + 10 }
func h(k int) int16 { var _ int = P(0); if k > 0 { return 2 }; return cast(int16, g(1)) + cast(int16, gf[bool](true)) + 20 }
func gf[T any](x T) int8 { var _ int = P(0); return 30 }
func q(n int) int { return 100 + n }
testing.Println(g(0), h(0), gf[int](0), olds(), P(1))
" \
"$BANNER
> package pkg/builtins/testing loaded
> function P parked (pending: g, h, q, gf)
> > > > > 6000
> function g parked (pending: P)
> function h parked (pending: P, g)
> function gf parked (pending: P)
> function P resolved
function g resolved
function h resolved
function gf resolved
warning: g shadowed (incompatible signature); existing callers retain old definition
warning: h shadowed (incompatible signature); existing callers retain old definition
warning: gf shadowed (incompatible signature); existing callers retain old definition
> 12 51 30 6000 194
> "

# --- A method of a generic type whose underlying type is not a struct,
# redefined: with the same signature the redefinition replaces the instances
# emitted before it (ps and pb run the new Second), with another one it shadows
# them (ps keeps the replaced Second, ps2 runs the new one), as for a struct
# type. ---
run_repl "generic-non-struct-method-redefined" \
"import \"pkg/builtins/testing\"
type Pair[T any] [2]T
func (p Pair[T]) Second() T { return p[1] }
func ps() int { var p Pair[int]; p[0] = 3; p[1] = 4; return p.Second() }
func pb() bool { var p Pair[bool]; p[0] = true; return p.Second() }
testing.Println(ps(), pb())
func (p Pair[T]) Second() T { return p[0] }
testing.Println(ps(), pb())
func (p Pair[T]) Second(k int) int { return k + 10 }
func ps2() int { var p Pair[int]; return p.Second(5) }
testing.Println(ps2(), ps())
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > 4 false
> > 3 true
> warning: Pair.Second shadowed (incompatible signature); existing callers retain old definition
> > 15 3
> "

# --- A method value taken after its method is redefined with another signature
# calls the new method, with its arguments; one taken before keeps calling the
# old method (mvold). ---
run_repl "method-value-after-shadow" \
"import \"pkg/builtins/testing\"
type Mv struct { n int }
func (v *Mv) Size() int { return 1000 }
var mv Mv
func mvold() int { var m *func() int = mv.Size; return m() }
testing.Println(mvold())
func (v *Mv) Size() int8 { return 5 }
func mvnew() int8 { var m *func() int8 = mv.Size; return m() }
testing.Println(mvnew(), mv.Size())
func (v *Mv) Size(k int) int { return k }
func mvk() int { var m *func(int) int = mv.Size; return m(42) }
testing.Println(mvk(), mv.Size(42), mvold())
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > 1000
> warning: Mv.Size shadowed (incompatible signature); existing callers retain old definition
> > 5 5
> warning: Mv.Size shadowed (incompatible signature); existing callers retain old definition
> > 42 42 1000
> "

# --- A method value an earlier member of a resolved group takes of a method a
# later member redefines with another signature calls the new method (P, parked
# on Mv.Size, groups them); mvold, lowered before, keeps the old one (with the old
# wrapper reused, f reads the old 1000 as an int8: -23). ---
run_repl "group-method-value-of-shadowing-method" \
"import \"pkg/builtins/testing\"
type Mv struct { n int }
func P(n int) int { if n == 0 { return 1 }; var v Mv; return f() + q(n) + cast(int, v.Size()) }
func (v *Mv) Size() int { return 1000 }
var mv Mv
func mvold() int { var m *func() int = mv.Size; return m() }
testing.Println(mvold())
func f() bool { return false }
func f() int { var m = mv.Size; return cast(int, m()) + P(0) }
func (v *Mv) Size() int8 { var _ int = P(0); return 5 }
func q(n int) int { return 100 + n }
testing.Println(f())
testing.Println(mvold())
testing.Println(P(1))
" \
"$BANNER
> package pkg/builtins/testing loaded
> > function P parked (pending: f, q, Mv.Size)
> > > > 1000
> > function f parked (pending: P)
> method Mv.Size parked (pending: P)
> function P resolved
function f resolved
method Mv.Size resolved
warning: f shadowed (incompatible signature); existing callers retain old definition
warning: Mv.Size shadowed (incompatible signature); existing callers retain old definition
> 6
> 1000
> 112
> "

# --- A redefinition with another signature, parked, is checked in the group of
# the parked declarations that use its name, however they parked: f, which uses
# h but parked only on P, sees the new h (its int8 use of h checks), while
# useh, lowered before, keeps the old one. ---
run_repl "group-shadowing-redefinition-seen-by-parked-user" \
"import \"pkg/builtins/testing\"
func P(n int) int { if n == 0 { return 1 }; return f() + q(n) }
func h() int { return 1000 }
func useh() int { return h() }
func f() bool { return false }
func f() int { var x int8 = h(); return cast(int, x) + P(0) }
func h() int8 { var _ int = P(0); return 5 }
func q(n int) int { return 100 + n }
testing.Println(f(), useh(), P(1))
" \
"$BANNER
> package pkg/builtins/testing loaded
> function P parked (pending: f, q)
> > > > function f parked (pending: P)
> function h parked (pending: P)
> function P resolved
function f resolved
function h resolved
warning: f shadowed (incompatible signature); existing callers retain old definition
warning: h shadowed (incompatible signature); existing callers retain old definition
> 6 1000 107
> "

# --- So is a method's: f, which calls mv.Size but parked only on P, calls the
# new method. ---
run_repl "group-shadowing-method-seen-by-parked-user" \
"import \"pkg/builtins/testing\"
type Mv struct { n int }
func P(n int) int { if n == 0 { return 1 }; return f() + q(n) }
func (v *Mv) Size() int { return 1000 }
var mv Mv
func f() bool { return false }
func f() int { return cast(int, mv.Size()) + P(0) }
func (v *Mv) Size() int8 { var _ int = P(0); return 5 }
func q(n int) int { return 100 + n }
testing.Println(f())
" \
"$BANNER
> package pkg/builtins/testing loaded
> > function P parked (pending: f, q)
> > > > function f parked (pending: P)
> method Mv.Size parked (pending: P)
> function P resolved
function f resolved
method Mv.Size resolved
warning: f shadowed (incompatible signature); existing callers retain old definition
warning: Mv.Size shadowed (incompatible signature); existing callers retain old definition
> 6
> "

# --- And a generic type's method's: f calls the new Cell[int].get, with its
# float64 result, while use keeps the old instance. ---
run_repl "group-shadowing-generic-method-seen-by-parked-user" \
"import \"pkg/builtins/testing\"
type Cell[T any] struct { v T }
func P(n int) int { if n == 0 { return 1 }; return f() + q(n) }
func (b *Cell[T]) get() int { return 1000 }
func use() int { var b Cell[int]; return b.get() }
testing.Println(use())
func f() bool { return false }
func f() int { var b Cell[int]; return cast(int, b.get()) + P(0) }
func (b *Cell[T]) get() float64 { var _ int = P(0); return 2.5 }
func q(n int) int { return 100 + n }
testing.Println(f(), use())
" \
"$BANNER
> package pkg/builtins/testing loaded
> > function P parked (pending: f, q)
> > > 1000
> > function f parked (pending: P)
> method Cell.get parked (pending: P)
> function P resolved
function f resolved
method Cell.get resolved
warning: f shadowed (incompatible signature); existing callers retain old definition
warning: Cell.get shadowed (incompatible signature); existing callers retain old definition
> 3 1000
> "

# --- A generic instance a parked group names first is checked with the group,
# but its body reads the names the generic was declared against: gf[bool] calls
# the h gf was declared with, so the group does not wait for h's parked
# redefinition, which resolves after it. ---
run_repl "group-instance-body-keeps-declared-names" \
"import \"pkg/builtins/testing\"
func h() int { return 1000 }
func gf[T any](x T) int { return cast(int, h()) }
func P(n int) int { if n == 0 { return 1 }; return f() + q(n) }
func f() bool { return false }
func f() int { return gf[bool](true) + P(0) }
func h() int8 { var _ int = P(0); return 5 }
func q(n int) int { return 100 + n }
testing.Println(f())
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > function P parked (pending: f, q)
> > function f parked (pending: P)
> function h parked (pending: P)
> function P resolved
function f resolved
warning: f shadowed (incompatible signature); existing callers retain old definition
function h resolved
warning: h shadowed (incompatible signature); existing callers retain old definition
> 1001
> "

# --- A declaration typed at the prompt that uses a name a parked declaration
# redefines with another signature parks on it, though it misses nothing, and
# calls the new h once that resolves, as f2, parked on P too, does. ---
run_repl "prompt-declaration-waits-for-parked-redefinition" \
"import \"pkg/builtins/testing\"
func h() int { return 1000 }
func h() int8 { return cast(int8, 3 + Q(0)) }
func f() int { return cast(int, h()) }
func f2() int { return cast(int, h()) + P(0) }
func P(n int) int { return 0 }
func Q(n int) int { return 0 }
testing.Println(f(), f2(), h())
" \
"$BANNER
> package pkg/builtins/testing loaded
> > function h parked (pending: Q)
> function f parked (pending: h)
> function f2 parked (pending: P, h)
> > function h resolved
warning: h shadowed (incompatible signature); existing callers retain old definition; parked declarations will see the new one: function f, function f2
function f resolved
function f2 resolved
> 3 3 3
> "

# --- A parked redefinition of the same signature is not waited for: it replaces
# the old definition, so A, resolved before it, calls the new h through its
# function value once it resolves. ---
run_repl "replacing-redefinition-not-waited-for" \
"import \"pkg/builtins/testing\"
func h() int { return 1000 }
var fp *func() int = h
func A() int { var g *func() int = h; return g() + P(0) }
func h() int { return 5 + Q(0) }
func P(n int) int { return 0 }
A()
func Q(n int) int { return 0 }
testing.Println(A())
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > function A parked (pending: P)
> function h parked (pending: Q)
> function A resolved
> > function h resolved
> 5
> "

# --- A parked declaration whose missing names are declared waits for a parked
# redefinition of a name it uses — here found only once mk is declared — and
# says so; it resolves after the redefinition, against it. ---
run_repl "parked-user-waits-for-parked-redefinition" \
"import \"pkg/builtins/testing\"
type Mv struct { n int }
func (v Mv) Size() int { return 1000 }
func f() int8 { return mk().Size() }
func (v Mv) Size() int8 { return cast(int8, z) }
func mk() Mv { var v Mv; return v }
f()
var z int = 7
testing.Println(f(), mk().Size())
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > function f parked (pending: mk)
> method Mv.Size parked (pending: z)
> > <repl>:1:1: function f is unresolved (pending: Mv.Size)
> method Mv.Size resolved
warning: Mv.Size shadowed (incompatible signature); existing callers retain old definition; parked declarations will see the new one: function f
function f resolved
> 7 7
> "

# --- Method values of value-receiver methods, taken from a value, a raw pointer
# and a managed pointer, and of a method of a named non-struct type, after the
# method is redefined with another signature, call the new method; those taken
# before keep the old one. ---
run_repl "method-value-after-shadow-receiver-kinds" \
"import \"pkg/builtins/testing\"
type Va struct { n int }
func (v Va) Get() int { return v.n + 1000 }
var va Va
va.n = 7
var pva *Va = &va
var mva @Va = make(Va)
mva.n = 9
func g1() int { var m *func() int = va.Get; return m() }
func g2() int { var m *func() int = pva.Get; return m() }
func g3() int { var m *func() int = mva.Get; return m() }
testing.Println(g1(), g2(), g3())
func (v Va) Get() int8 { return cast(int8, v.n) }
func h1() int8 { var m *func() int8 = va.Get; return m() }
func h2() int8 { var m *func() int8 = pva.Get; return m() }
func h3() int8 { var m *func() int8 = mva.Get; return m() }
testing.Println(h1(), h2(), h3(), g1(), g2(), g3())
type Ni int
func (n Ni) Dbl() int { return cast(int, n) * 1000 }
var ni Ni = 3
func n1() int { var m *func() int = ni.Dbl; return m() }
testing.Println(n1())
func (n Ni) Dbl() int8 { return cast(int8, n) * 2 }
func n2() int8 { var m *func() int8 = ni.Dbl; return m() }
testing.Println(n2(), n1())
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > > > > > > > 1007 1007 1009
> warning: Va.Get shadowed (incompatible signature); existing callers retain old definition
> > > > 7 7 9 1007 1007 1009
> > > > > 3000
> warning: Ni.Dbl shadowed (incompatible signature); existing callers retain old definition
> > 6 3000
> "

# --- So do method values of a generic non-struct type's method, of each of its
# instances, and one a prompt variable's initializer takes. ---
run_repl "method-value-after-shadow-generic-non-struct-and-var-init" \
"import \"pkg/builtins/testing\"
type Pr[T any] [2]T
func (p Pr[T]) Sec() int { return 1000 }
var pi Pr[int]
var pb Pr[bool]
func q1() int { var m *func() int = pi.Sec; return m() }
func q2() int { var m *func() int = pb.Sec; return m() }
testing.Println(q1(), q2())
func (p Pr[T]) Sec() int8 { return 5 }
func q3() int8 { var m *func() int8 = pi.Sec; return m() }
func q4() int8 { var m *func() int8 = pb.Sec; return m() }
testing.Println(q3(), q4(), q1(), q2())
type Mv struct { n int }
func (v *Mv) Size() int { return 1000 }
var mv Mv
var gm *func() int = mv.Size
testing.Println(gm())
func (v *Mv) Size(k int) int { return k }
var gk *func(int) int = mv.Size
testing.Println(gk(42), gm())
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > > > > 1000 1000
> warning: Pr.Sec shadowed (incompatible signature); existing callers retain old definition
> > > 5 5 1000 1000
> > > > > 1000
> warning: Mv.Size shadowed (incompatible signature); existing callers retain old definition
> > 42 1000
> "

# --- Type arguments after a name that is not generic -- a type, a variable, a generic
# function, an interface, a package's member -- are an error, not a declaration waiting
# on the name; a member the package lacks is undefined.  A declaration naming the type
# with type arguments, typed after a parked generic redefinition of it, waits for that. ---
run_repl "type-arguments-after-a-name-not-generic" \
"import \"pkg/builtins/testing\"
import \"pkg/std/strings\"
type Bq struct { v int }
var bq Bq[int]
var vq int = 1
var wq vq[int]
func gq[T any](x T) T { return x }
var yq gq[int]
interface Jq { M() int }
var pq *Jq[int]
var sq strings.Builder[int]
var nq strings.Nope[int]
type Bq[T any] struct { v T; a [Nq]int }
var bq Bq[int]
const Nq int = 2
bq.v = 3
testing.Println(bq.v, len(bq.a))
" \
"$BANNER
> package pkg/builtins/testing loaded
> package pkg/std/strings loaded
> > <repl>:1:8: Bq is not a generic type
> > <repl>:1:8: vq is not a generic type
> > <repl>:1:8: gq is not a generic type
> > <repl>:1:9: Jq is not a generic type
> <repl>:1:8: strings.Builder is not a generic type
> <repl>:1:8: undefined: Nope
> type Bq parked (pending: Nq)
> variable bq parked (pending: Bq)
> type Bq resolved
warning: type Bq shadowed (incompatible definition); existing values and code keep the old type; parked declarations will see the new one: variable bq
variable bq resolved
> > 3 2
> "

# --- A type qualified by a name bound to something other than a package is an error, not a
# declaration parked on a name already bound, and the name is one it uses: f, parked on g,
# is named when an import binds Crate, and resolves with it.  One qualified by a name nothing
# binds waits for it, and resolves once an import binds it. ---
run_repl "qualifier-not-a-package" \
"import \"pkg/builtins/testing\"
type Crate struct { v int }
var y Crate.Q
var x Crate.Q[int]
func f() int { var b Crate.Builder; return b.Len() + g() }
var z nosuch.Builder
import nosuch \"pkg/std/strings\"
import Crate \"pkg/std/strings\"
func g() int { return 5 }
testing.Println(f(), z.Len())
" \
"$BANNER
> package pkg/builtins/testing loaded
> > <repl>:1:7: Crate is not a package
> <repl>:1:7: Crate is not a package
> function f parked (pending: g)
> variable z parked (pending: nosuch)
> package pkg/std/strings loaded
variable z resolved
> package pkg/std/strings loaded
warning: type Crate shadowed (redeclared as an import); existing values and code keep the old type; parked declarations will see the new one: function f
> function f resolved
> 5 0
> "

# --- Type arguments after a parameter or a type parameter named like a session generic
# are an error: the head names the parameter, as in a file, and the declaration does not
# wait on the name.  The generic stays, for code outside the parameter's scope. ---
run_repl "type-arguments-after-a-parameter" \
"import \"pkg/builtins/testing\"
type Bl[T any] struct { a T }
func fl(Bl int) int { var y Bl[int]; y.a = 2; return y.a + Bl }
func gl[Bl any](x Bl) int { var y Bl[int]; _ = y; return 1 }
var yl Bl[int]
yl.a = 4
testing.Println(yl.a)
" \
"$BANNER
> package pkg/builtins/testing loaded
> > <repl>:1:29: Bl is not a generic type
> <repl>:1:35: Bl is not a generic type
> > > 4
> "

# --- Impls of one interface in two receiver shapes both stay parked.  One that can
# never check -- `impl Bin`, Size having a pointer receiver -- holds the others no
# longer: the group the method's conversion makes, waiting on either impl, is checked
# again without it, and the rest resolve.  It stays parked, failing, until `:drop` drops
# it.  A name nothing parked goes by and an unknown command are errors, and a command
# takes its line, its brackets balanced or not. ---
run_repl "drop-parked-impl" \
"import \"pkg/builtins/testing\"
interface Sizer { Size() int }
type Bin struct { n int }
var bb Bin = Bin{n: 5}
impl Bin : Sizer
impl *Bin : Sizer
func (b *Bin) Size() int { var p *Sizer = b; _ = p; return b.n }
var s *Sizer = &bb
:drop impl Bin : Sizer
testing.Println(s.Size())
:drop s
:drop s(
:frob
" \
"$BANNER
> package pkg/builtins/testing loaded
> > > > impl Bin : Sizer parked (pending: Bin.Size)
> impl *Bin : Sizer parked (pending: Bin.Size)
> method Bin.Size parked (pending: *Bin:Sizer)
impl *Bin : Sizer resolved
method Bin.Size resolved
impl Bin : Sizer still parked (it does not check)
<repl>:1:1: type Bin does not implement Sizer (method \`Size\` has a pointer receiver, which an impl on a value receiver cannot use)
> > impl Bin : Sizer dropped
> 5
> no parked declaration is named s
> no parked declaration is named s(
> unknown command \":frob\"
> "

# --- A line that leaves a block comment open goes on in the next: code, and a command
# whose line the comment begins on. ---
run_repl "open-block-comment" \
"import \"pkg/builtins/testing\"
var x int = 1 /* a
b */
testing.Println(x)
:drop x /* a
b */
" \
"$BANNER
> package pkg/builtins/testing loaded
> ... > 1
> ... no parked declaration is named x
> "

run_repl "import-needs-a-name" \
"import \"pkg/builtins/testing\"
import \"pkg/len\"
import \"pkg/9x\"
testing.Println(1)
" \
"$BANNER
> package pkg/builtins/testing loaded
> <repl>:1:8: import \"pkg/len\" needs a name: its last segment, \"len\", is a keyword; give the import one (\`import name \"pkg/len\"\`)
> <repl>:1:8: import \"pkg/9x\" needs a name: its last segment, \"9x\", is not an identifier; give the import one (\`import name \"pkg/9x\"\`)
> 1
> "

# --- Setup-error case: a type error in the loaded module surfaces
# as a NewReplSession error VALUE that the CLI shell prints
# and exits on, BEFORE the banner/prompt.  Pins errors-as-values
# end-to-end — unreachable from a unit test since loadBuiltinBNIs
# reads the builtins from disk. ---
run_repl_setup_error "setup-type-error" "$BAD_FIXTURE" \
    "undefined: undefinedThing"

# --- A package imported twice by the loaded file is a setup error: the check
# reads the file's own imports, not the merged program's. ---
run_repl_setup_error "setup-import-twice" "$TWICE_FIXTURE" \
    "twice_fixture.bn:4:8: package pkg/builtins/testing is imported more than once in this file"

echo ""
echo "=== Summary: $PASSES passed, $FAILS failed ==="
if [ "$FAILS" -ne 0 ]; then
    echo "Failed:$FAIL_NAMES"
    exit 1
fi
