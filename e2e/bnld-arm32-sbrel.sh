#!/bin/sh
# e2e/bnld-arm32-sbrel.sh — bnld links arm32's R_ARM_SBREL32 from its target's static base.
#
# R_ARM_SBREL32 is S + A - B(S), B(S) the static base of S's segment; bnld, as lld, takes it to be
# the start (p_vaddr) of the PT_LOAD holding S.  A bnas-assembled arm32 program holds a marker
# word, then for t (in .text) and d (in .data) the symbol's address and its `(SBREL)` word.  The
# image `bnld -target linux-arm32` links, and the one the bare-metal driver
# (drivers/baremetal-arm.bn) lays out, are read back with od: each SBREL word must be its
# symbol's address less the p_vaddr of the PT_LOAD holding it, t's being the first segment,
# which starts at the ELF headers it maps.  The bounds of a preinit array the link does not have
# are at the ELF headers (0x10000 for linux-arm32), as lld defines them, so their `(SBREL)` words
# read 0.  An `(SBREL)` word for a weak symbol nothing defines, which has no static base, fails
# the link.
# Exit 0 on pass; non-zero on any failure.
set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BINATE_DIR="$(dirname "$SCRIPT_DIR")"
if [ ! -d "$BINATE_DIR/pkg" ]; then
    echo "FAIL: not a binate repo: $BINATE_DIR" >&2
    exit 1
fi

TMP="$(mktemp -d "${TMPDIR:-/tmp}/binate_e2e_bnld_sbrel.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

# One gen2 compiles both tools (each build script would otherwise build its own).
GEN2_BNC="$TMP/gen2-bnc"
if ! "$BINATE_DIR/scripts/build-bnc.sh" -o "$GEN2_BNC" > "$TMP/build_bnc.log" 2>&1; then
    echo "FAIL: could not build bnc" >&2; cat "$TMP/build_bnc.log" >&2; exit 1
fi
BNAS="$TMP/bnas"
if ! "$BINATE_DIR/scripts/build-bnas.sh" --bnc "$GEN2_BNC" -o "$BNAS" > "$TMP/build_bnas.log" 2>&1; then
    echo "FAIL: could not build bnas" >&2; cat "$TMP/build_bnas.log" >&2; exit 1
fi
BNLD="$TMP/bnld"
if ! "$BINATE_DIR/scripts/build-bnld.sh" --bnc "$GEN2_BNC" -o "$BNLD" > "$TMP/build_bnld.log" 2>&1; then
    echo "FAIL: could not build bnld" >&2; cat "$TMP/build_bnld.log" >&2; exit 1
fi
IFACE_DIRS="$("$BINATE_DIR/scripts/binate-paths.sh" --iface --base "$BINATE_DIR")"
IMPL_DIRS="$("$BINATE_DIR/scripts/binate-paths.sh" --impl --base "$BINATE_DIR")"

u32_at() { od -An -tu4 -j"$2" -N4 "$1" | tr -d ' \n'; }  # the 4 bytes at <off>, unsigned

# word_index <file>: the index of the first 4-byte-aligned marker word (0x5a17c0de), or nothing.
word_index() {
    od -An -tu4 -v "$1" | tr -s ' \n' '\n\n' | sed '/^$/d' |
        awk -v m=$((0x5a17c0de)) '$1 == m { print NR - 1; exit }'
}

# seg_base <file> <vaddr>: the p_vaddr of the ELF32 file's PT_LOAD (1) whose memory holds <vaddr>,
# and its index among the program headers, or nothing.
seg_base() {
    _phoff="$(u32_at "$1" 28)"
    _phnum="$(od -An -tu2 -j44 -N2 "$1" | tr -d ' ')"
    _i=0
    while [ "$_i" -lt "$_phnum" ]; do
        _p=$((_phoff + _i * 32))
        if [ "$(u32_at "$1" "$_p")" = 1 ]; then
            _v="$(u32_at "$1" $((_p + 8)))"
            _m="$(u32_at "$1" $((_p + 20)))"
            if [ "$2" -ge "$_v" ] && [ "$2" -lt $((_v + _m)) ]; then
                echo "$_v $_i"; return 0
            fi
        fi
        _i=$((_i + 1))
    done
}

cat > "$TMP/sb.s" <<'EOF'
.arch arm32
.section text
.global _start
_start:
    bx lr
t:
.uint32 0
.section data
.global d
.uint32 0x5a17c0de
.uint32 t
.uint32 t(SBREL)
.uint32 d
.uint32 d(SBREL)
d:
.uint32 9
EOF
if ! "$BNAS" -arch arm32 -o "$TMP/sb.o" "$TMP/sb.s" > "$TMP/sb.asm.log" 2>&1; then
    echo "FAIL: bnas could not assemble sb.s" >&2; cat "$TMP/sb.asm.log" >&2; exit 1
fi

