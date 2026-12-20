#!/bin/sh
# e2e/bnld-tls-linux.sh — End-to-end proof that bnld links C `__thread` variables into RUNNABLE
# x86-64, aarch64 and arm32 Linux executables -- static and dynamic, arm32 static only (bnld
# links no dynamic arm32 program) -- reached by local-exec and by initial-exec code.  clang
# compiles tls.c (five thread-local variables: two initialized in
# .tdata, three in .tbss, one aligned to 32) with -ftls-model=local-exec; check() exits 42 only
# if each variable starts with its initial value, the aligned one is aligned, and writes read
# back.  tlsdefs.c defines the same variables and tlsuse.c has the same check() over them as
# `extern __thread` (e without its alignment, so the check of it stays), which clang reaches by
# initial-exec (its default for a declaration, even without -fpic): bnld rewrites those loads of
# a GOT slot into local-exec.  On aarch64 tlsuse.c is also built in the tiny code model, whose
# initial-exec loads are literal loads, which reach a GOT slot bnld fills with the offset, as
# every arm32 initial-exec load does.  On x86-64 tlsuse.c is also built with -fpic (with and
# without -fno-plt), whose general-dynamic sequences bnld rewrites into local-exec, or initial-exec
# for the library's, and tls.c with -fpic -fvisibility=hidden, whose local-dynamic sequence it
# rewrites into a load of the thread pointer; a static link of those defines no __tls_get_addr.
# Both are built with -mtls-dialect=gnu2 too, whose TLS descriptor sequences bnld rewrites the
# same ways, tls.c's reaching its variables from _TLS_MODULE_BASE_, which bnld defines.
# On aarch64 both are built with -fpic too, whose TLS descriptor sequences (clang's only
# general- and local-dynamic code there) bnld rewrites into local-exec, or initial-exec for the
# library's.  And a bnas object reaches tlsdefs.c's a and e by GNU as's local-dynamic sequences
# (small and tiny) with DTPREL offsets, and through _TLS_MODULE_BASE_, which no compiler writes
# on aarch64; bnld rewrites them as GNU ld does but for the block's aligned start, 32 past the
# thread pointer here (e aligned to 32; GNU ld adds 16 whatever the alignment), and tlsldcheck.c's
# check() compares what they reach with a's and e's addresses (11 .. 13 when one differs).
# Another reaches a and e, and tlsgdcheck.c's own m, by GNU as's general-dynamic sequences (small
# -- GCC's -mtls-dialect=trad code -- and tiny, and the MOVW form for m), which bnld rewrites as GNU
# ld does: into local-exec for the program's own variables and, linked with libtlsdefs.so, into
# loads of a's and e's GOT slots; tlsgdcheck.c's check() compares what they reach with the
# variables' addresses (14 .. 16 when one differs).
# And another reaches a and e, and tlsdesccheck.c's own n, by GNU as's tiny- and large-model TLS
# descriptor sequences (the large model's from _GLOBAL_OFFSET_TABLE_'s address), which no compiler
# writes; bnld rewrites them as GNU ld does: into local-exec for the program's own variables and,
# linked with libtlsdefs.so, into loads of a's and e's GOT slots; tlsdesccheck.c's check()
# compares what they reach with the variables' addresses (17 .. 20 when one differs).
# On arm32 tlsuse.c is also built with -fpic and tls.c with -fpic -fvisibility=hidden, whose
# general-dynamic sequences (clang's only general- and local-dynamic code there) neither lld nor
# GNU ld rewrites: bnld fills each variable's GOT pair (module 1, its offset in the block) and the
# calls stay, so rt.c defines __tls_get_addr there, as a static program's C runtime does (9 when
# it is passed a module other than 1).  And a bnas object reaches a and e by GCC's local-dynamic
# sequences (TLSLDM, then TLSLDO), ld_base_e's pair named by e, the others' by a -- one pair, which
# bnld fills with module 1 and offset 0 -- and tlsldcheck.c's check() compares what they reach
# with a's and e's addresses (11 .. 13).  And a bnas object reaches a and e, and a variable of its
# own, by GCC's TLS descriptor calls (`bl x(tlscall)`, and a BLX) and GNU as's open-coded one
# (`.tlsdescseq`), and a Thumb object, which clang assembles (bnas writes no Thumb), by Thumb
# calls; lld links none of them, and bnld rewrites them all into local-exec, as GNU ld does a local
# symbol's; tlsdesc32check.c's check() compares what they reach with the variables' addresses
# (21 .. 25 when one differs).
# An arm32 link must load at 0x10000, lld's and GNU ld's arm32 base, and its e_flags say EABI 5,
# hard-float.
#   * static  — a freestanding program: rt.c finds the PT_TLS header through the auxiliary
#               vector's AT_PHDR, copies the template into a block and points the thread pointer
#               at it as the ABI places it (x86-64: the block ends at the thread pointer, whose
#               first word points at itself; aarch64 / arm32: the block follows a 16- / 8-byte
#               control block), then calls check().
#   * dynamic — linked against libc.so.6; ld.so sets the thread pointer up from PT_TLS before
#               _start calls check() and passes its result to exit.
#   * library — tlsdefs.c built into a shared library, libtlsdefs.so (by clang and ld.lld), and
#               tlsuse.c's initial-exec loads of its variables (on aarch64 the tiny build's
#               literal loads too), which keep their loads of GOT slots ld.so fills with the
#               offsets from the thread pointer; run with the library's directory as
#               LD_LIBRARY_PATH.  Without ld.lld these SKIP.
#   * scripted — static programs (local-exec, initial-exec, and on aarch64 the tiny build's GOT
#               slots) laid out by a scripted layout (bnld -driver): drivers/staticelf.bn on
#               x86-64 and aarch64, which places the template as Link does, and on arm32 a
#               driver of the script's own, loading at 0x10000; rt.c finds PT_TLS as above.
# Each link is checked to have a PT_TLS header -- one using a library's thread-local storage
# alone to have none -- whether or not the program can run here.
#
# Runs need a Linux environment for each arch: native on a Linux host of that arch, else via
# Docker (debian:stable-slim) on a Linux CI lane or with BINATE_E2E_DOCKER=1 locally; otherwise
# the run SKIPs, as do the dynamic links without the arch's libc.so.6 to read
# (scripts/lib/linux-libc-sysroot.sh).  Without clang the whole script SKIPs.
#
# Exit 0 on pass (including skips); non-zero on any failure.

set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BINATE_DIR="$(dirname "$SCRIPT_DIR")"
if [ ! -d "$BINATE_DIR/pkg" ]; then
    echo "FAIL: not a binate repo: $BINATE_DIR" >&2
    exit 1
fi
if ! command -v clang > /dev/null 2>&1; then
    echo "SKIP: bnld thread-local storage needs clang to compile its C objects"
    exit 0
fi

TMP="$(mktemp -d "${TMPDIR:-/tmp}/binate_e2e_bnld_tls.XXXXXX")"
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
. "$BINATE_DIR/scripts/lib/linux-libc-sysroot.sh"
IFACE_DIRS="$("$BINATE_DIR/scripts/binate-paths.sh" --iface --base "$BINATE_DIR")"
IMPL_DIRS="$("$BINATE_DIR/scripts/binate-paths.sh" --impl --base "$BINATE_DIR")"
STATICELF="$BINATE_DIR/drivers/staticelf.bn"
# A driver laying out a static arm32 Linux executable: the read-only group at 0x11000 (the
# headers in the page below, so the image loads at 0x10000), then on a fresh page the
# thread-local template -- .tdata, then .tbss -- and .data (with the GOT) and .bss.
cat > "$TMP/scriptarm32.bn" <<'EOF'
package "driver"

import "pkg/binate/buf"
import "pkg/binate/link"

