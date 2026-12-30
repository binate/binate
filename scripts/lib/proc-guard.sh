# proc-guard.sh -- run a command, or a shell function, under a memory and a time budget.
# Sourced; POSIX sh.
#
#   guard_run CMD [ARGS...]
#
# Runs CMD in a background subshell, its output going where guard_run's goes and its input
# guard_run's, while a watcher looks at the processes descended from it once a second.  When
# any one of them has a resident set larger than $GUARD_MAX_RSS_MB megabytes, or CMD has run
# longer than $GUARD_MAX_SECONDS seconds, the watcher kills every process of the tree and writes
# why to the file $GUARD_REPORT (one line, e.g. "memory budget: clang (pid 123) at 4200 MB >
# 4096 MB").  guard_run then returns 125; otherwise it returns CMD's status.  An interrupt or a
# termination of guard_run kills the tree too.  An unset or empty budget is no limit, and with
# neither budget set CMD simply runs, unwatched; a budget that is not a whole number, or a `ps`
# that lists nothing, is an error (status 2), not a budget silently unenforced.
#
# A test runner sets the budgets so one pathological test -- a compile that takes the machine's
# memory, say -- fails on its own instead of taking the machine down: macOS has no working
# `ulimit -v`, so the budget is enforced by watching, and sampling once a second it catches a
# process that grows past the budget and stays there, not a spike shorter than that, nor
# anything in a command that ends within the first second.

# guard_tree_pids prints root and the pids of its descendants, one per line, from a `ps`
# listing of `pid ppid` lines on stdin.
guard_tree_pids() {
    awk -v root="$1" '
        { kids[$2] = kids[$2] " " $1 }
        END {
            n = 1; q[1] = root; out = root
            for (i = 1; i <= n; i++) {
                m = split(kids[q[i]], c, " ")
                for (j = 1; j <= m; j++) { n++; q[n] = c[j]; out = out "\n" c[j] }
            }
            print out
        }'
}

# guard_largest prints the largest resident set (in KB) among the pids on stdin, the
# process's pid and its command name, as `rss pid name`; nothing when none is running.
guard_largest() {
    _gl_pids=$(tr '\n' ' ')
    ps -A -o pid= -o rss= -o comm= 2>/dev/null | awk -v want="$_gl_pids" '
        BEGIN { n = split(want, w, " "); for (i = 1; i <= n; i++) keep[w[i]] = 1 }
        ($1 in keep) && ($2 + 0 > best) { best = $2 + 0; pid = $1; name = $3 }
        END { if (pid != "") print best, pid, name }'
}

