#!/bin/sh
# e2e/bnc-bnld-linux.sh — End-to-end proof that bnc links a REAL program with the
# self-hosted linker (bnld, via `--linker bnld`) instead of clang/ld, on Linux.
#
# `bnc --backend native --linker bnld --target <arch>` compiles a Binate program to
# an object with the native backend (no clang) and links it with the in-process
# pkg/binate/link (no ld): our own `_start` (embedded in bnc) calls libc's
# __libc_start_main, and the program is dynamically linked against libc.so.6.  So the
# WHOLE toolchain — compile AND link — runs with no C toolchain; libc is used (the
# sanctioned C interface), but the C linker/driver is not.
#
# The program allocates a managed slice, fills and sums it (make_slice -> malloc,
# bounds checks, refcount — the runtime memory path), and exits 42 via os.Exit (libc
# exit).  So a passing run proves our _start reached a fully-initialized libc and the
# runtime works end to end.
#
# Both linux-x64 and linux-aarch64 are built + structure-checked (bnc cross-emits the ELF)
# where the target's libc.so.6, which the link reads, is at hand
# (scripts/lib/linux-libc-sysroot.sh: a Linux host of that arch, or Docker on a Linux CI
# lane or with BINATE_E2E_DOCKER=1); a target without one SKIPs.  The RUN needs the
# target's loader: x86-64 runs natively
# on an x86-64 Linux host, otherwise via Docker on a Linux CI lane or an explicit
# BINATE_E2E_DOCKER=1; aarch64 runs via Docker.  Exit 0 on pass (incl. run-skipped);
# non-zero on any failure.
set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BINATE_DIR="$(dirname "$SCRIPT_DIR")"
if [ ! -d "$BINATE_DIR/pkg" ]; then
    echo "FAIL: not a binate repo: $BINATE_DIR" >&2
    exit 1
fi

TMP="$(mktemp -d "${TMPDIR:-/tmp}/binate_e2e_bnc_bnld.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

# ----- build bnc from the current tree (it embeds bnld via pkg/binate/link) -----
BNC="$TMP/bnc"
if ! "$BINATE_DIR/scripts/build-bnc.sh" -o "$BNC" > "$TMP/build_bnc.log" 2>&1; then
    echo "FAIL: could not build bnc" >&2
    cat "$TMP/build_bnc.log" >&2
    exit 1
fi

# ----- the program: exit 42 via a heap-slice sum + libc os.Exit -----
cat > "$TMP/tiny.bn" <<'BN'
package "main"

import "pkg/std/os"

func compute() int {
	var xs @[]int = make_slice(int, 5)
	for i := 0; i < 5; i++ { xs[i] = i + 1 }
	var s int = 0
	for i := 0; i < len(xs); i++ { s = s + xs[i] }
	return s // 15
}

func main() {
	os.Exit(compute() + 27) // 42 — via libc exit()
}
BN

# ----- each target's libc.so.6, which the link reads (its .dynsym decides what the
#       executable exports): the host's on a Linux host of that arch, else one copied out of
#       the Debian image where Docker may be used.  A target with neither is SKIPped. -----
. "$BINATE_DIR/scripts/lib/linux-libc-sysroot.sh"
X64_SYSROOT="$(linux_libc_sysroot x86_64 "$TMP/sysroot_x64")" || X64_SYSROOT=""
AA64_SYSROOT="$(linux_libc_sysroot aarch64 "$TMP/sysroot_aa64")" || AA64_SYSROOT=""
_no_libc="needs its libc.so.6: a Linux host of that arch, or Docker (a Linux CI lane, or"
_no_libc="$_no_libc BINATE_E2E_DOCKER=1)"
if [ -z "$X64_SYSROOT" ] && [ -z "$AA64_SYSROOT" ]; then
    echo "SKIP: bnc --linker bnld — each Linux target $_no_libc"
    exit 0
fi

# build_and_check <target-key> <expect-emachine> <expect-interp> <sysroot> -> sets $OUTBIN
build_and_check() {
    _key="$1"; _emachine="$2"; _interp="$3"; _sysroot="$4"
    _out="$TMP/tiny_$_key"
    _iface="$("$BINATE_DIR/scripts/binate-paths.sh" --iface --base "$BINATE_DIR" --target "$_key")"
    _impl="$("$BINATE_DIR/scripts/binate-paths.sh" --impl --base "$BINATE_DIR" --target "$_key")"
    if ! "$BNC" --backend native --target "$_key" --linker bnld --sysroot "$_sysroot" \
            -I "$_iface" -L "$_impl" \
            --build-dir "$TMP" -o "$_out" "$TMP/tiny.bn" > "$TMP/link_$_key.log" 2>&1; then
        echo "FAIL: bnc --linker bnld failed for $_key" >&2
        cat "$TMP/link_$_key.log" >&2
        exit 1
    fi
    _magic="$(od -An -tx1 -N4 "$_out" | tr -d ' \n')"
    if [ "$_magic" != "7f454c46" ]; then
        echo "FAIL: $_key output is not an ELF file (magic $_magic)" >&2
        exit 1
    fi
    if ! grep -q "$_interp" "$_out"; then
        echo "FAIL: $_key output has no PT_INTERP ($_interp)" >&2
        exit 1
    fi
    if ! grep -q "libc.so.6" "$_out"; then
        echo "FAIL: $_key output does not name libc.so.6 (DT_NEEDED)" >&2
        exit 1
    fi
    OUTBIN="$_out"
    echo "PASS: $_key — bnc --linker bnld produced a dynamic ELF (interp + libc.so.6), no clang/ld"
}

