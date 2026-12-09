#!/bin/sh
# e2e/proc-guard.sh — scripts/lib/proc-guard.sh, the per-test budgets conformance/run.sh
# enforces when CONF_MAX_RSS_MB / CONF_MAX_SECONDS are set: a command within its budgets runs to
# its end, its output and status kept; one with a process -- a child included -- resident past
# the memory budget, or running past the time budget, is killed, guard_run returning 125 and its
# report naming the budget.  A tree that keeps starting children is all killed, a termination
# of guard_run kills its tree, and a budget that is not a whole number is an error.
#
# Exit 0 on full pass; non-zero with diagnostics on failure.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BINATE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
. "$BINATE_DIR/scripts/lib/proc-guard.sh"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/binate_e2e_guard.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
GUARD_REPORT="$TMP/report"

PASSES=0
FAILS=0
FAIL_NAMES=""

check() {
    label="$1"; ok="$2"; detail="$3"
    if [ "$ok" = yes ]; then
        echo "PASS: $label"
        PASSES=$((PASSES + 1))
    else
        echo "FAIL: $label"
        echo "  $detail"
        FAILS=$((FAILS + 1))
        FAIL_NAMES="$FAIL_NAMES $label"
    fi
}

# hog runs a child process (perl, under a shell) that holds about 400 MB resident for 10 s.
hog() {
    sh -c 'perl -e '\''$x = "a" x (400 * 1024 * 1024); sleep 10'\'''
}

# No budget: the command runs as it is.
GUARD_MAX_RSS_MB=""
GUARD_MAX_SECONDS=""
rc=0
out=$(guard_run sh -c 'echo hi; exit 3') || rc=$?
ok=no
[ "$out" = "hi" ] && [ "$rc" -eq 3 ] && [ ! -s "$GUARD_REPORT" ] && ok=yes
check "no-budget-runs-as-is" "$ok" "output '$out', status $rc"

# Within budgets: output and status kept, nothing reported.
GUARD_MAX_RSS_MB=2000
GUARD_MAX_SECONDS=60
rc=0
out=$(guard_run sh -c 'sleep 2; echo ok; exit 4') || rc=$?
ok=no
[ "$out" = "ok" ] && [ "$rc" -eq 4 ] && [ ! -s "$GUARD_REPORT" ] && ok=yes
check "within-budgets-runs-to-its-end" "$ok" "output '$out', status $rc, report '$(cat "$GUARD_REPORT")'"

# A child past the memory budget: the tree is killed in a second or two, not after its 10 s.
GUARD_MAX_RSS_MB=100
GUARD_MAX_SECONDS=""
start=$(date +%s)
rc=0
out=$(guard_run hog) || rc=$?
took=$(( $(date +%s) - start ))
report=$(cat "$GUARD_REPORT")
ok=no
case "$report" in
    "memory budget: "*"perl"*"> 100 MB") [ "$rc" -eq 125 ] && [ "$took" -lt 8 ] && ok=yes ;;
esac
check "memory-budget-kills-the-tree" "$ok" "status $rc after ${took}s, report '$report'"

# Past the time budget: killed, reported.
GUARD_MAX_RSS_MB=""
GUARD_MAX_SECONDS=2
start=$(date +%s)
rc=0
out=$(guard_run sh -c 'sleep 30') || rc=$?
took=$(( $(date +%s) - start ))
report=$(cat "$GUARD_REPORT")
ok=no
[ "$report" = "time budget: still running after 2 s" ] && [ "$rc" -eq 125 ] && [ "$took" -lt 10 ] &&
    ok=yes
check "time-budget-kills-the-tree" "$ok" "status $rc after ${took}s, report '$report'"

# A tree that keeps starting children: none escapes the kill (an escaped `sleep 9` would hold
# guard_run's output open until it ended).
GUARD_MAX_RSS_MB=""
GUARD_MAX_SECONDS=1
start=$(date +%s)
rc=0
out=$(guard_run sh -c 'while :; do sleep 9 & sleep 0.01; done') || rc=$?
took=$(( $(date +%s) - start ))
ok=no
[ "$rc" -eq 125 ] && [ "$took" -lt 7 ] && ok=yes
check "a-forking-tree-is-all-killed" "$ok" "status $rc after ${took}s"

# guard_run terminated: its trap kills the tree (a `sleep 47` no longer runs).
GUARD_MAX_RSS_MB=""
GUARD_MAX_SECONDS=60
( guard_run sh -c 'sleep 47' ) &
gpid=$!
sleep 2
kill -TERM "$gpid"
wait "$gpid" 2>/dev/null
sleep 1
left=$(ps -A -o args= | grep -c '^[s]leep 47')
ok=no
[ "$left" -eq 0 ] && ok=yes
check "terminating-guard-run-kills-the-tree" "$ok" "$left sleep 47 still running"

# A budget that is not a whole number: an error, not a budget left unenforced.
GUARD_MAX_RSS_MB=100M
GUARD_MAX_SECONDS=""
rc=0
out=$(guard_run true 2>&1) || rc=$?
ok=no
[ "$rc" -eq 2 ] && ok=yes
check "a-non-numeric-budget-is-an-error" "$ok" "status $rc, '$out'"

echo ""
echo "=== Summary: $PASSES passed, $FAILS failed ==="
if [ "$FAILS" -ne 0 ]; then
    echo "Failed:$FAIL_NAMES"
    exit 1
fi