# guard_kill_tree kills root and its descendants.  It stops them first, listing the tree again
# until no new process appears in it, so a child started between a listing and the stop cannot
# escape, then kills them all.  A stopped tree starts no process, but one being created as the
# tree stopped may not be listed yet (macOS's `ps`), so a listing finding nothing new counts
# only after a pause.
guard_kill_tree() {
    _gk_all=""
    _gk_new=$(ps -A -o pid= -o ppid= 2>/dev/null | guard_tree_pids "$1")
    _gk_quiet=0
    while [ "$_gk_quiet" -lt 2 ]; do
        if [ -n "$_gk_new" ]; then
            kill -STOP $_gk_new 2>/dev/null || :
            # Space-separated: awk's -v takes no newline.
            _gk_all="$_gk_all $(printf '%s ' $_gk_new)"
            _gk_quiet=0
        else
            _gk_quiet=$(( _gk_quiet + 1 ))
            sleep 0.1 2>/dev/null || sleep 1
        fi
        _gk_new=$(ps -A -o pid= -o ppid= 2>/dev/null | guard_tree_pids "$1" |
            awk -v seen="$_gk_all" '
                BEGIN { n = split(seen, s, " "); for (i = 1; i <= n; i++) old[s[i]] = 1 }
                !($1 in old) { print }')
    done
    kill -KILL $_gk_all 2>/dev/null || :
}

# guard_watch_kill writes why (its second argument) to $GUARD_REPORT and kills the tree of root
# (its first; guard_kill_tree), ignoring a termination from here on.  guard_run terminates the
# watcher as soon as root ends, and root is killed first: cut short there, the kill would leave
# the rest of the tree stopped for good -- and a stopped process holding guard_run's output open
# makes a reader of that output wait for good.  guard_run waits for the watcher, so it returns
# once the whole tree is killed.
guard_watch_kill() {
    trap '' TERM
    echo "$2" > "$GUARD_REPORT"
    guard_kill_tree "$1"
}

# guard_watch watches root (see guard_run) until it ends or breaks a budget.
guard_watch() {
    _gw_root="$1"
    _gw_start=$(date +%s)
    while kill -0 "$_gw_root" 2>/dev/null; do
        sleep 1
        if [ -n "${GUARD_MAX_SECONDS:-}" ] &&
                [ $(( $(date +%s) - _gw_start )) -gt "$GUARD_MAX_SECONDS" ]; then
            guard_watch_kill "$_gw_root" "time budget: still running after $GUARD_MAX_SECONDS s"
            return
        fi
        if [ -n "${GUARD_MAX_RSS_MB:-}" ]; then
            _gw_top=$(ps -A -o pid= -o ppid= 2>/dev/null | guard_tree_pids "$_gw_root" | guard_largest)
            set -- $_gw_top
            if [ $# -eq 3 ] && [ $(( $1 / 1024 )) -gt "$GUARD_MAX_RSS_MB" ]; then
                guard_watch_kill "$_gw_root" \
                    "memory budget: ${3##*/} (pid $2) at $(( $1 / 1024 )) MB > $GUARD_MAX_RSS_MB MB"
                return
            fi
        fi
    done
}

# guard_budget_ok reports whether a budget's value is empty (no limit) or a whole number.
guard_budget_ok() {
    case "$1" in
        "") return 0 ;;
        *[!0-9]*) return 1 ;;
        *) return 0 ;;
    esac
}

guard_run() {
    if [ -n "${GUARD_REPORT:-}" ]; then : > "$GUARD_REPORT"; fi
    if [ -z "${GUARD_MAX_RSS_MB:-}" ] && [ -z "${GUARD_MAX_SECONDS:-}" ]; then
        "$@"
        return $?
    fi
    if ! guard_budget_ok "${GUARD_MAX_RSS_MB:-}" || ! guard_budget_ok "${GUARD_MAX_SECONDS:-}"; then
        echo "guard_run: a budget must be a whole number (MB, seconds)" >&2
        return 2
    fi
    if [ -z "${GUARD_REPORT:-}" ]; then
        echo "guard_run: GUARD_REPORT must name a file when a budget is set" >&2
        return 2
    fi
    if [ -z "$(ps -A -o pid= -o ppid= 2>/dev/null)" ]; then
        echo "guard_run: \`ps -A -o pid= -o ppid=\` lists nothing, so no budget can be watched" >&2
        return 2
    fi
    # A background list's input would be /dev/null: keep guard_run's.
    ( "$@" ) <&0 &
    _gr_pid=$!
    # The watcher's output, its `sleep`s included, goes nowhere: it would hold guard_run's
    # output open after the command ends.
    guard_watch "$_gr_pid" > /dev/null 2>&1 &
    _gr_watch=$!
    # A background list ignores interrupts, so an interrupt of guard_run takes the tree down
    # here.
    trap 'guard_kill_tree "$_gr_pid"; kill "$_gr_watch" 2>/dev/null; exit 130' INT TERM
    wait "$_gr_pid" 2>/dev/null
    _gr_rc=$?
    trap - INT TERM
    # A watcher still watching ends here; one killing the tree ignores this and is waited for
    # (guard_watch_kill).
    kill "$_gr_watch" 2>/dev/null
    wait "$_gr_watch" 2>/dev/null
    if [ -s "$GUARD_REPORT" ]; then return 125; fi
    return $_gr_rc
}