// Drive lays objs out as a static arm32 Linux executable at out.
func Drive(objs @[]@[]char, out @[]char, target @[]char) @[]char {
	var inputs @[]@link.InputObject = make_slice(@link.InputObject, len(objs))
	for i := 0; i < len(objs); i++ {
		obj, err := link.ReadObject(objs[i])
		if len(err) != 0 { return buf.Concat("scriptarm32: read: ", err) }
		inputs[i] = obj
	}
	var b @link.LayoutBuilder = link.NewLayout(link.EM_ARM)
	b.SetInputs(inputs)
	b.SetDot(0x11000)
	_ = b.BeginSection(".text", link.SF_READ | link.SF_EXEC)
	b.Place("*(.text*)", false)
	b.EndSection()
	_ = b.BeginSection(".rodata", link.SF_READ)
	b.Place("*(.rodata*)", false)
	b.EndSection()
	b.AlignDot(0x1000)
	_ = b.BeginSection(".tdata", link.SF_READ | link.SF_WRITE | link.SF_TLS)
	b.Place("*(.tdata*)", false)
	b.EndSection()
	_ = b.BeginSection(".tbss", link.SF_READ | link.SF_WRITE | link.SF_TLS)
	b.Place("*(.tbss*)", false)
	b.EndSection()
	_ = b.BeginSection(".data", link.SF_READ | link.SF_WRITE)
	b.Place("*(.data*)", false)
	b.Place("*(.got*)", false)
	b.EndSection()
	_ = b.BeginSection(".bss", link.SF_READ | link.SF_WRITE)
	b.Place("*(.bss*)", false)
	b.Place("*(COMMON)", false)
	b.EndSection()
	b.SetEntry("_start")
	var ferr @[]readonly char = b.Finish()
	if len(ferr) != 0 { return buf.Concat("scriptarm32: finish: ", ferr) }
	var eerr @[]readonly char = b.EmitElf(out)
	if len(eerr) != 0 { return buf.Concat("scriptarm32: emit: ", eerr) }
	return buf.CopyStr("")
}
EOF

cat > "$TMP/tlsdefs.c" <<'EOF'
__thread int a = 42;
__thread char b = 7;
__thread long long c;
__thread int d[3];
__thread int e __attribute__((aligned(32)));
EOF
cat > "$TMP/check.c" <<'EOF'

/* 0 when each variable starts with its initial value, e is aligned, and writes read back. */
int check(void) {
    if (a != 42 || b != 7 || c != 0 || d[2] != 0 || e != 0) return 1;
    if (((unsigned long)&e & 31) != 0) return 2;
    a += 1;
    c = 5;
    d[2] = 9;
    e = 3;
    if (a != 43 || b != 7 || c != 5 || d[2] != 9 || e != 3) return 3;
    return 0;
}
EOF
cat "$TMP/tlsdefs.c" "$TMP/check.c" > "$TMP/tls.c"
cat - "$TMP/check.c" > "$TMP/tlsuse.c" <<'EOF'
extern __thread int a;
extern __thread char b;
extern __thread long long c;
extern __thread int d[3];
extern __thread int e;
EOF
cp "$TMP/tlsuse.c" "$TMP/tlsusetiny.c"
cp "$TMP/tlsuse.c" "$TMP/tlsusepic.c"
cp "$TMP/tlsuse.c" "$TMP/tlsusenoplt.c"
cp "$TMP/tls.c" "$TMP/tlspic.c"
cp "$TMP/tlsuse.c" "$TMP/tlsusedesc.c"
cp "$TMP/tls.c" "$TMP/tlsdesc.c"
cat > "$TMP/tlsldcheck.c" <<'EOF'
extern __thread int a;
extern __thread int e;
int *ld_a(void);
int *ld_e(void);
int *ld_base_e(void);

/* 0 when the local-dynamic sequences reach a and e where initial-exec does. */
int check(void) {
    if (ld_a() != &a || *ld_a() != 42) return 11;
    if (ld_e() != &e) return 12;
    if (ld_base_e() != &e) return 13;
    return 0;
}
EOF
cat > "$TMP/tlsgdcheck.c" <<'EOF'
extern __thread int a;
extern __thread int e;
__thread int m = 77;
int *gd_a(void);
int *gd_e(void);
int *gd_m(void);

/* 0 when the general-dynamic sequences reach a, e and m where initial- and local-exec do. */
int check(void) {
    if (gd_a() != &a || *gd_a() != 42) return 14;
    if (gd_e() != &e) return 15;
    if (gd_m() != &m || *gd_m() != 77) return 16;
    return 0;
}
EOF
cat > "$TMP/tlsdesccheck.c" <<'EOF'
extern __thread int a;
extern __thread int e;
__thread int n = 88;
int *dt_a(void);
int *dl_e(void);
int *dt_n(void);
int *dl_n(void);

/* 0 when the tiny- and large-model descriptor sequences reach a, e and n where initial- and
   local-exec do. */
int check(void) {
    if (dt_a() != &a || *dt_a() != 42) return 17;
    if (dl_e() != &e) return 18;
    if (dt_n() != &n || *dt_n() != 88) return 19;
    if (dl_n() != &n) return 20;
    return 0;
}
EOF
cat > "$TMP/tlsdesc32check.c" <<'EOF'
extern __thread int a;
extern __thread int e;
int *dd_a(void);
int *ds_e(void);
int *dd_m(void);
int *dt_a(void);
int *dt_e(void);
/* 0 when the arm32 descriptor calls reach a, e and their object's own m (77). */
int check(void) {
    if (dd_a() != &a || *dd_a() != 42) return 21;
    if (ds_e() != &e) return 22;
    if (*dd_m() != 77) return 23;
    if (dt_a() != &a) return 24;
    if (dt_e() != &e) return 25;
    return 0;
}
EOF
cat > "$TMP/rt.c" <<'EOF'
typedef unsigned long u64;
void set_tp(u64 tp);
int check(void);
static unsigned char area[512] __attribute__((aligned(64)));
#if defined(__arm__)
static volatile unsigned char *tls_block; /* module 1's block, the program's */
static int tls_bad_module;

/* __tls_get_addr for general- and local-dynamic code: ti holds a module index, 1 being a static
   program's only module, and an offset in that module's block. */
void *__tls_get_addr(u64 *ti) {
    if (ti[0] != 1) tls_bad_module = 1;
    return (void *)(tls_block + ti[1]);
}
#endif

/* cstart sets the thread pointer up from PT_TLS (sp is the initial stack: argc, argv, envp,
   the auxiliary vector) and returns 42 when check() passes. */
int cstart(u64 *sp) {
    u64 *p = sp + 1 + sp[0] + 1;
    while (*p) p++;
    p++;
    u64 phdr = 0, phnum = 0;
    for (; p[0]; p += 2) {
        if (p[0] == 3) phdr = p[1];
        if (p[0] == 5) phnum = p[1];
    }
    u64 vaddr = 0, filesz = 0, memsz = 0, align = 0;
#if defined(__arm__)
    const u64 phent = 32, at_align = 7, tcb = 8; /* Elf32_Phdr; u64 is a 32-bit word here */
#else
    const u64 phent = 56, at_align = 6, tcb = 16;
#endif
    for (u64 i = 0; i < phnum; i++) {
        volatile u64 *ph = (volatile u64 *)(phdr + phent * i);
        if ((ph[0] & 0xffffffff) != 7) continue;
        vaddr = ph[2];
        filesz = ph[4];
        memsz = ph[5];
        align = ph[at_align];
    }
    if (align == 0 || align > 64) return 10;
    volatile unsigned char *blk = area;
#if defined(__x86_64__)
    u64 tp = (u64)area + ((memsz + align - 1) & ~(align - 1));
    *(volatile u64 *)tp = tp; /* %fs:0 reads the thread pointer itself */
#else
    u64 tp = (u64)area;
    blk = area + ((tcb + align - 1) & ~(align - 1));
#endif
    volatile unsigned char *src = (volatile unsigned char *)vaddr;
    for (u64 i = 0; i < memsz; i++) blk[i] = i < filesz ? src[i] : 0;
    set_tp(tp);
#if defined(__arm__)
    tls_block = blk;
    int r = check();
    if (tls_bad_module) return 9;
#else
    int r = check();
#endif
    return r == 0 ? 42 : r;
}
EOF

