#!/bin/sh
# scripts/e2e-run-chunk.sh <i> <n> -- run chunk i of n of the e2e scripts, one after
# another (each through scripts/e2e-run.sh, so its skip / xfail markers apply), and fail
# when any of them fails.  Chunk i holds the scripts at positions i, i + n, i + 2n, ...
# of the sorted e2e/*.sh list.  The scripts share one build cache
# (scripts/lib/build-cache.sh), so the chunk builds each tool once, not once a script.
#
# scripts/e2e-run-chunk.sh --list <i> <n> prints chunk i's script names, one a line.
#
# Lives under scripts/ (not e2e/) so it is not swept into the e2e script list.
set -u
LIST=0
if [ "${1:-}" = --list ]; then
    LIST=1
    shift
fi
i="${1:?usage: e2e-run-chunk.sh [--list] <i> <n>}"
n="${2:?usage: e2e-run-chunk.sh [--list] <i> <n>}"
case "$i$n" in
    *[!0-9]*) echo "e2e-run-chunk: <i> and <n> are numbers" >&2; exit 2 ;;
esac
if [ "$i" -lt 1 ] || [ "$i" -gt "$n" ]; then
    echo "e2e-run-chunk: want 1 <= i <= n, got $i/$n" >&2
    exit 2
fi
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BINATE_DIR="$(dirname "$SCRIPT_DIR")"

chunk=$(ls "$BINATE_DIR"/e2e/*.sh | xargs -n1 basename | sed 's/\.sh$//' | LC_ALL=C sort |
    awk -v i="$i" -v n="$n" '(NR - 1) % n == i - 1')
if [ "$LIST" = 1 ]; then
    printf '%s\n' "$chunk"
    exit 0
fi

if [ -z "${BINATE_BUILD_CACHE:-}" ]; then
    BINATE_BUILD_CACHE="$(mktemp -d "${TMPDIR:-/tmp}/binate_build_cache.XXXXXX")"
    trap 'rm -rf "$BINATE_BUILD_CACHE"' EXIT
fi
export BINATE_BUILD_CACHE

failed=""
count=0
for name in $chunk; do
    count=$((count + 1))
    start=$(date +%s)
    # A group per script folds its output on GitHub Actions; elsewhere the marks are
    # plain lines.
    echo "::group::$name"
    "$SCRIPT_DIR/e2e-run.sh" "$name"
    rc=$?
    echo "::endgroup::"
    secs=$(($(date +%s) - start))
    if [ "$rc" -eq 0 ]; then
        echo "e2e-run-chunk: ok   $name (${secs}s)"
    else
        echo "::error::e2e $name failed (exit $rc)"
        echo "e2e-run-chunk: FAIL $name (exit $rc, ${secs}s)"
        failed="$failed $name"
    fi
done
if [ -n "$failed" ]; then
    echo "e2e-run-chunk: chunk $i/$n: $count scripts, failed:$failed"
    exit 1
fi
echo "e2e-run-chunk: chunk $i/$n: $count scripts, all passed"
