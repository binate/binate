#!/bin/sh
# e2e/bnld-macho-dynamic.sh — End-to-end proof that the Binate-native linker (bnld)
# produces a RUNNABLE, DYNAMICALLY-linked, ad-hoc-code-signed arm64 Mach-O executable
# for macOS, with no clang/ld in the link.  Programs are assembled with bnas
# (-target macos-arm64) and linked with `bnld -target macos-arm64 -dynamic`: undefined
# externals (_exit, _write) become dynamic imports from libSystem, bound at load by
# /usr/lib/dyld through a synthesized __TEXT stub + __DATA_CONST __got slot.
#   * exit42 — `mov w0,#42 ; bl _exit` → libSystem exit(42); the exit code proves the
#     function-import (stub + __got bind) path end to end.
#   * hello  — write(1, msg, 22) via ADRP+ADD to a .rodata string, then _exit(0): two
#     imports, a data argument, and stdio — plus the rodata path (a __const section
#     before __text) that exercises section-relative symbol addressing.
#   * datum  — GOT-loads the libSystem DATA symbol ___stdoutp and exits 42 iff non-null:
#     the data-import path (__got slot + POINTER bind, no stub, the load kept pointing
#     at the slot) plus a called import — the mixed function+data case.
#   * wdata  — mutates a .data global and a .bss global at runtime and exits with their
#     sum (42): the writable __DATA segment (program .data/.bss sharing it with the
#     __got, whose slot sits after the program .data, so a non-zero bind offset).
#   * weakabs — GOT-loads a WEAK, genuinely-absent import and exits 42 iff it bound to 0:
#     the weak-import path (BIND_SYMBOL_FLAGS_WEAK_IMPORT / N_WEAK_REF), which dyld binds
#     to 0 rather than aborting the load as it would for an absent strong import.
#   * dbind  — two data words naming libSystem's _exit, the second with an addend of 8, which
#     dyld binds where they sit (no stub or __got slot: only data words name _exit); exits 42
#     through the first iff the second is the first plus 8.
#   * tlv    — thread-local variables: _v (41) in __thread_data and _w in __thread_bss, aligned
#     to 16, each reached by a TLVP load of its descriptor in __thread_vars and a call through
#     the descriptor's thunk, which dyld binds to libSystem's __tlv_bootstrap; sets w to 1 and
#     exits with v + w (42).
#   * ctors  — a clang C object (SKIP without clang) with two prioritized constructors and
#     a destructor, exiting 42 iff the constructors ran in order: __mod_init_func kept as
#     such in __DATA, so dyld runs it, and ___dso_handle (the destructor's __cxa_atexit
#     argument) defined as the image's Mach-O header.
#   * comm   — two clang C objects (SKIP without clang) sharing common symbols, plus a common
#     that a weak definition supersedes (as in ld64): the commons allocated in __DATA, not
#     imported from libSystem.
#   * tlvc   — a clang C object (SKIP without clang) with `__thread` variables, one initialized
#     and one zero-filled, which a second thread (pthread) changes in its own copies; exits 42
#     iff the main thread's copies kept their values and the second thread's started from the
#     template.
#
# Static Mach-O does not run on macOS arm64 (the kernel mandates dyld), so this is the
# path to a bnld-linked binary that runs on this platform.  The build + link +
# structure check run everywhere (host-independent Mach-O byte generation + bnld's own
# ad-hoc CodeDirectory signature).  The RUN needs macOS arm64 + dyld, so it runs
# NATIVELY on the macos-latest CI lane (no Docker — a Mach-O cannot run in a Linux
# container); on any non-macOS host it SKIPs after the build+structure check.
#
# Exit 0 on pass (including run-skipped); non-zero on any failure.

set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BINATE_DIR="$(dirname "$SCRIPT_DIR")"
if [ ! -d "$BINATE_DIR/pkg" ]; then
    echo "FAIL: not a binate repo: $BINATE_DIR" >&2
    exit 1
fi

TMP="$(mktemp -d "${TMPDIR:-/tmp}/binate_e2e_bnld_macho.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

