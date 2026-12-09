#!/bin/sh
# e2e/bnld-arm32-target2.sh — bnld reads an arm32 R_ARM_TARGET2 relocation as its link says.
#
# R_ARM_TARGET2's meaning is the platform's (C++ exception tables reach their typeinfo objects
# through it).  A bnas-assembled arm32 program holds a marker word, then `.uint32 h(TARGET2)`,
# then h.  `bnld -target linux-arm32` reads the word as got-rel (GNU ld's reading on Linux, and
# lld's): it reaches a GOT slot holding h's address.  `-target2 rel` makes it h's offset from the
# word (4), `-target2 abs` h's address, and `-target2 got-rel` the default's slot.  The bare-metal
# driver (drivers/baremetal-arm.bn) reads it as rel, GNU ld's reading on bare metal.  Each image is
# read back with od: the marker finds the word, and the image's PT_LOAD headers its address.
# Exit 0 on pass; non-zero on any failure.
set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BINATE_DIR="$(dirname "$SCRIPT_DIR")"
if [ ! -d "$BINATE_DIR/pkg" ]; then
    echo "FAIL: not a binate repo: $BINATE_DIR" >&2
    exit 1
fi

TMP="$(mktemp -d "${TMPDIR:-/tmp}/binate_e2e_bnld_target2.XXXXXX")"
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

# load_map <file> <value> <dir>: through the ELF32 file's PT_LOAD (1) headers, the vaddr of file
# offset <value> (dir "vaddr") or the file offset of vaddr <value> (dir "off"), or nothing.
load_map() {
    _phoff="$(u32_at "$1" 28)"
    _phnum="$(od -An -tu2 -j44 -N2 "$1" | tr -d ' ')"
    _i=0
    while [ "$_i" -lt "$_phnum" ]; do
        _p=$((_phoff + _i * 32))
        if [ "$(u32_at "$1" "$_p")" = 1 ]; then
            _o="$(u32_at "$1" $((_p + 4)))"
            _v="$(u32_at "$1" $((_p + 8)))"
            _s="$(u32_at "$1" $((_p + 16)))"
            if [ "$3" = vaddr ] && [ "$2" -ge "$_o" ] && [ "$2" -lt $((_o + _s)) ]; then
                echo $((_v + $2 - _o)); return 0
            fi
            if [ "$3" = off ] && [ "$2" -ge "$_v" ] && [ "$2" -lt $((_v + _s)) ]; then
                echo $((_o + $2 - _v)); return 0
            fi
        fi
        _i=$((_i + 1))
    done
}

cat > "$TMP/t2.s" <<'EOF'
.arch arm32
.section text
.global _start
_start:
    bx lr
.section data
.global h
.uint32 0x5a17c0de
.uint32 h(TARGET2)
h:
.uint32 9
EOF
if ! "$BNAS" -arch arm32 -o "$TMP/t2.o" "$TMP/t2.s" > "$TMP/t2.asm.log" 2>&1; then
    echo "FAIL: bnas could not assemble t2.s" >&2; cat "$TMP/t2.asm.log" >&2; exit 1
fi

# check <name> <reading>: the word of image <name> reads as <reading> (rel, abs or got-rel).
check() {
    _f="$TMP/$1"
    _k="$(word_index "$_f")"
    if [ -z "$_k" ]; then echo "FAIL: $1 holds no marker word" >&2; exit 1; fi
    _off=$(((_k + 1) * 4))
    _w="$(u32_at "$_f" "$_off")"
    _P="$(load_map "$_f" "$_off" vaddr)"
    if [ -z "$_P" ]; then echo "FAIL: $1's word is in no load segment" >&2; exit 1; fi
    case "$2" in
    rel) _ok=$([ "$_w" = 4 ] && echo y) ;;
    abs) _ok=$([ "$_w" = $((_P + 4)) ] && echo y) ;;
    got-rel)
        _so="$(load_map "$_f" $(((_P + _w) % 4294967296)) off)"
        _held=""
        if [ -n "$_so" ]; then _held="$(u32_at "$_f" "$_so")"; fi
        _ok=$([ "$_w" != 4 ] && [ "$_held" = $((_P + 4)) ] && echo y)
        ;;
    esac
    if [ "$_ok" != y ]; then
        echo "FAIL: $1's TARGET2 word is $_w at $_P, not $2's reading of h at $((_P + 4))" >&2
        exit 1
    fi
}

for r in none rel abs got-rel; do
    _flag=""
    if [ "$r" != none ]; then _flag="-target2 $r"; fi
    # shellcheck disable=SC2086
    if ! "$BNLD" -target linux-arm32 $_flag -o "$TMP/linux_$r" "$TMP/t2.o" \
            > "$TMP/linux_$r.log" 2>&1; then
        echo "FAIL: bnld -target linux-arm32 $_flag" >&2; cat "$TMP/linux_$r.log" >&2; exit 1
    fi
done
check linux_none got-rel
check linux_got-rel got-rel
check linux_rel rel
check linux_abs abs
echo "PASS: linux-arm32 reads R_ARM_TARGET2 as got-rel, and -target2 rel / abs / got-rel as named"

if ! "$BNLD" -driver "$BINATE_DIR/drivers/baremetal-arm.bn" -I "$IFACE_DIRS" \
        --impl-path "$IMPL_DIRS" -target arm32-baremetal -o "$TMP/bare" "$TMP/t2.o" \
        > "$TMP/bare.log" 2>&1; then
    echo "FAIL: bnld -driver drivers/baremetal-arm.bn" >&2; cat "$TMP/bare.log" >&2; exit 1
fi
check bare rel
echo "PASS: the bare-metal driver reads R_ARM_TARGET2 as rel"
