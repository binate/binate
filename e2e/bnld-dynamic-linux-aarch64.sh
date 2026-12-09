#!/bin/sh
# e2e/bnld-dynamic-linux-aarch64.sh — End-to-end proof that the Binate-native linker (bnld)
# produces a RUNNABLE, DYNAMICALLY-linked aarch64 ELF that calls into libc, with no
# clang/ld in the link.  Programs are assembled with bnas and linked with `bnld
# -dynamic`: undefined externals become dynamic imports from libc.so.6, resolved at
# load by /lib/ld-linux-aarch64.so.1, and the exit code proves the whole dynamic path.
#   * exit42 — `mov x0,#42 ; bl exit` → libc exit(42): the function-import (PLT +
#     JUMP_SLOT) path; the exit code is the proof.
#   * hello  — passes a .rodata string to libc puts, then exit(0): two imports + stdio.
#   * datum  — GOT-loads the libc DATA symbol `stdout` and exits 42 iff non-null: the
#     data-import (.got + GLOB_DAT) path — the __c_global mechanism — plus `exit` (PLT),
#     so it also exercises the mixed PLT+GOT case.
#
# The link reads the target's libc.so.6 (its .dynsym decides what the executable exports),
# so linking needs an aarch64 libc.so.6 (scripts/lib/linux-libc-sysroot.sh): an aarch64
# Linux host's own, else one copied out of the Debian image where Docker may be used (a
# Linux CI lane, or BINATE_E2E_DOCKER=1); without either the whole script SKIPs (as on the
# macOS CI lane).  The RUN needs a glibc linux/arm64 loader.  CI has no native aarch64
# Linux runner (the e2e matrix is x86-64 Linux + arm64 macOS), so the run happens under
# a glibc arm64 Docker image via qemu — but ONLY on a Linux CI lane, so it executes on
# exactly one CI platform (not duplicated on the macOS lane).  A default LOCAL run does
# NOT use Docker (it is heavyweight): it runs natively if the host can, else SKIPs —
# unless BINATE_E2E_DOCKER=1 opts into Docker.  A correct linker is never blamed on the
# environment, while a broken one (or output ld.so rejects) still reddens a host that
# runs it.
#
# Exit 0 on pass (including run-skipped); non-zero on any failure.

set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BINATE_DIR="$(dirname "$SCRIPT_DIR")"
if [ ! -d "$BINATE_DIR/pkg" ]; then
    echo "FAIL: not a binate repo: $BINATE_DIR" >&2
    exit 1
fi

TMP="$(mktemp -d "${TMPDIR:-/tmp}/binate_e2e_bnld_dyn_aa64.XXXXXX")"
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

# ----- the target's libc.so.6, which a dynamic link reads (its .dynsym decides what the
#       executable exports): the host's on an aarch64 Linux host, else one copied out of the
#       Debian image where Docker may be used; SKIP without either. -----
. "$BINATE_DIR/scripts/lib/linux-libc-sysroot.sh"
if ! SYSROOT="$(linux_libc_sysroot aarch64 "$TMP/sysroot")"; then
    echo "SKIP: bnld dynamic ELF linking (aarch64) needs an aarch64 libc.so.6 to read: an aarch64 Linux"
    echo "      host, or Docker (a Linux CI lane, or BINATE_E2E_DOCKER=1)"
    exit 0
fi

# ----- helper: assemble + dynamically link + structure-check a program -----
# asm_link_dyn <name>: read a .s from stdin, assemble with bnas and link with
# `bnld -dynamic` to $TMP/<name>, then check the output is an ELF naming the dynamic
# linker + libc.so.6.  `exit`/`puts` are declared .global (undefined) so bnas emits
# call relocations against them; bnld -dynamic turns those into libc imports.
asm_link_dyn() {
    _name="$1"
    cat > "$TMP/$_name.s"
    if ! "$BNAS" -target linux-aarch64 -o "$TMP/$_name.o" "$TMP/$_name.s" \
            > "$TMP/$_name.asm.log" 2>&1; then
        echo "FAIL: bnas could not assemble $_name" >&2
        cat "$TMP/$_name.asm.log" >&2
        exit 1
    fi
    if ! "$BNLD" -target linux-aarch64 -dynamic --sysroot "$SYSROOT" -o "$TMP/$_name" "$TMP/$_name.o" \
            > "$TMP/$_name.link.log" 2>&1; then
        echo "FAIL: bnld could not dynamically link $_name" >&2
        cat "$TMP/$_name.link.log" >&2
        exit 1
    fi
    _magic="$(od -An -tx1 -N4 "$TMP/$_name" | tr -d ' \n')"
    if [ "$_magic" != "7f454c46" ]; then
        echo "FAIL: $_name is not an ELF file (magic $_magic)" >&2
        exit 1
    fi
    if ! grep -q "/lib/ld-linux-aarch64.so.1" "$TMP/$_name"; then
        echo "FAIL: $_name has no PT_INTERP dynamic-linker path" >&2
        exit 1
    fi
    if ! grep -q "libc.so.6" "$TMP/$_name"; then
        echo "FAIL: $_name does not name libc.so.6 (DT_NEEDED)" >&2
        exit 1
    fi
}