# has_pt_tls <path>: whether the ELF file (ELF64, or ELF32 by its class byte) has a PT_TLS (7)
# program header.
has_pt_tls() {
    if [ "$(od -An -tu1 -j4 -N1 "$1" | tr -d ' ')" = 1 ]; then
        _phoff="$(od -An -tu4 -j28 -N4 "$1" | tr -d ' ')"
        _phnum="$(od -An -tu2 -j44 -N2 "$1" | tr -d ' ')"
        _phent=32
    else
        _phoff="$(od -An -tu8 -j32 -N8 "$1" | tr -d ' ')"
        _phnum="$(od -An -tu2 -j56 -N2 "$1" | tr -d ' ')"
        _phent=56
    fi
    _i=0
    while [ "$_i" -lt "$_phnum" ]; do
        _t="$(od -An -tu4 -j$((_phoff + _i * _phent)) -N4 "$1" | tr -d ' ')"
        [ "$_t" = 7 ] && return 0
        _i=$((_i + 1))
    done
    return 1
}

# load_vaddr32 <path>: the p_vaddr of the ELF32 file's first PT_LOAD (1) program header, in
# decimal, or nothing.
load_vaddr32() {
    _phoff="$(od -An -tu4 -j28 -N4 "$1" | tr -d ' ')"
    _phnum="$(od -An -tu2 -j44 -N2 "$1" | tr -d ' ')"
    _i=0
    while [ "$_i" -lt "$_phnum" ]; do
        _p=$((_phoff + _i * 32))
        if [ "$(od -An -tu4 -j$_p -N4 "$1" | tr -d ' ')" = 1 ]; then
            od -An -tu4 -j$((_p + 8)) -N4 "$1" | tr -d ' '
            return 0
        fi
        _i=$((_i + 1))
    done
}

# cc_obj <arch-triple> <name> [<flag>...]: compile $TMP/<name>.c for the triple to
# $TMP/<name>-<triple>.o, with the flags.
cc_obj() {
    _t="$1"
    _n="$2"
    shift 2
    if ! clang -c -O1 -fno-pic -ffreestanding -fno-builtin -fno-stack-protector \
            -fno-asynchronous-unwind-tables -target "$_t" "$@" \
            -o "$TMP/$_n-$_t.o" "$TMP/$_n.c" > "$TMP/$_n-$_t.cc.log" 2>&1; then
        echo "FAIL: clang could not compile $_n.c for $_t" >&2
        cat "$TMP/$_n-$_t.cc.log" >&2
        exit 1
    fi
}

# asm_obj <bnas-target> <name>: assemble stdin with bnas to $TMP/<name>.o.
asm_obj() {
    cat > "$TMP/$2.s"
    if ! "$BNAS" -target "$1" -o "$TMP/$2.o" "$TMP/$2.s" > "$TMP/$2.asm.log" 2>&1; then
        echo "FAIL: bnas could not assemble $2" >&2
        cat "$TMP/$2.asm.log" >&2
        exit 1
    fi
}

# link_exe <name> <bnld args...>: link with bnld to $TMP/<name>, which must have a PT_TLS header.
link_exe() {
    _name="$1"
    shift
    if ! "$BNLD" -o "$TMP/$_name" "$@" > "$TMP/$_name.link.log" 2>&1; then
        echo "FAIL: bnld could not link $_name" >&2
        cat "$TMP/$_name.link.log" >&2
        exit 1
    fi
    if ! has_pt_tls "$TMP/$_name"; then
        echo "FAIL: $_name has no PT_TLS header" >&2
        exit 1
    fi
}

# link_lib_exe <name> <bnld args...>: link with bnld to $TMP/<name>, which uses a shared
# library's thread-local storage alone and so must have no PT_TLS header.
link_lib_exe() {
    _name="$1"
    shift
    if ! "$BNLD" -o "$TMP/$_name" "$@" > "$TMP/$_name.link.log" 2>&1; then
        echo "FAIL: bnld could not link $_name" >&2
        cat "$TMP/$_name.link.log" >&2
        exit 1
    fi
    if has_pt_tls "$TMP/$_name"; then
        echo "FAIL: $_name has a PT_TLS header, with no thread-local storage of its own" >&2
        exit 1
    fi
}

# so_lib <arch-triple> <dir>: build tlsdefs.c for the triple into the shared library
# $TMP/<dir>/libtlsdefs.so (SONAME libtlsdefs.so) with clang and ld.lld.  Returns 1 (the
# library's runs SKIP) without ld.lld; a failed build FAILs.
so_lib() {
    command -v ld.lld > /dev/null 2>&1 || return 1
    mkdir -p "$TMP/$2"
    if ! clang -target "$1" -O1 -fPIC -shared -nostdlib -fuse-ld=lld -Wl,-soname,libtlsdefs.so \
            -o "$TMP/$2/libtlsdefs.so" "$TMP/tlsdefs.c" > "$TMP/$2.so.log" 2>&1; then
        echo "FAIL: clang could not build libtlsdefs.so for $1" >&2
        cat "$TMP/$2.so.log" >&2
        exit 1
    fi
}

# can_run <arch> <platform> <loader>: sets RUN_KIND to native (a Linux host of uname -m arch,
# or one with the arch's dynamic loader), docker (where Docker may be used and runs the
# platform) or "" (the runs SKIP).
can_run() {
    RUN_KIND=""
    if [ "$(uname -s)" = Linux ] && { [ "$(uname -m)" = "$1" ] || [ -e "$3" ]; }; then
        RUN_KIND=native
        return
    fi
    _want=0
    if [ -n "${CI:-}" ] && [ "$(uname -s)" = Linux ]; then _want=1; fi
    if [ "${BINATE_E2E_DOCKER:-0}" = 1 ]; then _want=1; fi
    if [ "$_want" = 1 ] && command -v docker > /dev/null 2>&1 && docker info > /dev/null 2>&1 \
            && docker run --rm --platform "$2" debian:stable-slim true > /dev/null 2>&1; then
        RUN_KIND=docker
    fi
}

# run_check <name> <platform> [<dir>]: run $TMP/<name> (RUN_KIND), which must exit 42, with
# $TMP/<dir> as LD_LIBRARY_PATH when given.  A Docker daemon (125) or mount (127) error is the
# environment's, and SKIPs.
run_check() {
    if [ -z "$RUN_KIND" ]; then
        echo "SKIP: running $1 needs a Linux host of its arch, or BINATE_E2E_DOCKER=1 for Docker"
        return
    fi
    if [ "$RUN_KIND" = native ]; then
        if [ -n "${3:-}" ]; then
            LD_LIBRARY_PATH="$TMP/$3" "$TMP/$1" > /dev/null
        else
            "$TMP/$1" > /dev/null
        fi
        _code=$?
    else
        if [ -n "${3:-}" ]; then
            docker run --rm --platform "$2" -e LD_LIBRARY_PATH="/w/$3" -v "$TMP:/w" \
                    debian:stable-slim "/w/$1" > /dev/null
        else
            docker run --rm --platform "$2" -v "$TMP:/w" debian:stable-slim "/w/$1" > /dev/null
        fi
        _code=$?
        case "$_code" in
            125 | 127) echo "SKIP: Docker could not run $1 (exit $_code)"; return ;;
        esac
    fi
    if [ "$_code" != 42 ]; then
        echo "FAIL: $1 exited $_code, not 42 (1: an initial value, 2: alignment, 3: a write," \
                "9: a module index other than 1, 10: no PT_TLS, 11 .. 13: a local-dynamic" \
                "address, 14 .. 16: a general-dynamic one, 17 .. 20: a tiny- or large-model" \
                "descriptor one, 21 .. 25: an arm32 descriptor one)" >&2
        exit 1
    fi
    echo "PASS: $1 runs (its thread-local variables start right, aligned, and keep writes)"
}

