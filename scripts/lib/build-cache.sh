#!/bin/sh
# Sourced by the tool builds (scripts/build-*.sh, and build_gen1 / build_interp in
# scripts/lib/build-compilers.sh): a cache of what they build, so a run of many e2e scripts
# over one tree (scripts/e2e-run-chunk.sh) builds each tool once.  Set BINATE_BUILD_CACHE to
# a directory to use it; unset, nothing is cached.  A tool is keyed by what builds it, the
# tree's path, its --target, and the contents of the compiler that compiles it -- not by
# the tree's contents, so the cache holds only while the tree does not change.  A --debug
# build is not cached (on macOS it leaves a .dSYM beside the binary).

# build_cache_sum prints the SHA-256 of its input, in hex.
build_cache_sum() {
    if command -v sha256sum > /dev/null 2>&1; then
        sha256sum | cut -d' ' -f1
    else
        shasum -a 256 | cut -d' ' -f1
    fi
}

# build_cache_key <tool> <debug> <target> <compiler> prints the cache key of a build of
# tool, debug 1 for a --debug build, compiled by the binary compiler (empty: the build's
# own) -- or nothing when no cache is set or the build is not cached.
build_cache_key() {
    [ -n "${BINATE_BUILD_CACHE:-}" ] || return 0
    [ "$2" = 1 ] && return 0
    _bc_comp=own
    if [ -n "$4" ]; then
        _bc_comp=$(build_cache_sum < "$4") || return 0
    fi
    printf '%s|%s|%s|%s\n' "$1" "$BINATE_DIR" "$3" "$_bc_comp" | build_cache_sum
}

# build_cache_fetch <key> <out> copies the tool cached under key to out; it fails when the
# key is empty or holds nothing.
build_cache_fetch() {
    [ -n "$1" ] && [ -f "$BINATE_BUILD_CACHE/$1" ] || return 1
    cp "$BINATE_BUILD_CACHE/$1" "$2" || return 1
    echo "Built: $2 (a copy from the build cache)"
}

# build_cache_store <key> <out> keeps a copy of the executable just built at out under key
# (nothing for an empty key).
build_cache_store() {
    [ -n "$1" ] || return 0
    [ -x "$2" ] || return 0
    mkdir -p "$BINATE_BUILD_CACHE" &&
        cp "$2" "$BINATE_BUILD_CACHE/$1.tmp.$$" &&
        mv "$BINATE_BUILD_CACHE/$1.tmp.$$" "$BINATE_BUILD_CACHE/$1"
}