# ----- exit42: _start does `mov x0,#42 ; bl exit` — one libc import (exit). -----
asm_link_dyn exit42 <<'EOF'
.arch aarch64
.section text
.global _start
.global exit
_start:
	mov x0, #42
	bl exit
EOF
echo "PASS: exit42 links to a dynamically-linked aarch64 ELF (interp + libc.so.6)"

# ----- hello: pass a .rodata string (reached via ADRP+ADD, an internal relocation)
#       to libc puts, then exit 0 — exercises TWO imports (puts + exit), a data
#       argument, and stdio (which proves ld.so ran libc's init before _start). -----
asm_link_dyn hello <<'EOF'
.arch aarch64
.section rodata
msg:
	.asciz "hello from bnld"
.section text
.global _start
.global puts
.global exit
_start:
	adrp x0, msg
	add x0, x0, #:lo12:msg
	bl puts
	mov x0, #0
	bl exit
EOF
echo "PASS: hello links to a dynamically-linked aarch64 ELF (imports puts + exit)"

# ----- datum: GOT-load a libc DATA symbol (stdout) and exit 42 iff it is non-null —
#       exercises a GLOB_DAT data import (the __c_global path), distinct from the
#       PLT/JUMP_SLOT function imports above.  `stdout` (a FILE*) is a static libc
#       datum that ld.so relocates when it loads libc, so it is non-null even without
#       __libc_start_main.  `exit` is a PLT import, so this is the mixed PLT+GOT case. -----
asm_link_dyn datum <<'EOF'
.arch aarch64
.section text
.global _start
.global stdout
.global exit
_start:
	adrp x0, :got:stdout
	ldr x0, [x0, #:got_lo12:stdout]
	ldr x0, [x0]
	cbz x0, Lzero
	mov x0, #42
	bl exit
Lzero:
	mov x0, #0
	bl exit
EOF
echo "PASS: datum links to a dynamically-linked aarch64 ELF (GOT data import: stdout)"

# ----- wdata: writable program data.  A .data global (40) and a .bss global (0) are
#       mutated at runtime and summed to 42, then exit(42).  A read-only-data binary
#       would fault on the stores; exit 42 proves .data + .bss are writable (the RW
#       PT_LOAD, .bss zero-filled with memsz > filesz). -----
asm_link_dyn wdata <<'EOF'
.arch aarch64
.section data
dval:
	.uint32 40
.section bss
bval:
	.zero 4
.section text
.global _start
.global exit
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
	bl exit
EOF
echo "PASS: wdata links to a dynamically-linked aarch64 ELF (writable .data + .bss)"

# ----- ctors: C constructors and a destructor run.  clang compiles two C objects: ctors.c has
#       a default-priority constructor that prints, a destructor that prints, and a main that
#       returns 42 only if both constructors ran in priority order; ctors101.c, linked after it,
#       has a priority-101 constructor, which must run first (.init_array.101 sorts before
#       .init_array whatever the input order).  _start is bnc's hosted one: it calls libc's
#       __libc_start_main with an init that walks __init_array_start..__init_array_end, and
#       ld.so runs .fini_array at exit.  Needs clang (SKIP without it). -----
HAVE_CLANG=0
if command -v clang > /dev/null 2>&1; then HAVE_CLANG=1; fi
if [ "$HAVE_CLANG" = 1 ]; then
    cat > "$TMP/ctors.c" <<'EOF'
int puts(const char *);
int order;
__attribute__((constructor)) static void second(void) { order = order * 10 + 2; puts("ctor"); }
__attribute__((destructor)) static void last(void) { puts("dtor"); }
int main(void) { return order == 12 ? 42 : order; }
EOF
    cat > "$TMP/ctors101.c" <<'EOF'
extern int order;
__attribute__((constructor(101))) static void first(void) { order = order * 10 + 1; }
EOF
    cat > "$TMP/ctors_start.s" <<'EOF'
.arch aarch64
.section text
.global _start
.global main
.global __libc_start_main
.global __init_array_start
.global __init_array_end
_start:
	mov x29, #0
	mov x30, #0
	mov x5, x0
	ldr x1, [sp]
	add x2, sp, #8
	mov x6, sp
	adrp x0, main
	add x0, x0, #:lo12:main
	adr x3, Linit
	mov x4, #0
	bl __libc_start_main
Lhang:
	b Lhang
Linit:
	stp x29, x30, [sp, #-48]!
	mov x29, sp
	stp x19, x20, [sp, #16]
	stp x21, x22, [sp, #32]
	mov x20, x0
	mov x21, x1
	mov x22, x2
	adrp x19, __init_array_start
	add x19, x19, #:lo12:__init_array_start
Linitloop:
	adrp x9, __init_array_end
	add x9, x9, #:lo12:__init_array_end
	cmp x19, x9
	b.hs Linitdone
	ldr x9, [x19], #8
	mov x0, x20
	mov x1, x21
	mov x2, x22
	blr x9
	b Linitloop
Linitdone:
	ldp x21, x22, [sp, #32]
	ldp x19, x20, [sp, #16]
	ldp x29, x30, [sp], #48
	ret
EOF
    for _c in ctors ctors101; do
        if ! clang -c -O0 -fno-pic -target aarch64-linux-gnu -o "$TMP/$_c.o" "$TMP/$_c.c" \
                > "$TMP/$_c.cc.log" 2>&1; then
            echo "FAIL: clang could not compile $_c.c" >&2
            cat "$TMP/$_c.cc.log" >&2
            exit 1
        fi
    done
    if ! "$BNAS" -target linux-aarch64 -o "$TMP/ctors_start.o" "$TMP/ctors_start.s" \
            > "$TMP/ctors_start.asm.log" 2>&1; then
        echo "FAIL: bnas could not assemble ctors_start.s" >&2
        cat "$TMP/ctors_start.asm.log" >&2
        exit 1
    fi
    if ! "$BNLD" -target linux-aarch64 -dynamic --sysroot "$SYSROOT" -o "$TMP/ctors" "$TMP/ctors_start.o" "$TMP/ctors.o" \
            "$TMP/ctors101.o" > "$TMP/ctors.link.log" 2>&1; then
        echo "FAIL: bnld could not dynamically link ctors" >&2
        cat "$TMP/ctors.link.log" >&2
        exit 1
    fi
    echo "PASS: ctors links to a dynamically-linked aarch64 ELF (C .init_array / .fini_array)"

    # ----- commons: C tentative definitions (-fcommon) are allocated in the executable, not
    #       imported.  comm.c and comm2.c both define the commons `counter` and `table`; comm.c
    #       also has the common `w`, which comm2.c defines weakly as 5 — the common wins, as in
    #       GNU ld and lld, so w is 0.  main exits 42 + w after comm2.c's bump writes both. -----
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
        if ! clang -c -O0 -fno-pic -fcommon -target aarch64-linux-gnu -o "$TMP/$_c.o" "$TMP/$_c.c" \
                > "$TMP/$_c.cc.log" 2>&1; then
            echo "FAIL: clang could not compile $_c.c" >&2
            cat "$TMP/$_c.cc.log" >&2
            exit 1
        fi
    done
    if ! "$BNLD" -target linux-aarch64 -dynamic --sysroot "$SYSROOT" -o "$TMP/comm" "$TMP/ctors_start.o" "$TMP/comm.o" \
            "$TMP/comm2.o" > "$TMP/comm.link.log" 2>&1; then
        echo "FAIL: bnld could not dynamically link comm (common symbols)" >&2
        cat "$TMP/comm.link.log" >&2
        exit 1
    fi
    echo "PASS: comm links to a dynamic aarch64 ELF (common symbols allocated, not imported)"

    # ----- optc: a common that libc also defines.  optc.c's common `optind` is getopt's; the
    #       executable exports its copy, so libc's getopt, which reaches optind through its
    #       GOT, updates the same variable main reads (as lld links it).  Exits 39 + optind:
    #       42 after getopt scans "-a -b". -----
    cat > "$TMP/optc.c" <<'EOF'
int getopt(int, char *const *, const char *);
int optind;
int main(void) {
	char *v[] = {"optc", "-a", "-b", 0};
	while (getopt(3, v, "ab") != -1) {}
	return 39 + optind;
}
EOF
    if ! clang -c -O0 -fno-pic -fcommon -target aarch64-linux-gnu -o "$TMP/optc.o" "$TMP/optc.c" \
            > "$TMP/optc.cc.log" 2>&1; then
        echo "FAIL: clang could not compile optc.c" >&2
        cat "$TMP/optc.cc.log" >&2
        exit 1
    fi
    if ! "$BNLD" -target linux-aarch64 -dynamic --sysroot "$SYSROOT" -o "$TMP/optc" "$TMP/ctors_start.o" "$TMP/optc.o" \
            > "$TMP/optc.link.log" 2>&1; then
        echo "FAIL: bnld could not dynamically link optc" >&2
        cat "$TMP/optc.link.log" >&2
        exit 1
    fi
    echo "PASS: optc links to a dynamically-linked aarch64 ELF (its common optind exported)"

    # ----- optd / mymalloc: program definitions (not commons) that libc also defines are
    #       exported, so libc binds to them.  optd.c is optc.c built with -fno-common, its
    #       `optind` an ordinary definition (exits 42 after getopt).  mymalloc.c defines malloc,
    #       free, calloc and realloc over its own arena; libc's strdup, calling malloc, must
    #       get memory from that arena (exits 42 if it does). -----
    cp "$TMP/optc.c" "$TMP/optd.c"
    cat > "$TMP/mymalloc.c" <<'EOF'
typedef unsigned long size_t;
static char arena[1 << 20] __attribute__((aligned(16)));
static size_t used;
void *malloc(size_t n) {
	char *p = arena + used;
	used += 16 + ((n + 15) & ~(size_t)15);
	*(size_t *)p = n;
	return p + 16;
}
void free(void *p) { (void)p; }
void *calloc(size_t a, size_t b) { return malloc(a * b); }
void *realloc(void *p, size_t n) {
	char *q = malloc(n);
	if (p) {
		size_t o = *(size_t *)((char *)p - 16);
		for (size_t i = 0; i < o && i < n; i++) q[i] = ((char *)p)[i];
	}
	return q;
}
char *strdup(const char *);
int main(void) {
	char *s = strdup("hello");
	return (s >= arena && s < arena + sizeof arena && s[0] == 'h' && s[4] == 'o') ? 42 : 1;
}
EOF
    for _c in optd mymalloc; do
        if ! clang -c -O0 -fno-pic -fno-common -target aarch64-linux-gnu -o "$TMP/$_c.o" "$TMP/$_c.c" \
                > "$TMP/$_c.cc.log" 2>&1; then
            echo "FAIL: clang could not compile $_c.c" >&2
            cat "$TMP/$_c.cc.log" >&2
            exit 1
        fi
        if ! "$BNLD" -target linux-aarch64 -dynamic --sysroot "$SYSROOT" -o "$TMP/$_c" "$TMP/ctors_start.o" \
                "$TMP/$_c.o" > "$TMP/$_c.link.log" 2>&1; then
            echo "FAIL: bnld could not dynamically link $_c" >&2
            cat "$TMP/$_c.link.log" >&2
            exit 1
        fi
    done
    echo "PASS: optd and mymalloc link to dynamic aarch64 ELF (their libc-named definitions exported)"
else
    echo "SKIP: ctors needs clang to compile its C object"
fi

# ----- run: natively where the host can, else via Docker/qemu -----
# CI has no native aarch64 Linux runner (the e2e matrix is x86-64 Linux + arm64
# macOS), so the arm64 binary is run under a glibc arm64 Docker image via qemu — but
# ONLY on a Linux CI lane, so the run happens on exactly one CI platform and is not
# duplicated on the macOS lane.  Docker is deliberately NOT imposed on a default local
# run (it is heavyweight): a local box runs the binary only if it can natively, or if
# BINATE_E2E_DOCKER=1 explicitly opts into Docker.
CAN_RUN=0
RUN_KIND=""
if [ "$(uname -s)" = Linux ] && [ -e /lib/ld-linux-aarch64.so.1 ]; then
    # Native aarch64 Linux (or an x86-64 host with aarch64 multiarch/binfmt).
    CAN_RUN=1
    RUN_KIND=native
else
    # Docker/qemu is used on a Linux CI lane, or on an explicit local opt-in — never on
    # a default local run, and never on the macOS CI lane (so it is not duplicated).
    want_docker=0
    if [ -n "${CI:-}" ] && [ "$(uname -s)" = Linux ]; then want_docker=1; fi
    if [ "${BINATE_E2E_DOCKER:-0}" = 1 ]; then want_docker=1; fi
    if [ "$want_docker" = 1 ] && command -v docker > /dev/null 2>&1 \
            && docker info > /dev/null 2>&1 \
            && docker run --rm --platform linux/arm64 debian:stable-slim true > /dev/null 2>&1; then
        CAN_RUN=1
        RUN_KIND=docker
    fi
fi

# run_dyn <name>: run $TMP/<name>, setting RAN=1 with CODE=<exit> and OUT=<stdout> on
# execution.  A Docker daemon (125) / mount (127) error leaves RAN=0 (infra, not a
# linker result); a real 126 (not executable) counts.
run_dyn() {
    _name="$1"
    RAN=0
    CODE=0
    OUT=""
    [ "$CAN_RUN" = 1 ] || return
    if [ "$RUN_KIND" = native ]; then
        OUT="$("$TMP/$_name")"
        CODE=$?
        RAN=1
    else
        OUT="$(docker run --rm --platform linux/arm64 -v "$TMP:/w" debian:stable-slim "/w/$_name")"
        _dc=$?
        case "$_dc" in
            125 | 127) ;;
            *) CODE=$_dc; RAN=1 ;;
        esac
    fi
}

_skip_note="needs an aarch64 glibc Linux host, or BINATE_E2E_DOCKER=1 for a local Docker run"

run_dyn exit42
if [ "$RAN" = 1 ]; then
    if [ "$CODE" != 42 ]; then
        echo "FAIL: exit42 expected exit 42, got $CODE" >&2
        exit 1
    fi
    echo "PASS: exit42 ran — libc exit(42) exited 42"
else
    echo "SKIP: exit42 not run here ($_skip_note) — build+structure verified"
fi

run_dyn hello
if [ "$RAN" = 1 ]; then
    if [ "$CODE" != 0 ]; then
        echo "FAIL: hello expected exit 0, got $CODE" >&2
        exit 1
    fi
    if [ "$OUT" != "hello from bnld" ]; then
        echo "FAIL: hello expected output 'hello from bnld', got '$OUT'" >&2
        exit 1
    fi
    echo "PASS: hello ran — printed via libc puts and exited 0"
else
    echo "SKIP: hello not run here ($_skip_note) — build+structure verified"
fi

run_dyn datum
if [ "$RAN" = 1 ]; then
    if [ "$CODE" != 42 ]; then
        echo "FAIL: datum expected exit 42 (libc stdout bound non-null via GLOB_DAT), got $CODE" >&2
        exit 1
    fi
    echo "PASS: datum ran — GOT-loaded libc stdout (bound via GLOB_DAT) and exited 42"
else
    echo "SKIP: datum not run here ($_skip_note) — build+structure verified"
fi

run_dyn wdata
if [ "$RAN" = 1 ]; then
    if [ "$CODE" != 42 ]; then
        echo "FAIL: wdata expected exit 42 (.data + .bss writable), got $CODE" >&2
        exit 1
    fi
    echo "PASS: wdata ran — mutated a .data and a .bss global and exited 42"
else
    echo "SKIP: wdata not run here ($_skip_note) — build+structure verified"
fi

# ----- multi-lib -l: relink exit42, additionally naming a SECOND shared library via
#       `-l`.  This proves bnld reads that library's OWN SONAME (its DT_SONAME) and
#       records THAT as a DT_NEEDED — libm is the vehicle: bnld is handed a libm.so (a
#       symlink to the real libm.so.6) and must emit "libm.so.6" (the SONAME), NOT
#       "libm.so" (the filename).  bnld reads the .so as bytes (no execution), so it
#       needs an *aarch64* libm.so.6: the host's when running natively on aarch64, else
#       one copied out of the arm64 Docker image.  Gated on CAN_RUN (the same condition
#       under which an aarch64 libm.so.6 is obtainable); SKIP otherwise. -----
if [ "$CAN_RUN" = 1 ]; then
    LIBM_DIR="$TMP/libm"
    mkdir -p "$LIBM_DIR"
    _libm_ok=0
    if [ "$RUN_KIND" = native ]; then
        for _c in /lib/aarch64-linux-gnu/libm.so.6 /usr/lib/aarch64-linux-gnu/libm.so.6 /lib64/libm.so.6; do
            [ -e "$_c" ] && { ln -sf "$_c" "$LIBM_DIR/libm.so"; _libm_ok=1; break; }
        done
    else
        _cid="$(docker create --platform linux/arm64 debian:stable-slim)"
        if docker cp "$_cid:/lib/aarch64-linux-gnu/libm.so.6" "$LIBM_DIR/libm.so.6" > /dev/null 2>&1; then
            ln -sf libm.so.6 "$LIBM_DIR/libm.so"
            _libm_ok=1
        fi
        docker rm "$_cid" > /dev/null 2>&1 || true
    fi
    if [ "$_libm_ok" = 1 ]; then
        if ! "$BNLD" -target linux-aarch64 -dynamic --sysroot "$SYSROOT" -L "$LIBM_DIR" -lm -o "$TMP/exit42lm" "$TMP/exit42.o" \
                > "$TMP/exit42lm.link.log" 2>&1; then
            echo "FAIL: bnld could not link exit42 with -lm" >&2
            cat "$TMP/exit42lm.link.log" >&2
            exit 1
        fi
        if ! grep -q "libc.so.6" "$TMP/exit42lm"; then
            echo "FAIL: exit42lm should still name libc.so.6 (DT_NEEDED)" >&2
            exit 1
        fi
        if ! grep -q "libm.so.6" "$TMP/exit42lm"; then
            echo "FAIL: -lm should add libm.so.6 (its SONAME) as a DT_NEEDED" >&2
            exit 1
        fi
        echo "PASS: -lm adds libm.so.6 as a second DT_NEEDED (read from its SONAME, not the filename)"
        run_dyn exit42lm
        if [ "$RAN" = 1 ]; then
            if [ "$CODE" != 42 ]; then
                echo "FAIL: exit42lm expected exit 42, got $CODE" >&2
                exit 1
            fi
            echo "PASS: exit42lm ran with two DT_NEEDED libs (libc + libm) and exited 42"
        fi
    else
        echo "SKIP: multi-lib -l — could not obtain an aarch64 libm.so.6"
    fi
else
    echo "SKIP: multi-lib -l not exercised here ($_skip_note)"
fi

if [ "$HAVE_CLANG" = 1 ]; then
    run_dyn ctors
    if [ "$RAN" = 1 ]; then
        if [ "$CODE" != 42 ]; then
            echo "FAIL: ctors expected exit 42 (both constructors, in priority order), got $CODE" >&2
            exit 1
        fi
        _want="$(printf 'ctor\ndtor')"
        if [ "$OUT" != "$_want" ]; then
            echo "FAIL: ctors expected output 'ctor' then 'dtor', got '$OUT'" >&2
            exit 1
        fi
        echo "PASS: ctors ran — the constructors ran in priority order before main, the destructor at exit"
    else
        echo "SKIP: ctors not run here ($_skip_note) — build+structure verified"
    fi
    run_dyn comm
    if [ "$RAN" = 1 ]; then
        if [ "$CODE" != 42 ]; then
            echo "FAIL: comm expected exit 42 (the common w over the weak 5), got $CODE" >&2
            exit 1
        fi
        echo "PASS: comm ran — the merged commons were writable, and the common beat the weak w"
    else
        echo "SKIP: comm not run here ($_skip_note) — build+structure verified"
    fi
    run_dyn optc
    if [ "$RAN" = 1 ]; then
        if [ "$CODE" != 42 ]; then
            echo "FAIL: optc expected exit 42 (getopt and main share optind), got $CODE" >&2
            exit 1
        fi
        echo "PASS: optc ran — libc's getopt updated the exported common optind"
    else
        echo "SKIP: optc not run here ($_skip_note) — build+structure verified"
    fi
    run_dyn optd
    if [ "$RAN" = 1 ]; then
        if [ "$CODE" != 42 ]; then
            echo "FAIL: optd expected exit 42 (getopt and main share the defined optind), got $CODE" >&2
            exit 1
        fi
        echo "PASS: optd ran — libc's getopt updated the program's exported optind definition"
    else
        echo "SKIP: optd not run here ($_skip_note) — build+structure verified"
    fi
    run_dyn mymalloc
    if [ "$RAN" = 1 ]; then
        if [ "$CODE" != 42 ]; then
            echo "FAIL: mymalloc expected exit 42 (strdup used the program's malloc), got $CODE" >&2
            exit 1
        fi
        echo "PASS: mymalloc ran — libc's strdup allocated through the program's exported malloc"
    else
        echo "SKIP: mymalloc not run here ($_skip_note) — build+structure verified"
    fi
fi

echo "ALL PASS: bnld dynamic ELF linking (aarch64)"