# ----- x86-64 -----
cc_obj x86_64-linux-gnu tls -ftls-model=local-exec
cc_obj x86_64-linux-gnu tlsdefs
cc_obj x86_64-linux-gnu tlsuse
cc_obj x86_64-linux-gnu tlsusepic -fPIC
cc_obj x86_64-linux-gnu tlsusenoplt -fPIC -fno-plt
cc_obj x86_64-linux-gnu tlspic -fPIC -fvisibility=hidden
# clang takes -mtls-dialect=gnu2 for x86-64 from clang 19; an older one SKIPs the descriptor links.
if clang -target x86_64-linux-gnu -fPIC -mtls-dialect=gnu2 -c -o "$TMP/gnu2.o" -x c /dev/null \
        > /dev/null 2>&1; then
    GNU2=1
    cc_obj x86_64-linux-gnu tlsusedesc -fPIC -mtls-dialect=gnu2
    cc_obj x86_64-linux-gnu tlsdesc -fPIC -fvisibility=hidden -mtls-dialect=gnu2
else
    GNU2=0
fi
cc_obj x86_64-linux-gnu rt
asm_obj linux-x64 start_x64 <<'EOF'
.section text
.global _start
.global cstart
.global set_tp
_start:
	mov rdi, rsp
	and rsp, -16
	call cstart
	mov edi, eax
	mov eax, 60
	syscall
set_tp:
	mov rsi, rdi
	mov edi, 0x1002
	mov eax, 158
	syscall
	ret
EOF
asm_obj linux-x64 dynstart_x64 <<'EOF'
.section text
.global _start
.global check
.global exit
_start:
	and rsp, -16
	call check
	mov edi, 42
	test eax, eax
	cmovne edi, eax
	call exit
EOF
link_exe tls_static_x64 -target linux-x64 "$TMP/start_x64.o" "$TMP/rt-x86_64-linux-gnu.o" \
        "$TMP/tls-x86_64-linux-gnu.o"
echo "PASS: tls_static_x64 links to a static x86-64 ELF with a PT_TLS header"
link_exe tlsie_static_x64 -target linux-x64 "$TMP/start_x64.o" "$TMP/rt-x86_64-linux-gnu.o" \
        "$TMP/tlsuse-x86_64-linux-gnu.o" "$TMP/tlsdefs-x86_64-linux-gnu.o"
echo "PASS: tlsie_static_x64 (initial-exec) links to a static x86-64 ELF with a PT_TLS header"
for _n in tlsusepic tlsusenoplt; do
    link_exe ${_n}_static_x64 -target linux-x64 "$TMP/start_x64.o" "$TMP/rt-x86_64-linux-gnu.o" \
            "$TMP/$_n-x86_64-linux-gnu.o" "$TMP/tlsdefs-x86_64-linux-gnu.o"
    echo "PASS: ${_n}_static_x64 (general-dynamic) links to a static x86-64 ELF"
done
link_exe tlspic_static_x64 -target linux-x64 "$TMP/start_x64.o" "$TMP/rt-x86_64-linux-gnu.o" \
        "$TMP/tlspic-x86_64-linux-gnu.o"
echo "PASS: tlspic_static_x64 (local-dynamic) links to a static x86-64 ELF"
if [ "$GNU2" = 1 ]; then
    link_exe tlsusedesc_static_x64 -target linux-x64 "$TMP/start_x64.o" \
            "$TMP/rt-x86_64-linux-gnu.o" "$TMP/tlsusedesc-x86_64-linux-gnu.o" \
            "$TMP/tlsdefs-x86_64-linux-gnu.o"
    echo "PASS: tlsusedesc_static_x64 (TLS descriptors) links to a static x86-64 ELF"
    link_exe tlsdesc_static_x64 -target linux-x64 "$TMP/start_x64.o" "$TMP/rt-x86_64-linux-gnu.o" \
            "$TMP/tlsdesc-x86_64-linux-gnu.o"
    echo "PASS: tlsdesc_static_x64 (TLS descriptors of the module base) links (x86-64)"
else
    echo "SKIP: tlsusedesc_static_x64 and tlsdesc_static_x64 need clang 19's -mtls-dialect=gnu2"
fi
link_exe tls_script_x64 -driver "$STATICELF" -I "$IFACE_DIRS" --impl-path "$IMPL_DIRS" \
        -target linux-x64 "$TMP/start_x64.o" "$TMP/rt-x86_64-linux-gnu.o" \
        "$TMP/tls-x86_64-linux-gnu.o"
echo "PASS: tls_script_x64 (drivers/staticelf.bn) links to a static x86-64 ELF with PT_TLS"
link_exe tlsie_script_x64 -driver "$STATICELF" -I "$IFACE_DIRS" --impl-path "$IMPL_DIRS" \
        -target linux-x64 "$TMP/start_x64.o" "$TMP/rt-x86_64-linux-gnu.o" \
        "$TMP/tlsuse-x86_64-linux-gnu.o" "$TMP/tlsdefs-x86_64-linux-gnu.o"
echo "PASS: tlsie_script_x64 (drivers/staticelf.bn, initial-exec) links to a static x86-64 ELF"
can_run x86_64 linux/amd64 /lib64/ld-linux-x86-64.so.2
run_check tls_static_x64 linux/amd64
run_check tlsie_static_x64 linux/amd64
run_check tlsusepic_static_x64 linux/amd64
run_check tlsusenoplt_static_x64 linux/amd64
run_check tlspic_static_x64 linux/amd64
if [ "$GNU2" = 1 ]; then
    run_check tlsusedesc_static_x64 linux/amd64
    run_check tlsdesc_static_x64 linux/amd64