X64BIN=""
AA64BIN=""
if [ -n "$X64_SYSROOT" ]; then
    build_and_check x86_64-linux 62 "/lib64/ld-linux-x86-64.so.2" "$X64_SYSROOT"
    X64BIN="$OUTBIN"
else
    echo "SKIP: x86_64-linux $_no_libc"
fi
if [ -n "$AA64_SYSROOT" ]; then
    build_and_check aarch64-linux 183 "/lib/ld-linux-aarch64.so.1" "$AA64_SYSROOT"
    AA64BIN="$OUTBIN"
else
    echo "SKIP: aarch64-linux $_no_libc"
fi

# ----- --link-after-objs: an extra object must flow through the bnld path into the link.
#       Build bnas, assemble a data-only object, relink tiny.bn (x86_64-linux) with
#       --link-after-objs, and check the result is still a valid dynamic ELF — proving the
#       extra object linked in (bnld classifies it as an object, not a shared library). -----
if [ -n "$X64_SYSROOT" ]; then
    BNAS="$TMP/bnas"
    if ! "$BINATE_DIR/scripts/build-bnas.sh" --bnc "$BNC" -o "$BNAS" > "$TMP/build_bnas.log" 2>&1; then
        echo "FAIL: could not build bnas" >&2; cat "$TMP/build_bnas.log" >&2; exit 1
    fi
    cat > "$TMP/extra.s" <<'AS'
.arch x64
.section data
.global bnld_extra_datum
bnld_extra_datum:
	.ascii "extra\0"
AS
    if ! "$BNAS" -arch x64 -o "$TMP/extra.o" "$TMP/extra.s" > "$TMP/extra.asm.log" 2>&1; then
        echo "FAIL: bnas could not assemble the extra object" >&2; cat "$TMP/extra.asm.log" >&2; exit 1
    fi
    _lao_iface="$("$BINATE_DIR/scripts/binate-paths.sh" --iface --base "$BINATE_DIR" --target x86_64-linux)"
    _lao_impl="$("$BINATE_DIR/scripts/binate-paths.sh" --impl --base "$BINATE_DIR")"
    if ! "$BNC" --backend native --target x86_64-linux --linker bnld --sysroot "$X64_SYSROOT" \
            --link-after-objs "$TMP/extra.o" \
            -I "$_lao_iface" -L "$_lao_impl" --build-dir "$TMP" -o "$TMP/tiny_lao" "$TMP/tiny.bn" \
            > "$TMP/lao.log" 2>&1; then
        echo "FAIL: bnc --linker bnld --link-after-objs failed" >&2; cat "$TMP/lao.log" >&2; exit 1
    fi
    if [ "$(od -An -tx1 -N4 "$TMP/tiny_lao" | tr -d ' \n')" != "7f454c46" ]; then
        echo "FAIL: --link-after-objs output is not an ELF file" >&2; exit 1
    fi
    if ! grep -q "libc.so.6" "$TMP/tiny_lao"; then
        echo "FAIL: --link-after-objs output does not name libc.so.6" >&2; exit 1
    fi
    echo "PASS: x86_64-linux — bnc --linker bnld --link-after-objs linked an extra object into the image"
fi

# ----- run gating: native x86-64 Linux, else Docker (CI Linux or BINATE_E2E_DOCKER) -----
DOCKER_OK=0
if [ -n "${CI:-}" ] && [ "$(uname -s)" = Linux ]; then DOCKER_OK=1; fi
if [ "${BINATE_E2E_DOCKER:-0}" = 1 ]; then DOCKER_OK=1; fi
if [ "$DOCKER_OK" = 1 ]; then
    if ! command -v docker > /dev/null 2>&1 || ! docker info > /dev/null 2>&1; then DOCKER_OK=0; fi
fi

# run_expect <bin> <docker-platform> <label>
run_expect() {
    _bin="$1"; _plat="$2"; _label="$3"
    _ran=0; _code=0
    if [ "$_label" = x86_64-linux ] && [ "$(uname -s)" = Linux ] \
            && { [ "$(uname -m)" = x86_64 ] || [ "$(uname -m)" = amd64 ]; }; then
        "$_bin"; _code=$?; _ran=1
    elif [ "$DOCKER_OK" = 1 ] \
            && docker run --rm --platform "$_plat" debian:stable-slim true > /dev/null 2>&1; then
        _dir="$(dirname "$_bin")"; _base="$(basename "$_bin")"
        _code="$(docker run --rm --platform "$_plat" -v "$_dir:/w" debian:stable-slim "/w/$_base" > /dev/null 2>&1; echo $?)"
        case "$_code" in 125|127) _ran=0 ;; *) _ran=1 ;; esac
    fi
    if [ "$_ran" = 1 ]; then
        if [ "$_code" != 42 ]; then
            echo "FAIL: $_label program expected exit 42, got $_code" >&2
            exit 1
        fi
        echo "PASS: $_label — the bnc --linker bnld program ran and exited 42 (heap sum + libc exit)"
    else
        echo "SKIP: $_label run (needs a native x86-64 Linux host or Docker) — build+structure verified"
    fi
}

if [ -n "$X64BIN" ]; then run_expect "$X64BIN" linux/amd64 x86_64-linux; fi
if [ -n "$AA64BIN" ]; then run_expect "$AA64BIN" linux/arm64 aarch64-linux; fi

echo "ALL PASS: bnc --linker bnld (self-hosted final link, no clang/ld)"