# check <name> <first>: each SBREL word of image <name> is its symbol's address less the start of
# the PT_LOAD holding it; t's segment is the first, starting at <first>, and d's another.
check() {
    _f="$TMP/$1"
    _k="$(word_index "$_f")"
    if [ -z "$_k" ]; then echo "FAIL: $1 holds no marker word" >&2; exit 1; fi
    _o=$(((_k + 1) * 4))
    _t="$(u32_at "$_f" "$_o")"; _ts="$(u32_at "$_f" $((_o + 4)))"
    _d="$(u32_at "$_f" $((_o + 8)))"; _ds="$(u32_at "$_f" $((_o + 12)))"
    set -- "$1" "$2" $(seg_base "$_f" "$_t") $(seg_base "$_f" "$_d")
    if [ $# -ne 6 ]; then echo "FAIL: $1's t or d is in no load segment" >&2; exit 1; fi
    if [ "$3" != "$2" ] || [ "$4" != 0 ] || [ "$6" = 0 ]; then
        echo "FAIL: $1's t is not in the first segment, at $2, or d is" >&2; exit 1
    fi
    if [ "$_ts" != $((_t - $3)) ] || [ "$_ds" != $((_d - $5)) ]; then
        echo "FAIL: $1's SBREL words are $_ts and $_ds, not t ($_t) less $3 and d ($_d) less $5" >&2
        exit 1
    fi
}

if ! "$BNLD" -target linux-arm32 -o "$TMP/linux" "$TMP/sb.o" > "$TMP/linux.log" 2>&1; then
    echo "FAIL: bnld -target linux-arm32" >&2; cat "$TMP/linux.log" >&2; exit 1
fi
check linux $((0x10000))
echo "PASS: linux-arm32 measures R_ARM_SBREL32 from the start of its target's segment"

cat > "$TMP/noarr.s" <<'EOF'
.arch arm32
.section text
.global _start
_start:
    bx lr
.section data
.uint32 0x5a17c0de
.uint32 __preinit_array_start
.uint32 __preinit_array_start(SBREL)
.uint32 __preinit_array_end(SBREL)
EOF
if ! "$BNAS" -arch arm32 -o "$TMP/noarr.o" "$TMP/noarr.s" > "$TMP/noarr.asm.log" 2>&1; then
    echo "FAIL: bnas could not assemble noarr.s" >&2; cat "$TMP/noarr.asm.log" >&2; exit 1
fi
if ! "$BNLD" -target linux-arm32 -o "$TMP/noarr" "$TMP/noarr.o" > "$TMP/noarr.log" 2>&1; then
    echo "FAIL: bnld -target linux-arm32 with no preinit array" >&2; cat "$TMP/noarr.log" >&2; exit 1
fi
_k="$(word_index "$TMP/noarr")"
if [ -z "$_k" ]; then echo "FAIL: noarr holds no marker word" >&2; exit 1; fi
_o=$(((_k + 1) * 4))
if [ "$(u32_at "$TMP/noarr" "$_o")" != $((0x10000)) ] || [ "$(u32_at "$TMP/noarr" $((_o + 4)))" != 0 ] ||
        [ "$(u32_at "$TMP/noarr" $((_o + 8)))" != 0 ]; then
    echo "FAIL: the missing preinit array's bounds are not at the ELF headers (0x10000), read 0" >&2
    exit 1
fi
echo "PASS: a missing array's bounds are at the ELF headers, whose static base they read as 0"

if ! "$BNLD" -driver "$BINATE_DIR/drivers/baremetal-arm.bn" -I "$IFACE_DIRS" \
        --impl-path "$IMPL_DIRS" -target arm32-baremetal -o "$TMP/bare" "$TMP/sb.o" \
        > "$TMP/bare.log" 2>&1; then
    echo "FAIL: bnld -driver drivers/baremetal-arm.bn" >&2; cat "$TMP/bare.log" >&2; exit 1
fi
check bare $((0x40000000))
echo "PASS: the bare-metal driver measures R_ARM_SBREL32 from the start of its target's segment"

cat > "$TMP/weak.s" <<'EOF'
.arch arm32
.section text
.global _start
_start:
    bx lr
.weak w
.section data
.uint32 w(SBREL)
EOF
if ! "$BNAS" -arch arm32 -o "$TMP/weak.o" "$TMP/weak.s" > "$TMP/weak.asm.log" 2>&1; then
    echo "FAIL: bnas could not assemble weak.s" >&2; cat "$TMP/weak.asm.log" >&2; exit 1
fi
if "$BNLD" -target linux-arm32 -o "$TMP/weak" "$TMP/weak.o" > "$TMP/weak.log" 2>&1; then
    echo "FAIL: bnld linked an R_ARM_SBREL32 to a weak symbol nothing defines" >&2; exit 1
fi
if ! grep -q 'SBREL relocation to w without static base' "$TMP/weak.log"; then
    echo "FAIL: bnld's error for a weak undefined symbol's R_ARM_SBREL32 is not lld's" >&2
    cat "$TMP/weak.log" >&2; exit 1
fi
echo "PASS: an R_ARM_SBREL32 to a weak symbol nothing defines has no static base"