fi
run_check tls_script_x64 linux/amd64
run_check tlsie_script_x64 linux/amd64
if SYSROOT="$(linux_libc_sysroot x86_64 "$TMP/sysroot_x64")"; then
    link_exe tls_dyn_x64 -target linux-x64 -dynamic --sysroot "$SYSROOT" "$TMP/dynstart_x64.o" \
            "$TMP/tls-x86_64-linux-gnu.o"
    echo "PASS: tls_dyn_x64 links to a dynamic x86-64 ELF with a PT_TLS header"
    run_check tls_dyn_x64 linux/amd64
    link_exe tlsie_dyn_x64 -target linux-x64 -dynamic --sysroot "$SYSROOT" "$TMP/dynstart_x64.o" \
            "$TMP/tlsuse-x86_64-linux-gnu.o" "$TMP/tlsdefs-x86_64-linux-gnu.o"
    echo "PASS: tlsie_dyn_x64 (initial-exec) links to a dynamic x86-64 ELF with a PT_TLS header"
    run_check tlsie_dyn_x64 linux/amd64
    link_exe tlsgd_dyn_x64 -target linux-x64 -dynamic --sysroot "$SYSROOT" "$TMP/dynstart_x64.o" \
            "$TMP/tlsusepic-x86_64-linux-gnu.o" "$TMP/tlsdefs-x86_64-linux-gnu.o"
    echo "PASS: tlsgd_dyn_x64 (general-dynamic) links to a dynamic x86-64 ELF with a PT_TLS header"
    run_check tlsgd_dyn_x64 linux/amd64
    link_exe tlsld_dyn_x64 -target linux-x64 -dynamic --sysroot "$SYSROOT" "$TMP/dynstart_x64.o" \
            "$TMP/tlspic-x86_64-linux-gnu.o"
    echo "PASS: tlsld_dyn_x64 (local-dynamic) links to a dynamic x86-64 ELF with a PT_TLS header"
    run_check tlsld_dyn_x64 linux/amd64
    if [ "$GNU2" = 1 ]; then
        link_exe tlsdescgd_dyn_x64 -target linux-x64 -dynamic --sysroot "$SYSROOT" \
                "$TMP/dynstart_x64.o" "$TMP/tlsusedesc-x86_64-linux-gnu.o" \
                "$TMP/tlsdefs-x86_64-linux-gnu.o"
        echo "PASS: tlsdescgd_dyn_x64 (TLS descriptors) links to a dynamic x86-64 ELF"
        run_check tlsdescgd_dyn_x64 linux/amd64
        link_exe tlsdescld_dyn_x64 -target linux-x64 -dynamic --sysroot "$SYSROOT" \
                "$TMP/dynstart_x64.o" "$TMP/tlsdesc-x86_64-linux-gnu.o"
        echo "PASS: tlsdescld_dyn_x64 (TLS descriptors of the module base) links (x86-64)"
        run_check tlsdescld_dyn_x64 linux/amd64
    fi
    if so_lib x86_64-linux-gnu lib_x64; then
        link_lib_exe tlslib_dyn_x64 -target linux-x64 -dynamic --sysroot "$SYSROOT" \
                -L "$TMP/lib_x64" -ltlsdefs "$TMP/dynstart_x64.o" "$TMP/tlsuse-x86_64-linux-gnu.o"
        echo "PASS: tlslib_dyn_x64 (initial-exec of a library's variables) links (x86-64)"
        run_check tlslib_dyn_x64 linux/amd64 lib_x64
        link_lib_exe tlsgdlib_dyn_x64 -target linux-x64 -dynamic --sysroot "$SYSROOT" \
                -L "$TMP/lib_x64" -ltlsdefs "$TMP/dynstart_x64.o" \
                "$TMP/tlsusepic-x86_64-linux-gnu.o"
        echo "PASS: tlsgdlib_dyn_x64 (general-dynamic of a library's variables) links (x86-64)"
        run_check tlsgdlib_dyn_x64 linux/amd64 lib_x64
        if [ "$GNU2" = 1 ]; then
            link_lib_exe tlsdesclib_dyn_x64 -target linux-x64 -dynamic --sysroot "$SYSROOT" \
                    -L "$TMP/lib_x64" -ltlsdefs "$TMP/dynstart_x64.o" \
                    "$TMP/tlsusedesc-x86_64-linux-gnu.o"
            echo "PASS: tlsdesclib_dyn_x64 (TLS descriptors of a library's variables) links"
            run_check tlsdesclib_dyn_x64 linux/amd64 lib_x64
        fi
    else
        echo "SKIP: tlslib_dyn_x64 needs ld.lld to build libtlsdefs.so"
    fi
else
    echo "SKIP: tls_dyn_x64 needs an x86-64 libc.so.6 to read (an x86-64 Linux host, or Docker)"
fi

# ----- aarch64 -----
cc_obj aarch64-linux-gnu tls -ftls-model=local-exec
cc_obj aarch64-linux-gnu tlsdefs
cc_obj aarch64-linux-gnu tlsuse
cc_obj aarch64-linux-gnu tlsusetiny -mcmodel=tiny
cc_obj aarch64-linux-gnu tlsusepic -fPIC
cc_obj aarch64-linux-gnu tlspic -fPIC -fvisibility=hidden
cc_obj aarch64-linux-gnu tlsldcheck
cc_obj aarch64-linux-gnu tlsgdcheck
cc_obj aarch64-linux-gnu tlsdesccheck
cc_obj aarch64-linux-gnu rt
asm_obj linux-aarch64 start_a64 <<'EOF'
.section text
.global _start
.global cstart
.global set_tp
_start:
	mov x0, sp
	bl cstart
	mov x8, #93
	svc #0
set_tp:
	msr tpidr_el0, x0
	ret
EOF
asm_obj linux-aarch64 dynstart_a64 <<'EOF'
.section text
.global _start
.global check
.global exit
_start:
	bl check
	mov w1, #42
	cmp w0, #0
	csel w0, w1, w0, eq
	bl exit