# ----- build bnas + bnld from the current tree -----
# One gen2 compiles both tools (each build script would otherwise build its own).
GEN2_BNC="$TMP/gen2-bnc"
if ! "$BINATE_DIR/scripts/build-bnc.sh" -o "$GEN2_BNC" > "$TMP/build_bnc.log" 2>&1; then
    echo "FAIL: could not build bnc" >&2
    cat "$TMP/build_bnc.log" >&2
    exit 1
fi
BNAS="$TMP/bnas"
if ! "$BINATE_DIR/scripts/build-bnas.sh" --bnc "$GEN2_BNC" -o "$BNAS" > "$TMP/build_bnas.log" 2>&1; then
    echo "FAIL: could not build bnas" >&2
    cat "$TMP/build_bnas.log" >&2
    exit 1
fi
BNLD="$TMP/bnld"
if ! "$BINATE_DIR/scripts/build-bnld.sh" --bnc "$GEN2_BNC" -o "$BNLD" > "$TMP/build_bnld.log" 2>&1; then
    echo "FAIL: could not build bnld" >&2
    cat "$TMP/build_bnld.log" >&2
    exit 1
fi

# ----- helper: assemble + dynamically link + structure-check a Mach-O program -----
# asm_link_macho <name>: read a .s from stdin, assemble with `bnas -target macos-arm64`
# and link with `bnld -target macos-arm64 -dynamic` to $TMP/<name>, then check the
# output is a 64-bit Mach-O naming the dynamic linker + libSystem.
asm_link_macho() {
    _name="$1"
    cat > "$TMP/$_name.s"
    if ! "$BNAS" -target macos-arm64 -o "$TMP/$_name.o" "$TMP/$_name.s" \
            > "$TMP/$_name.asm.log" 2>&1; then
        echo "FAIL: bnas could not assemble $_name" >&2
        cat "$TMP/$_name.asm.log" >&2
        exit 1
    fi
    if ! "$BNLD" -target macos-arm64 -dynamic -e _start -o "$TMP/$_name" "$TMP/$_name.o" \
            > "$TMP/$_name.link.log" 2>&1; then
        echo "FAIL: bnld could not dynamically link $_name" >&2
        cat "$TMP/$_name.link.log" >&2
        exit 1
    fi
    chmod +x "$TMP/$_name"
    _magic="$(od -An -tx1 -N4 "$TMP/$_name" | tr -d ' \n')"
    if [ "$_magic" != "cffaedfe" ]; then
        echo "FAIL: $_name is not a 64-bit Mach-O (magic $_magic)" >&2
        exit 1
    fi
    if ! grep -q "/usr/lib/dyld" "$TMP/$_name"; then
        echo "FAIL: $_name has no LC_LOAD_DYLINKER (/usr/lib/dyld)" >&2
        exit 1
    fi
    if ! grep -q "libSystem.B.dylib" "$TMP/$_name"; then
        echo "FAIL: $_name does not name libSystem (LC_LOAD_DYLIB)" >&2
        exit 1
    fi
}

# ----- exit42: `mov w0,#42 ; bl _exit` — one libSystem import (_exit). -----
asm_link_macho exit42 <<'EOF'
.arch aarch64
.section text
.global _start
.global _exit
_start:
	mov w0, #42
	bl _exit
EOF
echo "PASS: exit42 links to a dynamically-linked arm64 Mach-O (dyld + libSystem)"

# ----- hello: write(1, msg, 22) via ADRP+ADD to a rodata string, then _exit(0) — TWO
#       imports (_write + _exit), a data argument, stdio, and the rodata/section
#       addressing path. -----
asm_link_macho hello <<'EOF'
.arch aarch64
.section rodata
msg:
	.asciz "hello from bnld macho\n"
.section text
.global _start
.global _write
.global _exit
_start:
	mov x0, #1
	adrp x1, msg
	add x1, x1, #:lo12:msg
	mov x2, #22
	bl _write
	mov w0, #0
	bl _exit
EOF
echo "PASS: hello links to a dynamically-linked arm64 Mach-O (imports _write + _exit)"