EOF
asm_obj linux-aarch64 tlsld_a64 <<'EOF'
.section text
.global ld_a
.global ld_e
.global ld_base_e
ld_a:
	stp x29, x30, [sp, #-16]!
	adrp x0, :tlsldm:a
	add x0, x0, :tlsldm_lo12_nc:a
	bl __tls_get_addr
	nop
	add x0, x0, :dtprel_hi12:a
	add x0, x0, :dtprel_lo12_nc:a
	ldp x29, x30, [sp], #16
	ret
ld_e:
	stp x29, x30, [sp, #-16]!
	adr x0, :tlsldm:e
	bl __tls_get_addr
	nop
	movz x1, :dtprel_g1:e
	movk x1, :dtprel_g0_nc:e
	add x0, x0, x1
	ldp x29, x30, [sp], #16
	ret
ld_base_e:
	stp x29, x30, [sp, #-16]!
	adrp x0, :tlsdesc:_TLS_MODULE_BASE_
	ldr x1, [x0, :tlsdesc_lo12:_TLS_MODULE_BASE_]
	add x0, x0, :tlsdesc_lo12:_TLS_MODULE_BASE_
	.tlsdesccall _TLS_MODULE_BASE_
	blr x1
	mrs x1, tpidr_el0
	add x0, x1, x0
	add x0, x0, :dtprel_hi12:e
	add x0, x0, :dtprel_lo12_nc:e
	ldp x29, x30, [sp], #16
	ret
EOF
asm_obj linux-aarch64 tlsgd_a64 <<'EOF'
.section text
.global gd_a
.global gd_e
.global gd_m
gd_a:
	stp x29, x30, [sp, #-16]!
	adrp x0, :tlsgd:a
	add x0, x0, :tlsgd_lo12:a
	bl __tls_get_addr
	nop
	ldp x29, x30, [sp], #16
	ret
gd_e:
	stp x29, x30, [sp, #-16]!
	adr x0, :tlsgd:e
	bl __tls_get_addr
	nop
	ldp x29, x30, [sp], #16
	ret
gd_m:
	stp x29, x30, [sp, #-16]!
	movz x0, :tlsgd_g1:m
	movk x0, :tlsgd_g0_nc:m
	add x0, x0, x1
	bl __tls_get_addr
	nop
	ldp x29, x30, [sp], #16
	ret
EOF
asm_obj linux-aarch64 tlsdescm_a64 <<'EOF'
.section text
.global dt_a
.global dl_e
.global dt_n
.global dl_n
dt_a:
	stp x29, x30, [sp, #-16]!
	ldr x1, :tlsdesc:a
	adr x0, :tlsdesc:a
	.tlsdesccall a
	blr x1
	mrs x1, tpidr_el0
	add x0, x1, x0
	ldp x29, x30, [sp], #16
	ret
dl_e:
	stp x29, x30, [sp, #-16]!
	adrp x0, _GLOBAL_OFFSET_TABLE_
	add x0, x0, :lo12:_GLOBAL_OFFSET_TABLE_
	movz x1, :tlsdesc_off_g1:e
	movk x1, :tlsdesc_off_g0_nc:e
	.tlsdescldr e
	ldr x2, [x0, x1]
	.tlsdescadd e
	add x0, x0, x1
	.tlsdesccall e
	blr x2
	mrs x1, tpidr_el0
	add x0, x1, x0
	ldp x29, x30, [sp], #16
	ret
dt_n:
	stp x29, x30, [sp, #-16]!
	ldr x1, :tlsdesc:n
	adr x0, :tlsdesc:n
	.tlsdesccall n
	blr x1
	mrs x1, tpidr_el0
	add x0, x1, x0
	ldp x29, x30, [sp], #16
	ret
dl_n:
	stp x29, x30, [sp, #-16]!
	adrp x0, _GLOBAL_OFFSET_TABLE_
	add x0, x0, :lo12:_GLOBAL_OFFSET_TABLE_
	movz x1, :tlsdesc_off_g1:n
	movk x1, :tlsdesc_off_g0_nc:n
	.tlsdescldr n
	ldr x2, [x0, x1]
	.tlsdescadd n
	add x0, x0, x1
	.tlsdesccall n
	blr x2
	mrs x1, tpidr_el0
	add x0, x1, x0
	ldp x29, x30, [sp], #16
	ret
EOF
link_exe tls_static_a64 -target linux-aarch64 "$TMP/start_a64.o" "$TMP/rt-aarch64-linux-gnu.o" \
        "$TMP/tls-aarch64-linux-gnu.o"
echo "PASS: tls_static_a64 links to a static aarch64 ELF with a PT_TLS header"
link_exe tlsie_static_a64 -target linux-aarch64 "$TMP/start_a64.o" "$TMP/rt-aarch64-linux-gnu.o" \
        "$TMP/tlsuse-aarch64-linux-gnu.o" "$TMP/tlsdefs-aarch64-linux-gnu.o"
echo "PASS: tlsie_static_a64 (initial-exec) links to a static aarch64 ELF with a PT_TLS header"
link_exe tlsietiny_static_a64 -target linux-aarch64 "$TMP/start_a64.o" \
        "$TMP/rt-aarch64-linux-gnu.o" "$TMP/tlsusetiny-aarch64-linux-gnu.o" \
        "$TMP/tlsdefs-aarch64-linux-gnu.o"
echo "PASS: tlsietiny_static_a64 (initial-exec GOT slots) links to a static aarch64 ELF"
link_exe tlsdesc_static_a64 -target linux-aarch64 "$TMP/start_a64.o" "$TMP/rt-aarch64-linux-gnu.o" \
        "$TMP/tlsusepic-aarch64-linux-gnu.o" "$TMP/tlsdefs-aarch64-linux-gnu.o"
echo "PASS: tlsdesc_static_a64 (TLS descriptors) links to a static aarch64 ELF"
link_exe tlsdeschid_static_a64 -target linux-aarch64 "$TMP/start_a64.o" \
        "$TMP/rt-aarch64-linux-gnu.o" "$TMP/tlspic-aarch64-linux-gnu.o"
echo "PASS: tlsdeschid_static_a64 (TLS descriptors of hidden variables) links (aarch64)"
link_exe tlsld_static_a64 -target linux-aarch64 "$TMP/start_a64.o" "$TMP/rt-aarch64-linux-gnu.o" \
        "$TMP/tlsldcheck-aarch64-linux-gnu.o" "$TMP/tlsld_a64.o" "$TMP/tlsdefs-aarch64-linux-gnu.o"
echo "PASS: tlsld_static_a64 (GNU as's local-dynamic sequences) links to a static aarch64 ELF"
link_exe tlsgd_static_a64 -target linux-aarch64 "$TMP/start_a64.o" "$TMP/rt-aarch64-linux-gnu.o" \
        "$TMP/tlsgdcheck-aarch64-linux-gnu.o" "$TMP/tlsgd_a64.o" "$TMP/tlsdefs-aarch64-linux-gnu.o"
echo "PASS: tlsgd_static_a64 (GNU as's general-dynamic sequences) links to a static aarch64 ELF"
link_exe tlsdescm_static_a64 -target linux-aarch64 "$TMP/start_a64.o" \
        "$TMP/rt-aarch64-linux-gnu.o" "$TMP/tlsdesccheck-aarch64-linux-gnu.o" "$TMP/tlsdescm_a64.o" \
        "$TMP/tlsdefs-aarch64-linux-gnu.o"
echo "PASS: tlsdescm_static_a64 (GNU as's tiny- and large-model descriptors) links (aarch64)"
link_exe tls_script_a64 -driver "$STATICELF" -I "$IFACE_DIRS" --impl-path "$IMPL_DIRS" \
        -target linux-aarch64 "$TMP/start_a64.o" "$TMP/rt-aarch64-linux-gnu.o" \
        "$TMP/tls-aarch64-linux-gnu.o"
echo "PASS: tls_script_a64 (drivers/staticelf.bn) links to a static aarch64 ELF with PT_TLS"
link_exe tlsie_script_a64 -driver "$STATICELF" -I "$IFACE_DIRS" --impl-path "$IMPL_DIRS" \
        -target linux-aarch64 "$TMP/start_a64.o" "$TMP/rt-aarch64-linux-gnu.o" \
        "$TMP/tlsuse-aarch64-linux-gnu.o" "$TMP/tlsdefs-aarch64-linux-gnu.o"
echo "PASS: tlsie_script_a64 (drivers/staticelf.bn, initial-exec) links to a static aarch64 ELF"
link_exe tlsietiny_script_a64 -driver "$STATICELF" -I "$IFACE_DIRS" --impl-path "$IMPL_DIRS" \
        -target linux-aarch64 "$TMP/start_a64.o" "$TMP/rt-aarch64-linux-gnu.o" \
        "$TMP/tlsusetiny-aarch64-linux-gnu.o" "$TMP/tlsdefs-aarch64-linux-gnu.o"
echo "PASS: tlsietiny_script_a64 (drivers/staticelf.bn, GOT slots) links to a static aarch64 ELF"
can_run aarch64 linux/arm64 /lib/ld-linux-aarch64.so.1
run_check tls_static_a64 linux/arm64
run_check tlsie_static_a64 linux/arm64
run_check tlsietiny_static_a64 linux/arm64
run_check tlsdesc_static_a64 linux/arm64
run_check tlsdeschid_static_a64 linux/arm64
run_check tlsld_static_a64 linux/arm64
run_check tlsgd_static_a64 linux/arm64
run_check tlsdescm_static_a64 linux/arm64
run_check tls_script_a64 linux/arm64
run_check tlsie_script_a64 linux/arm64
run_check tlsietiny_script_a64 linux/arm64
if SYSROOT="$(linux_libc_sysroot aarch64 "$TMP/sysroot_a64")"; then
    link_exe tls_dyn_a64 -target linux-aarch64 -dynamic --sysroot "$SYSROOT" "$TMP/dynstart_a64.o" \
            "$TMP/tls-aarch64-linux-gnu.o"
    echo "PASS: tls_dyn_a64 links to a dynamic aarch64 ELF with a PT_TLS header"
    run_check tls_dyn_a64 linux/arm64
    link_exe tlsie_dyn_a64 -target linux-aarch64 -dynamic --sysroot "$SYSROOT" "$TMP/dynstart_a64.o" \
            "$TMP/tlsuse-aarch64-linux-gnu.o" "$TMP/tlsdefs-aarch64-linux-gnu.o"
    echo "PASS: tlsie_dyn_a64 (initial-exec) links to a dynamic aarch64 ELF with a PT_TLS header"
    run_check tlsie_dyn_a64 linux/arm64
    link_exe tlsietiny_dyn_a64 -target linux-aarch64 -dynamic --sysroot "$SYSROOT" \
            "$TMP/dynstart_a64.o" "$TMP/tlsusetiny-aarch64-linux-gnu.o" \
            "$TMP/tlsdefs-aarch64-linux-gnu.o"
    echo "PASS: tlsietiny_dyn_a64 (initial-exec GOT slots) links to a dynamic aarch64 ELF"
    run_check tlsietiny_dyn_a64 linux/arm64
    link_exe tlsdesc_dyn_a64 -target linux-aarch64 -dynamic --sysroot "$SYSROOT" \
            "$TMP/dynstart_a64.o" "$TMP/tlsusepic-aarch64-linux-gnu.o" \
            "$TMP/tlsdefs-aarch64-linux-gnu.o"
    echo "PASS: tlsdesc_dyn_a64 (TLS descriptors) links to a dynamic aarch64 ELF"
    run_check tlsdesc_dyn_a64 linux/arm64
    link_exe tlsdeschid_dyn_a64 -target linux-aarch64 -dynamic --sysroot "$SYSROOT" \
            "$TMP/dynstart_a64.o" "$TMP/tlspic-aarch64-linux-gnu.o"
    echo "PASS: tlsdeschid_dyn_a64 (TLS descriptors of hidden variables) links (aarch64)"
    run_check tlsdeschid_dyn_a64 linux/arm64
    link_exe tlsgd_dyn_a64 -target linux-aarch64 -dynamic --sysroot "$SYSROOT" \
            "$TMP/dynstart_a64.o" "$TMP/tlsgdcheck-aarch64-linux-gnu.o" "$TMP/tlsgd_a64.o" \
            "$TMP/tlsdefs-aarch64-linux-gnu.o"
    echo "PASS: tlsgd_dyn_a64 (GNU as's general-dynamic sequences) links to a dynamic aarch64 ELF"
    run_check tlsgd_dyn_a64 linux/arm64
    link_exe tlsdescm_dyn_a64 -target linux-aarch64 -dynamic --sysroot "$SYSROOT" \
            "$TMP/dynstart_a64.o" "$TMP/tlsdesccheck-aarch64-linux-gnu.o" "$TMP/tlsdescm_a64.o" \
            "$TMP/tlsdefs-aarch64-linux-gnu.o"
    echo "PASS: tlsdescm_dyn_a64 (GNU as's tiny- and large-model descriptors) links (aarch64)"
    run_check tlsdescm_dyn_a64 linux/arm64
    if so_lib aarch64-linux-gnu lib_a64; then
        link_lib_exe tlslib_dyn_a64 -target linux-aarch64 -dynamic --sysroot "$SYSROOT" \
                -L "$TMP/lib_a64" -ltlsdefs "$TMP/dynstart_a64.o" "$TMP/tlsuse-aarch64-linux-gnu.o"
        echo "PASS: tlslib_dyn_a64 (initial-exec of a library's variables) links (aarch64)"
        run_check tlslib_dyn_a64 linux/arm64 lib_a64
        link_lib_exe tlslibtiny_dyn_a64 -target linux-aarch64 -dynamic --sysroot "$SYSROOT" \
                -L "$TMP/lib_a64" -ltlsdefs "$TMP/dynstart_a64.o" \
                "$TMP/tlsusetiny-aarch64-linux-gnu.o"
        echo "PASS: tlslibtiny_dyn_a64 (literal loads of a library's slots) links to an aarch64 ELF"
        run_check tlslibtiny_dyn_a64 linux/arm64 lib_a64
        link_lib_exe tlsdesclib_dyn_a64 -target linux-aarch64 -dynamic --sysroot "$SYSROOT" \
                -L "$TMP/lib_a64" -ltlsdefs "$TMP/dynstart_a64.o" \
                "$TMP/tlsusepic-aarch64-linux-gnu.o"
        echo "PASS: tlsdesclib_dyn_a64 (TLS descriptors of a library's variables) links (aarch64)"
        run_check tlsdesclib_dyn_a64 linux/arm64 lib_a64
        # tlsgdcheck.c's own m gives this one thread-local storage of its own, beside the library's.
        link_exe tlsgdlib_dyn_a64 -target linux-aarch64 -dynamic --sysroot "$SYSROOT" \
                -L "$TMP/lib_a64" -ltlsdefs "$TMP/dynstart_a64.o" \
                "$TMP/tlsgdcheck-aarch64-linux-gnu.o" "$TMP/tlsgd_a64.o"
        echo "PASS: tlsgdlib_dyn_a64 (general-dynamic of a library's variables) links (aarch64)"
        run_check tlsgdlib_dyn_a64 linux/arm64 lib_a64
        # tlsdesccheck.c's own n gives this one thread-local storage of its own too.
        link_exe tlsdescmlib_dyn_a64 -target linux-aarch64 -dynamic --sysroot "$SYSROOT" \
                -L "$TMP/lib_a64" -ltlsdefs "$TMP/dynstart_a64.o" \
                "$TMP/tlsdesccheck-aarch64-linux-gnu.o" "$TMP/tlsdescm_a64.o"
        echo "PASS: tlsdescmlib_dyn_a64 (tiny- and large-model descriptors of a library's" \
                "variables) links (aarch64)"
        run_check tlsdescmlib_dyn_a64 linux/arm64 lib_a64
    else
        echo "SKIP: tlslib_dyn_a64 needs ld.lld to build libtlsdefs.so"
    fi
else
    echo "SKIP: tls_dyn_a64 needs an aarch64 libc.so.6 to read (an aarch64 Linux host, or Docker)"
fi

# ----- arm32 -----
# clang's local-exec code reads the thread pointer through __aeabi_read_tp, which start_arm32
# defines; set_tp sets it with the set_tls system call (0xf0005), keeping r7.
cc_obj armv7a-linux-gnueabihf tls -ftls-model=local-exec
cc_obj armv7a-linux-gnueabihf tlsdefs
cc_obj armv7a-linux-gnueabihf tlsuse
cc_obj armv7a-linux-gnueabihf tlsusepic -fPIC
cc_obj armv7a-linux-gnueabihf tlspic -fPIC -fvisibility=hidden
cc_obj armv7a-linux-gnueabihf tlsldcheck
cc_obj armv7a-linux-gnueabihf tlsdesc32check
cc_obj armv7a-linux-gnueabihf rt
asm_obj linux-arm32 start_arm32 <<'EOF'
.section text
.global _start
.global cstart
.global set_tp
.global __aeabi_read_tp
_start:
	mov r0, sp
	bl cstart
	mov r7, #1
	svc #0
set_tp:
	push {r7, lr}
	mov r7, #0xf0000
	add r7, r7, #5
	svc #0
	pop {r7, pc}
__aeabi_read_tp:
	mrc p15, 0, r0, c13, c0, 3
	bx lr
EOF
link_exe tls_static_arm32 -target linux-arm32 "$TMP/start_arm32.o" \
        "$TMP/rt-armv7a-linux-gnueabihf.o" "$TMP/tls-armv7a-linux-gnueabihf.o"
echo "PASS: tls_static_arm32 links to a static arm32 ELF with a PT_TLS header"
link_exe tlsie_static_arm32 -target linux-arm32 "$TMP/start_arm32.o" \
        "$TMP/rt-armv7a-linux-gnueabihf.o" "$TMP/tlsuse-armv7a-linux-gnueabihf.o" \
        "$TMP/tlsdefs-armv7a-linux-gnueabihf.o"
echo "PASS: tlsie_static_arm32 (initial-exec GOT slots) links to a static arm32 ELF"
# GCC's local-dynamic sequences: the pool word's pair, then the variable's offset added to the
# block's address __tls_get_addr returns.
asm_obj linux-arm32 tlsld_arm32 <<'EOF'
.section text
.global ld_a
.global ld_e
.global ld_base_e
ld_a:
	push {r4, lr}
	ldr r0, Lma
Lpa:	add r0, pc, r0
	bl __tls_get_addr
	ldr r1, Loa
	add r0, r0, r1
	pop {r4, pc}
ld_e:
	push {r4, lr}
	ldr r0, Lme
Lpe:	add r0, pc, r0
	bl __tls_get_addr
	ldr r1, Loe
	add r0, r0, r1
	pop {r4, pc}
ld_base_e:
	push {r4, lr}
	ldr r0, Lmb
Lpb:	add r0, pc, r0
	bl __tls_get_addr
	ldr r1, Loe
	add r0, r0, r1
	pop {r4, pc}
Lma: .uint32 a(TLSLDM) + (. - Lpa - 8)
Loa: .uint32 a(TLSLDO)
Lme: .uint32 a(TLSLDM) + (. - Lpe - 8)
Loe: .uint32 e(TLSLDO)
Lmb: .uint32 e(TLSLDM) + (. - Lpb - 8)
EOF
link_exe tlsgd_static_arm32 -target linux-arm32 "$TMP/start_arm32.o" \
        "$TMP/rt-armv7a-linux-gnueabihf.o" "$TMP/tlsusepic-armv7a-linux-gnueabihf.o" \
        "$TMP/tlsdefs-armv7a-linux-gnueabihf.o"
echo "PASS: tlsgd_static_arm32 (general-dynamic GOT pairs) links to a static arm32 ELF"
link_exe tlspic_static_arm32 -target linux-arm32 "$TMP/start_arm32.o" \
        "$TMP/rt-armv7a-linux-gnueabihf.o" "$TMP/tlspic-armv7a-linux-gnueabihf.o"
echo "PASS: tlspic_static_arm32 (general-dynamic of its own variables) links to a static arm32 ELF"
link_exe tlsld_static_arm32 -target linux-arm32 "$TMP/start_arm32.o" \
        "$TMP/rt-armv7a-linux-gnueabihf.o" "$TMP/tlsldcheck-armv7a-linux-gnueabihf.o" \
        "$TMP/tlsld_arm32.o" "$TMP/tlsdefs-armv7a-linux-gnueabihf.o"
echo "PASS: tlsld_static_arm32 (local-dynamic's one GOT pair) links to a static arm32 ELF"
# GCC's TLS descriptor calls (a pool word, then `bl x(tlscall)`; m's by BLX) and GNU as's
# open-coded call, each then adding the thread pointer to the offset left in r0.
asm_obj linux-arm32 tlsdesc_arm32 <<'EOF'
.section text
.global dd_a
.global ds_e
.global dd_m
dd_a:
	push {r4, lr}
	ldr r0, Lda
Lca:	bl a(TLSCALL)
	mrc p15, 0, r1, c13, c0, 3
	add r0, r1, r0
	pop {r4, pc}
ds_e:
	push {r4, lr}
	ldr r1, Lde
	.tlsdescseq e
Lse:	add r0, pc, r1
	.tlsdescseq e
	ldr r2, [r0, #4]
	.tlsdescseq e
	blx r2
	mrc p15, 0, r1, c13, c0, 3
	add r0, r1, r0
	pop {r4, pc}
dd_m:
	push {r4, lr}
	ldr r0, Ldm
Lcm:	blx m(TLSCALL)
	mrc p15, 0, r1, c13, c0, 3
	add r0, r1, r0
	pop {r4, pc}
Lda: .uint32 a(TLSDESC) + (. - Lca)
Lde: .uint32 e(TLSDESC) + (. - Lse)
Ldm: .uint32 m(TLSDESC) + (. - Lcm)
.section tdata
.p2align 2
m: .uint32 77
EOF
# The same calls in Thumb code, which bnas does not write: clang assembles it.
cat > "$TMP/tlsdesct_arm32.s" <<'EOF'
	.syntax unified
	.thumb
	.text
	.global dt_a
	.global dt_e
	.thumb_func
dt_a:
	push {r4, lr}
	ldr r0, 1f
2:	bl a(tlscall)
	mrc p15, 0, r1, c13, c0, 3
	add r0, r1
	pop {r4, pc}
	.p2align 2
1:	.word a(tlsdesc) + (. - 2b) + 1
	.thumb_func
dt_e:
	push {r4, lr}
	ldr r0, 3f
4:	bl e(tlscall)
	mrc p15, 0, r1, c13, c0, 3
	add r0, r1
	pop {r4, pc}
	.p2align 2
3:	.word e(tlsdesc) + (. - 4b) + 1
EOF
if ! clang -c -target armv7a-linux-gnueabihf -o "$TMP/tlsdesct_arm32.o" "$TMP/tlsdesct_arm32.s" \
        > "$TMP/tlsdesct_arm32.asm.log" 2>&1; then
    echo "FAIL: clang could not assemble tlsdesct_arm32.s" >&2
    cat "$TMP/tlsdesct_arm32.asm.log" >&2
    exit 1
fi
link_exe tlsdesc_static_arm32 -target linux-arm32 "$TMP/start_arm32.o" \
        "$TMP/rt-armv7a-linux-gnueabihf.o" "$TMP/tlsdesc32check-armv7a-linux-gnueabihf.o" \
        "$TMP/tlsdesc_arm32.o" "$TMP/tlsdesct_arm32.o" "$TMP/tlsdefs-armv7a-linux-gnueabihf.o"
echo "PASS: tlsdesc_static_arm32 (Arm and Thumb TLS descriptors) links to a static arm32 ELF"
link_exe tls_script_arm32 -driver "$TMP/scriptarm32.bn" -I "$IFACE_DIRS" \
        --impl-path "$IMPL_DIRS" -target linux-arm32 "$TMP/start_arm32.o" \
        "$TMP/rt-armv7a-linux-gnueabihf.o" "$TMP/tls-armv7a-linux-gnueabihf.o"
echo "PASS: tls_script_arm32 (a scripted layout) links to a static arm32 ELF with PT_TLS"
link_exe tlsie_script_arm32 -driver "$TMP/scriptarm32.bn" -I "$IFACE_DIRS" \
        --impl-path "$IMPL_DIRS" -target linux-arm32 "$TMP/start_arm32.o" \
        "$TMP/rt-armv7a-linux-gnueabihf.o" "$TMP/tlsuse-armv7a-linux-gnueabihf.o" \
        "$TMP/tlsdefs-armv7a-linux-gnueabihf.o"
echo "PASS: tlsie_script_arm32 (a scripted layout, initial-exec GOT slots) links (arm32)"
for _n in tls_static_arm32 tlsie_static_arm32 tlsgd_static_arm32 tlspic_static_arm32 \
        tlsld_static_arm32 tlsdesc_static_arm32 tls_script_arm32 tlsie_script_arm32; do
    _ef="$(od -An -tx4 -j36 -N4 "$TMP/$_n" | tr -d ' ')"
    if [ "$_ef" != 05000400 ]; then
        echo "FAIL: $_n's e_flags are $_ef, not 05000400 (EABI 5, hard-float)" >&2
        exit 1
    fi
    _va="$(load_vaddr32 "$TMP/$_n")"
    if [ "$_va" != 65536 ]; then
        echo "FAIL: $_n's first PT_LOAD is at $_va, not 65536 (0x10000, arm32's base)" >&2
        exit 1
    fi
done
echo "PASS: the arm32 links load at 0x10000, and their e_flags say EABI 5, hard-float"
can_run armv7l linux/arm/v7 /lib/ld-linux-armhf.so.3
run_check tls_static_arm32 linux/arm/v7
run_check tlsie_static_arm32 linux/arm/v7
run_check tlsgd_static_arm32 linux/arm/v7
run_check tlspic_static_arm32 linux/arm/v7
run_check tlsld_static_arm32 linux/arm/v7
run_check tlsdesc_static_arm32 linux/arm/v7
run_check tls_script_arm32 linux/arm/v7
run_check tlsie_script_arm32 linux/arm/v7
exit 0