# ----- datum: GOT-load the libSystem DATA symbol ___stdoutp (a FILE*) and exit 42 iff
#       non-null — the data-import path (a __got slot + POINTER bind, no stub, the load
#       kept pointing at the slot), plus _exit (a called import), so also the mixed
#       function+data case.  ___stdoutp is a libSystem datum dyld binds at load. -----
asm_link_macho datum <<'EOF'
.arch aarch64
.section text
.global _start
.global ___stdoutp
.global _exit
_start:
	adrp x0, :got:___stdoutp
	ldr x0, [x0, #:got_lo12:___stdoutp]
	ldr x0, [x0]
	cbz x0, Lzero
	mov w0, #42
	bl _exit
Lzero:
	mov w0, #0
	bl _exit
EOF
echo "PASS: datum links to a dynamically-linked arm64 Mach-O (GOT data import: ___stdoutp)"

# ----- wdata: writable program data.  A .data global (40) and a .bss global (0) are
#       mutated at runtime and summed to 42, then _exit(42).  This exercises the
#       writable __DATA segment: program .data/.bss share it with the __got, and _exit
#       is a called import whose __got slot sits AFTER the program .data (so the bind
#       offset is non-zero — the segment-relative __got offset).  A read-only-data
#       binary would fault on the stores; exit 42 proves .data + .bss are writable. -----
asm_link_macho wdata <<'EOF'
.arch aarch64
.section data
dval:
	.uint32 40
.section bss
bval:
	.zero 4
.section text
.global _start
.global _exit
_start:
	adrp x0, dval
	add x0, x0, #:lo12:dval
	ldr w1, [x0]
	add w1, w1, #1
	str w1, [x0]
	ldr w1, [x0]
	adrp x2, bval
	add x2, x2, #:lo12:bval
	ldr w3, [x2]
	add w3, w3, #1
	str w3, [x2]
	ldr w3, [x2]
	add w0, w1, w3
	bl _exit
EOF
echo "PASS: wdata links to a dynamically-linked arm64 Mach-O (writable __DATA: .data + .bss)"

# ----- weakabs: a WEAK undefined import that no library provides.  GOT-load a weak,
#       genuinely-absent symbol and exit 42 iff it bound to 0.  A weak import carries
#       BIND_SYMBOL_FLAGS_WEAK_IMPORT, so dyld binds it to 0 instead of failing the load;
#       a STRONG import of an absent symbol would abort the process at load (exit 134).
#       So exit 42 proves the weak marking end to end (asm .weak -> N_WEAK_REF -> the
#       linker's weak bind).  _exit is a normal (present) import. -----
asm_link_macho weakabs <<'EOF'
.arch aarch64
.section text
.global _start
.weak _bnld_absent_weak_xyz
.global _exit
_start:
	adrp x0, :got:_bnld_absent_weak_xyz
	ldr x0, [x0, #:got_lo12:_bnld_absent_weak_xyz]
	cbz x0, Lzero
	mov w0, #7
	bl _exit
Lzero:
	mov w0, #42
	bl _exit
EOF
echo "PASS: weakabs links to a dynamically-linked arm64 Mach-O (weak import: _bnld_absent_weak_xyz)"

# ----- dbind: data words naming an import.  lptr holds _exit and lptr8 _exit+8, each bound by dyld
#       where it sits; only these words name _exit, so it has no stub or __got slot.  _start
#       loads both and calls _exit(42) through lptr iff lptr8 is lptr plus 8 (exit 7 otherwise); an
#       unbound word would hold 0, and the call through it would crash. -----
asm_link_macho dbind <<'EOF'
.arch aarch64
.section data
lptr:
	.uint64 _exit
lptr8:
	.uint64 _exit+8
.section text
.global _start
.global _exit
_start:
	adrp x9, lptr
	add x9, x9, #:lo12:lptr
	ldr x10, [x9]
	ldr x11, [x9, #8]
	sub x11, x11, #8
	mov w0, #42
	cmp x10, x11
	b.eq Lcall
	mov w0, #7
Lcall:
	blr x10
EOF
echo "PASS: dbind links to a dynamically-linked arm64 Mach-O (data words bound to _exit)"

# ----- tlv: thread-local variables.  _v's initial bytes (41) are in __thread_data and _w's (4
#       bytes, aligned to 16) in __thread_bss; their descriptors, in __thread_vars, name
#       __tlv_bootstrap as their thunk, which dyld binds, and their offsets in the template.
#       _start reaches each descriptor by a TLVP load (an ADRP and an LDR, which bnld makes an
#       ADD), calls its thunk for the variable's address in this thread, sets w to 1, and exits
#       with v + w. -----
asm_link_macho tlv <<'EOF'
.arch aarch64
.section tdata
.p2align 2
_v$tlv$init:
	.uint32 41
.tbss _w$tlv$init, 4, 4
.section thread_vars
.global __tlv_bootstrap
.global _v
_v:
	.uint64 __tlv_bootstrap
	.uint64 0
	.uint64 _v$tlv$init
.global _w
_w:
	.uint64 __tlv_bootstrap
	.uint64 0
	.uint64 _w$tlv$init
.section text
.global _start
.global _exit
_start:
	stp x29, x30, [sp, #-32]!
	mov x29, sp
	adrp x0, _w@TLVPPAGE
	ldr x0, [x0, _w@TLVPPAGEOFF]
	ldr x8, [x0]
	blr x8
	mov w9, #1
	str w9, [x0]
	adrp x0, _v@TLVPPAGE
	ldr x0, [x0, _v@TLVPPAGEOFF]
	ldr x8, [x0]
	blr x8
	ldr w10, [x0]
	str x10, [sp, #16]
	adrp x0, _w@TLVPPAGE
	ldr x0, [x0, _w@TLVPPAGEOFF]
	ldr x8, [x0]
	blr x8
	ldr w9, [x0]
	ldr x10, [sp, #16]
	add w0, w10, w9
	bl _exit
EOF
echo "PASS: tlv links to a dynamically-linked arm64 Mach-O (thread-local variables)"

# ----- ctors: C constructors and a destructor run.  clang compiles a C object with a
#       priority-101 constructor, a default-priority one that prints, a destructor that prints,
#       and a main returning 42 only if both constructors ran, in priority order.  clang puts
#       the constructors (and, for the destructor, an initializer that registers it with
#       __cxa_atexit, naming ___dso_handle) in __mod_init_func; bnld keeps it as such in
#       __DATA, so dyld runs it, and defines ___dso_handle.  Needs clang (SKIP without it). -----
HAVE_CLANG=0
if command -v clang > /dev/null 2>&1; then HAVE_CLANG=1; fi
if [ "$HAVE_CLANG" = 1 ]; then
    cat > "$TMP/ctors.c" <<'EOF'
int puts(const char *);
int order = 0;
__attribute__((constructor)) static void second(void) { order = order * 10 + 2; puts("ctor"); }
__attribute__((constructor(101))) static void first(void) { order = order * 10 + 1; }
__attribute__((destructor)) static void last(void) { puts("dtor"); }
int main(void) { return order == 12 ? 42 : order; }
EOF
    if ! clang -c -O0 -target arm64-apple-macos11 -o "$TMP/ctors.o" "$TMP/ctors.c" > "$TMP/ctors.cc.log" 2>&1; then
        echo "FAIL: clang could not compile ctors.c" >&2
        cat "$TMP/ctors.cc.log" >&2
        exit 1
    fi
    if ! "$BNLD" -target macos-arm64 -dynamic -e _main -o "$TMP/ctors" "$TMP/ctors.o" \
            > "$TMP/ctors.link.log" 2>&1; then
        echo "FAIL: bnld could not dynamically link ctors" >&2
        cat "$TMP/ctors.link.log" >&2
        exit 1
    fi
    chmod +x "$TMP/ctors"
    echo "PASS: ctors links to a dynamically-linked arm64 Mach-O (__mod_init_func, ___dso_handle)"

    # commons: C tentative definitions — clang's default on Darwin — are allocated in the
    # executable, not imported.  comm.c and comm2.c both define the commons `_counter` and
    # `_table`; comm.c also has the common `_w`, which comm2.c defines weakly as 5 — the weak
    # definition wins, as in ld64, so w is 5.  main exits 42 + w (47) after bump writes both.
    cat > "$TMP/comm.c" <<'EOF'
int counter;
int table[3];
int w;
void bump(void);
int main(void) { bump(); return (counter == 40 && table[2] == 2) ? 42 + w : 1; }
EOF
    cat > "$TMP/comm2.c" <<'EOF'
int counter;
int table[3];
__attribute__((weak)) int w = 5;
void bump(void) { counter = counter + 40; table[2] = 2; }
EOF
    for _c in comm comm2; do
        if ! clang -c -O0 -fcommon -target arm64-apple-macos11 -o "$TMP/$_c.o" "$TMP/$_c.c" \
                > "$TMP/$_c.cc.log" 2>&1; then
            echo "FAIL: clang could not compile $_c.c" >&2
            cat "$TMP/$_c.cc.log" >&2
            exit 1
        fi
    done
    if ! "$BNLD" -target macos-arm64 -dynamic -e _main -o "$TMP/comm" "$TMP/comm.o" \
            "$TMP/comm2.o" > "$TMP/comm.link.log" 2>&1; then
        echo "FAIL: bnld could not dynamically link comm (common symbols)" >&2
        cat "$TMP/comm.link.log" >&2
        exit 1
    fi
    chmod +x "$TMP/comm"
    echo "PASS: comm links to a dynamic arm64 Mach-O (common symbols allocated, not imported)"

    # tlvc: clang's thread-local variables, in __thread_data (tv, initially 5) and __thread_bss
    # (tz), reached through their descriptors.  main sets its copies to 6 and 1, and a second
    # thread changes its own, from the template's 5 and 0, to 15 and 3 and returns their sum;
    # main exits 42 iff its copies kept 6 and 1 and the thread returned 18.  The two pthread
    # functions are declared in the source, not through <pthread.h>: clang compiling for macOS
    # on a Linux host reads the host's headers, which do not build for that target.  (A
    # pthread_t is a pointer on macOS.)
    cat > "$TMP/tlvc.c" <<'EOF'
typedef struct opaque_pthread *thread_ref;
int pthread_create(thread_ref *, const void *, void *(*)(void *), void *);
int pthread_join(thread_ref, void **);
__thread int tv = 5;
__thread int tz;
static void *th(void *a) { (void)a; tv += 10; tz = 3; return (void *)(long)(tv + tz); }
int main(void) {
    thread_ref t;
    void *r;
    tv += 1;
    tz = 1;
    if (pthread_create(&t, 0, th, 0) != 0) return 2;
    if (pthread_join(t, &r) != 0) return 3;
    return (tv == 6 && tz == 1 && (long)r == 18) ? 42 : 1;
}
EOF
    if ! clang -c -O0 -target arm64-apple-macos11 -o "$TMP/tlvc.o" "$TMP/tlvc.c" \
            > "$TMP/tlvc.cc.log" 2>&1; then
        echo "FAIL: clang could not compile tlvc.c" >&2
        cat "$TMP/tlvc.cc.log" >&2
        exit 1
    fi
    if ! "$BNLD" -target macos-arm64 -dynamic -e _main -o "$TMP/tlvc" "$TMP/tlvc.o" \
            > "$TMP/tlvc.link.log" 2>&1; then
        echo "FAIL: bnld could not dynamically link tlvc (C thread-local variables)" >&2
        cat "$TMP/tlvc.link.log" >&2
        exit 1
    fi
    chmod +x "$TMP/tlvc"
    echo "PASS: tlvc links to a dynamic arm64 Mach-O (clang's thread-local variables)"
else
    echo "SKIP: ctors needs clang to compile its C object"
fi

# ----- run: natively on macOS arm64 (the macos-latest CI lane); SKIP elsewhere. -----
# A Mach-O cannot run in a Linux container, so there is no Docker path: the run is
# native-or-skip.
CAN_RUN=0
if [ "$(uname -s)" = Darwin ] && [ "$(uname -m)" = arm64 ]; then CAN_RUN=1; fi
_skip_note="needs a macOS arm64 host"

if [ "$CAN_RUN" = 1 ]; then
    "$TMP/exit42"; _code=$?
    if [ "$_code" != 42 ]; then
        echo "FAIL: exit42 expected exit 42, got $_code" >&2
        exit 1
    fi
    echo "PASS: exit42 ran — libSystem exit(42) exited 42"

    _out="$("$TMP/hello")"; _code=$?
    if [ "$_code" != 0 ]; then
        echo "FAIL: hello expected exit 0, got $_code" >&2
        exit 1
    fi
    if [ "$_out" != "hello from bnld macho" ]; then
        echo "FAIL: hello expected output 'hello from bnld macho', got '$_out'" >&2
        exit 1
    fi
    echo "PASS: hello ran — printed via libSystem write and exited 0"

    "$TMP/datum"; _code=$?
    if [ "$_code" != 42 ]; then
        echo "FAIL: datum expected exit 42 (libSystem ___stdoutp bound non-null via the GOT), got $_code" >&2
        exit 1
    fi
    echo "PASS: datum ran — GOT-loaded libSystem ___stdoutp (bound by dyld) and exited 42"

    "$TMP/wdata"; _code=$?
    if [ "$_code" != 42 ]; then
        echo "FAIL: wdata expected exit 42 (.data + .bss writable in __DATA), got $_code" >&2
        exit 1
    fi
    echo "PASS: wdata ran — mutated a .data and a .bss global in __DATA and exited 42"

    "$TMP/weakabs"; _code=$?
    if [ "$_code" != 42 ]; then
        echo "FAIL: weakabs expected exit 42 (absent weak import bound to 0), got $_code" >&2
        exit 1
    fi
    echo "PASS: weakabs ran — an absent weak import bound to 0 (not a load failure) and exited 42"

    "$TMP/dbind"; _code=$?
    if [ "$_code" != 42 ]; then
        echo "FAIL: dbind expected exit 42 (data words bound to _exit and _exit+8), got $_code" >&2
        exit 1
    fi
    echo "PASS: dbind ran — data words bound to _exit and _exit+8, called through, exited 42"

    "$TMP/tlv"; _code=$?
    if [ "$_code" != 42 ]; then
        echo "FAIL: tlv expected exit 42 (v's 41 from the template, w set to 1), got $_code" >&2
        exit 1
    fi
    echo "PASS: tlv ran — thread-local variables reached through their descriptors, exited 42"

    if [ "$HAVE_CLANG" = 1 ]; then
        _out="$("$TMP/ctors")"; _code=$?
        if [ "$_code" != 42 ]; then
            echo "FAIL: ctors expected exit 42 (both constructors, in priority order), got $_code" >&2
            exit 1
        fi
        if [ "$_out" != "$(printf 'ctor\ndtor')" ]; then
            echo "FAIL: ctors expected output 'ctor' then 'dtor', got '$_out'" >&2
            exit 1
        fi
        echo "PASS: ctors ran — dyld ran the constructors in priority order, the destructor at exit"
        "$TMP/comm"; _code=$?
        if [ "$_code" != 47 ]; then
            echo "FAIL: comm expected exit 47 (the weak w = 5 over the common), got $_code" >&2
            exit 1
        fi
        echo "PASS: comm ran — the merged commons were writable, and the weak w beat the common"
        "$TMP/tlvc"; _code=$?
        if [ "$_code" != 42 ]; then
            echo "FAIL: tlvc expected exit 42 (each thread its own copies), got $_code" >&2
            exit 1
        fi
        echo "PASS: tlvc ran — a second thread changed its own copies of the variables"
    fi
else
    echo "SKIP: Mach-O binaries not run here ($_skip_note) — build+structure verified"
fi

echo "ALL PASS: bnld dynamic Mach-O linking (arm64)"
