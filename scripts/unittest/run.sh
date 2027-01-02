#!/bin/sh
# Usage: ./scripts/unittest/run.sh <mode> [filter...]
#
# Runs unit tests for all packages (or filtered packages) using the specified
# backend mode.
#
# Modes (chains of: builder=resolved BUILDER_VERSION binary running
# cmd/bnc, comp=compiler from current tree, int=bytecode VM).  The
# first link is the BUILDER_VERSION-resolved binary (a bnc-X.Y.Z
# bundle resolved via scripts/fetch-builder.sh).
#
#   builder-comp             BUILDER compiles bnc, which compiles and runs tests
#   builder-comp-int         Compiled bni runs --test natively via bytecode VM
#   builder-comp-comp        Self-compiled compiler (gen1) runs --test
#   builder-comp-comp-int    Gen1-compiled bni runs --test natively via bytecode VM
#   builder-comp-comp-comp   Gen2 compiler runs --test
#
# Mode sets:
#   basic               builder-comp, builder-comp-int
#   all                 basic + builder-comp-comp, builder-comp-comp-int, builder-comp-comp-comp
#
# Filters select packages by substring match (e.g. "ir" matches "pkg/binate/ir").
#
# Per-package xfail:
#   scripts/unittest/<pkg-with-slashes-replaced-by-dashes>.xfail.<mode>
#   e.g. scripts/unittest/pkg-vm.xfail.builder-comp-comp-int
#   Contents are the reason for the expected failure.
#
# Per-test filter: --run <substr> runs only the Test* functions whose names contain it,
# in every mode (bni --test --run, or the compiled test runner's --run); a substring no
# test matches fails the run.
#
# Environment:
#   UNIT_MAX_SECONDS  Fail a package, killing its run, when it runs longer than this many
#                     seconds (a batch of the double-VM lane counts as one run)
#   UNIT_MAX_RSS_MB   Fail a package, killing its run, when one of its processes -- the
#                     compiler, the test binary, bni -- holds more than this many MB resident
#                     (both looked at once a second, scripts/lib/proc-guard.sh; unset, no limit)
#
# Per-test skip (bni-based runners only):
#   scripts/unittest/<pkg-with-slashes-replaced-by-dashes>.skip.<mode>
#   e.g. scripts/unittest/pkg-codegen.skip.builder-comp-int-int
#   Contents are a name substring; matching Test* functions are
#   skipped via `--skip` to the runner.
#
# Per-test allow-list (the bni-based modes, *-int, only):
#   scripts/unittest/<pkg-with-slashes-replaced-by-dashes>.only.<mode>
#   e.g. scripts/unittest/pkg-binate-check.only.builder-comp-int-int
#   Contents are names, one a line (a line starting with # is a comment), passed as
#   `--only` to the runner: a Test* function, and the package runs only the functions
#   listed, or a test file (`<name>_test.bn`), and it loads only the test files listed.
#   Names are exact, and one the package has no test or file of fails it.  A .skip
#   still applies to a listed test.

# Parse flags
VERBOSE=0
QUIET=0
CHECK_XPASS=0
SHARD_IDX=0
SHARD_COUNT=0
RUN_FILTER=""
while [ $# -gt 0 ]; do
    case "$1" in
        -v|--verbose) VERBOSE=1; shift ;;
        -q|--quiet)   QUIET=1; shift ;;
        --check-xpass) CHECK_XPASS=1; shift ;;
        --run)
            # A name substring, passed on as one word: it holds no space, and no
            # character a shell expanding it would read as a pattern.
            case "${2:-}" in
                "" | *[[:space:]]* | *[*?[]*)
                    echo "--run takes a test name substring with no spaces or * ? [" >&2
                    exit 2 ;;
            esac
            RUN_FILTER="$2"
            shift 2 ;;
        --shard)
            # Expect `i/n` (1-based shard index out of count).
            if [ -z "$2" ]; then
                echo "--shard requires an argument of the form i/n" >&2
                exit 2
            fi
            case "$2" in
                */*) ;;
                *)   echo "--shard argument must be i/n, got: $2" >&2
                     exit 2 ;;
            esac
            SHARD_IDX="${2%%/*}"
            SHARD_COUNT="${2##*/}"
            case "$SHARD_IDX" in
                ''|*[!0-9]*) echo "shard index must be a positive integer" >&2
                             exit 2 ;;
            esac
            case "$SHARD_COUNT" in
                ''|*[!0-9]*) echo "shard count must be a positive integer" >&2
                             exit 2 ;;
            esac
            if [ "$SHARD_COUNT" -lt 1 ] || [ "$SHARD_IDX" -lt 1 ] ||
                    [ "$SHARD_IDX" -gt "$SHARD_COUNT" ]; then
                echo "--shard $2: index must be in [1, count]" >&2
                exit 2
            fi
            shift 2 ;;
        *)            break ;;
    esac
done
# An xfailed package whose failing tests --run leaves out would pass, and read as a
# stale xfail.
if [ -n "$RUN_FILTER" ] && [ "$CHECK_XPASS" -eq 1 ]; then
    echo "--run and --check-xpass do not go together" >&2
    exit 2
fi
export VERBOSE QUIET CHECK_XPASS SHARD_IDX SHARD_COUNT RUN_FILTER

MODE="$1"
if [ -z "$MODE" ]; then
    echo "Usage: $0 [-v|-q] [--shard i/n] [--run substr] <mode> [filter...]"
    echo ""
    echo "Runs unit tests for all packages (or filtered packages) using"
    echo "the specified backend mode."
    echo ""
    echo "Flags:"
    echo "  -v, --verbose   Show per-test PASS/FAIL output"
    echo "  -q, --quiet     Show only failures and summary"
    echo "  --check-xpass   Run xfailed packages anyway; if one passes, fail"
    echo "                  the run (XPASS = stale xfail). Default skips them."
    echo "  --shard i/n     Run only this shard's packages (1-based: shard"
    echo "                  i of n, by 0-based position in the discovered"
    echo "                  package list modulo n)"
    echo "  --run substr    Run only the Test* functions whose names contain substr"
    echo "  (default)       Show pass/fail per package, failures in detail"
    echo ""
    echo "Filters select packages by substring match (e.g. 'ir' matches"
    echo "'pkg/binate/ir'). Multiple filters are OR'd."
    echo ""
    echo "Examples:"
    echo "  $0 builder-comp                  Run all tests via the builder"
    echo "  $0 builder-comp vm               Run pkg/binate/vm tests via the builder"
    echo "  $0 basic                      Run builder-comp, builder-comp-int"
    echo "  $0 builder-comp,builder-comp-comp   Run all tests in two modes"
    echo "  $0 builder-comp ir codegen       Run pkg/binate/ir and pkg/binate/codegen tests"
    echo "  $0 --run TestFoo builder-comp vm Run pkg/binate/vm's tests whose names"
    echo "                                   contain TestFoo"
    echo ""
    echo "Environment: UNIT_MAX_SECONDS / UNIT_MAX_RSS_MB fail a package, killing"
    echo "its run, past that many seconds / MB resident in one process (unset, no limit)."
    echo ""
    echo "Modes:"
    for r in "$(dirname "$0")"/runners/*.sh; do
        [ -f "$r" ] || continue
        rname="$(basename "$r" .sh)"
        desc=$(grep '^# Runner:' "$r" | head -1 | sed 's/^# Runner: //')
        printf "  %-20s %s\n" "$rname" "$desc"
    done
    echo ""
    echo "Mode sets (from scripts/modesets/):"
    msd="$(cd "$(dirname "$0")/../modesets" && pwd)"
    for sf in "$msd"/*; do
        [ -f "$sf" ] || continue
        sname="$(basename "$sf")"
        modes="$(grep -v '^#' "$sf" | grep -v '^$' | tr '\n' ' ' | sed 's/ *$//')"
        printf "  %-20s %s\n" "$sname" "$modes"
    done
    echo ""
    echo "Xfail: scripts/unittest/<pkg-path>.xfail.<mode>"
    echo "  e.g. scripts/unittest/pkg-vm.xfail.builder-comp-comp-int"
    echo "  (slashes in package path replaced with dashes)"
    echo "  scripts/unittest/<pkg-path>.xfail.all marks it failing in EVERY"
    echo "  mode (one marker, not one per mode); a .xfail.<mode> overrides it."
    echo ""
    echo "Per-test skip: scripts/unittest/<pkg-path>.skip.<mode>"
    echo "  Contents are a name substring; matching Test*"
    echo "  functions are skipped (passed as --skip to the"
    echo "  runner).  Honored by bni-based runners (builder-comp-int,"
    echo "  builder-comp-int-int, builder-comp-comp-int)."
    echo ""
    echo "Per-test allow-list: scripts/unittest/<pkg-path>.only.<mode>"
    echo "  Names, one a line, passed as --only to the runner: Test*"
    echo "  functions the package runs alone, and _test.bn files it"
    echo "  loads alone (exact names; one it lacks fails it).  The"
    echo "  bni-based modes (*-int) only."
    exit 1
fi
shift

# Expand mode sets — reads from scripts/modesets/ files
MODESETS_DIR="$(cd "$(dirname "$0")/../modesets" && pwd)"
expand_set() {
    local setfile="$MODESETS_DIR/$1"
    [ -f "$setfile" ] || return 1
    grep -v '^#' "$setfile" | grep -v '^$' | tr '\n' ' '
}

# Try mode set file first, then comma-separated list
MODES="$(expand_set "$MODE" 2>/dev/null)" || {
    case "$MODE" in
        *,*) MODES="$(echo "$MODE" | tr ',' ' ')" ;;
    esac
}

[ -n "$MODES" ] && {
    overall_exit=0
    for m in $MODES; do
        echo "========================================"
        echo "=== Mode: $m"
        echo "========================================"
        flags=""
        [ "$VERBOSE" -eq 1 ] && flags="-v"
        [ "$QUIET" -eq 1 ] && flags="-q"
        [ "$CHECK_XPASS" -eq 1 ] && flags="$flags --check-xpass"
        [ "$SHARD_COUNT" -gt 0 ] && \
            flags="$flags --shard $SHARD_IDX/$SHARD_COUNT"
        [ -n "$RUN_FILTER" ] && flags="$flags --run $RUN_FILTER"
        "$0" $flags "$m" "$@"
        rc=$?
        if [ $rc -ne 0 ]; then overall_exit=$rc; fi
        echo ""
    done
    exit $overall_exit
}

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BINATE_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
export SCRIPT_DIR BINATE_DIR

# A compiled test binary inherits its current directory from here, and
# cmd/bnlint's integration tests load real packages from disk relative to CWD
# (see cmd/bnlint/main_test.bn).  Pin CWD to the repo root so "." resolves
# deterministically no matter where this script was invoked from.  Everything
# below already uses absolute ($BINATE_DIR-rooted) paths, so this is a no-op for
# every other package.
cd "$BINATE_DIR" || exit 1

# Load the runner
RUNNER="$SCRIPT_DIR/runners/${MODE}.sh"
if [ ! -f "$RUNNER" ]; then
    echo "Unknown mode: $MODE"
    echo "Available modes:"
    for r in "$SCRIPT_DIR"/runners/*.sh; do
        [ -f "$r" ] || continue
        echo "  $(basename "$r" .sh)"
    done
    exit 1
fi
. "$RUNNER"

# The per-package budgets, if any: a run that breaks one is killed and fails, its
# reason in GUARD_REPORT.
. "$BINATE_DIR/scripts/lib/proc-guard.sh"
if ! guard_budget_ok "${UNIT_MAX_RSS_MB:-}" || ! guard_budget_ok "${UNIT_MAX_SECONDS:-}"; then
    echo "error: UNIT_MAX_RSS_MB and UNIT_MAX_SECONDS take a whole number (MB, seconds)" >&2
    exit 2
fi
GUARD_MAX_RSS_MB="${UNIT_MAX_RSS_MB:-}"
GUARD_MAX_SECONDS="${UNIT_MAX_SECONDS:-}"
GUARD_REPORT=""

# guard_reason prints why the guard killed the last run, or nothing.
guard_reason() {
    if [ -n "$GUARD_REPORT" ]; then cat "$GUARD_REPORT"; fi
}

# guard_pkg_run runs a package's (or a batch's) tests through guard_run.  Under a
# budget it gives them a TMPDIR of their own, removed after: a run the guard kills
# leaves the build directory its runner removes only on returning.
guard_pkg_run() {
    if [ -z "$GUARD_REPORT" ]; then "$@"; return $?; fi
    _g_tmp="$(mktemp -d "${TMPDIR:-/tmp}/binate_unit_run_XXXXXX")" || return 2
    ( TMPDIR="$_g_tmp"; export TMPDIR; guard_run "$@" )
    _g_rc=$?
    case "$_g_tmp" in */binate_unit_run_*) rm -rf "$_g_tmp" ;; esac
    return $_g_rc
}

# Run setup
runner_setup

# Ensure cleanup runs on exit
trap 'runner_cleanup; [ -n "$GUARD_REPORT" ] && rm -f "$GUARD_REPORT"' EXIT
if [ -n "$GUARD_MAX_RSS_MB$GUARD_MAX_SECONDS" ]; then
    GUARD_REPORT="$(mktemp "${TMPDIR:-/tmp}/binate_unit_guard_XXXXXX")"
fi

# Discover all packages with _test.bn files
PACKAGES=""
# Search roots: collocated (pkg/, cmd/) and split-tree impls. Each impls/.../pkg/X
# path strips down to pkg/X as the package's logical name — the loader resolves
# an `import "pkg/X"` against any matching search root, so the canonical package
# name is the trailing pkg/... portion.  Sorted: each shard picks its packages and parts by
# their position in this list, so every shard must list them in the same order, and find's
# order is the filesystem's, which differs from one runner to another.
for testfile in $(find "$BINATE_DIR/pkg" "$BINATE_DIR/cmd" "$BINATE_DIR/impls" -name '*_test.bn' -not -path '*/testdata/*' 2>/dev/null | LC_ALL=C sort); do
    [ -f "$testfile" ] || continue
    dir="$(dirname "$testfile")"
    # Convert absolute path to package path:
    #   /path/to/binate/pkg/binate/ir                       -> pkg/binate/ir
    #   /path/to/binate/cmd/bnc                             -> cmd/bnc
    #   /path/to/binate/impls/core/common/pkg/builtins/lang -> pkg/builtins/lang
    #   /path/to/binate/impls/stdlib/pkg/std/strings        -> pkg/std/strings
    relpath="${dir#"$BINATE_DIR"/}"
    case "$relpath" in
        impls/*/pkg/*)
            # Strip everything up to the logical pkg/... name.  Handles both the
            # per-platform layout (impls/<tier>/<platform>/pkg/..., e.g.
            # impls/core/common) and the flattened layout (impls/<tier>/pkg/...,
            # e.g. impls/stdlib).
            pkg="pkg/${relpath#*/pkg/}"
            ;;
        *)
            pkg="$relpath"
            ;;
    esac
    # Deduplicate
    case " $PACKAGES " in
        *" $pkg "*) ;;
        *) PACKAGES="$PACKAGES $pkg" ;;
    esac
done

passed=0
failed=0
xfailed=0
run_matched=0
skipped=0
pkgskipped=0
failures=""

# BATCH_MODE: on the double-VM lane (*-int-int), cmd/bni --test re-loads+lowers
# all of cmd/bni + each package's dep tree on EVERY per-package invocation — the
# lane's dominant per-shard floor.  cmd/bni --test is multi-package with a SHARED
# loader, so batching packages into ONE invocation pays the shared core (cmd/bni +
# types/ir/ast) once.  But batching ALL packages per shard loads ALL ~50 package
# impls on EVERY shard — a per-shard-CONSTANT floor no shard count can reduce.  So
# the batch runs a REPRESENTATIVE SUBSET (see the classification loop below):
#   - CHEAP packages (not .split.vm) and the INTINT_WHOLE representative set
#     (types, ir): PACKAGE-sharded — each assigned to ONE shard, with its group
#     (INTINT_LIGHT_GROUPS), by cost (INTINT_LIGHT_COST), running its FULL tests
#     there.  Collected into BATCH_LIGHT_PKGS.
#   - Other .split.vm packages (native/* backends, asm/*, lint/bnlint/bnfmt,
#     parser, irdata): SKIPPED here — priciest at double-VM, covered by the
#     single-VM / native lanes.  (Running ALL ~15 heavies was a ~16-min/shard load
#     floor that blew the 45-min cap; the real fix is bni perf.)  So are the
#     packages a <pkg>.skip-pkg.builder-comp-int-int marker names, for the same
#     reason: the rest of asm/*, cmd/bnc, format, interp, repl.
# An unsharded run (SHARD_COUNT=0) runs the subset full in one batch.  Off under
# --check-xpass (which needs the per-package XPASS detection path).  BATCH_*_SKIPS
# accumulate package-qualified skip patterns (pkg:pattern) for their batch, and
# BATCH_*_ONLY their packages' .only lists (pkg:Name).
BATCH_MODE=0
if [ "$CHECK_XPASS" -eq 0 ]; then
    case "$MODE" in *-int-int) BATCH_MODE=1 ;; esac
fi
# The double-VM representative set: the .split.vm packages whose tests are only
# MODERATELY expensive under double-VM — types (typecheck) and ir (IR build).
# Deliberately EXCLUDES codegen / vm / native-* etc.: their
# tests compile or RUN whole programs, which under the VM-interpreting-the-VM
# becomes ~100× (vm's own tests run a bytecode VM, so double-VM makes them
# VM-on-VM-on-VM) — a full shard of {types,ir,vm,codegen} measured 5h44m locally.
# Running the type-checker + IR builder under the VM still exercises the double-VM
# path thoroughly; codegen/vm/native double-VM coverage waits on bni perf work.
# Each runs whole on one shard, placed by its cost like a cheap package (its tests
# take a few minutes there: on the single VM ir's take 0.9 s and types' 0.1 s),
# rather than on every shard in an invocation of its own, whose load cost each
# shard ~6 min to run 1/N of the tests.  Every other .split.vm package is dropped
# from this lane.
INTINT_WHOLE="pkg/binate/types pkg/binate/ir"
# The packages too heavy to run whole on one shard under the double VM, run in
# parts instead: pkg:K splits the package's tests into K parts, part j (1..K) on a
# shard of its own, as an invocation of its own (cmd/bni --test --shard-index j
# --shard-count K).  The parts take shards in order from a counter of their own
# (part_pos), so no two land on one shard while the counts sum to at most the shard
# count, and each costs one extra load on its shard only.  This lane skips, in every
# package it runs, each test that took 15 s or more there on CI's runners (timed from
# the job logs; the <pkg>.skip.builder-comp-int-int files) -- they run on every other
# lane.  A slow test whose name is part of a faster test's name stays, since a skip
# matches a substring.  check runs here from a fixed list instead
# (pkg-binate-check.only.builder-comp-int-int): its whole suite would take hours, and
# loading all its test files is ~8 min of a part's ~19-min load on CI's runners, both
# growing with the suite.  The list names 50 test files, which a part loads alone (no
# helper they use is in a test file left out), and 797 of their tests that took under
# 15 s here: ~20 min of tests in all, ~22 min a part with its load.  A new check test
# runs on this lane only once it is listed; scripts/hygiene/unittest-only-lists.sh
# checks that each listed name is in the package and that no listed file uses one left
# out.  irgen's ~920 tests take ~22 min, past what one shard holds beside its ~20-min
# load; link's ~530 take ~16, which one shard holds beside its load, so it runs whole,
# as a light package.  Unsharded, these run whole in the light batch.
INTINT_PARTS="pkg/binate/check:2 pkg/binate/irgen:2"
# A shard's light packages run in one batch, which first loads all they import, and most
# of that is shared: bni loads cmd/bni's imports, or pkg/binate/native's, in about half
# the time all the light packages' take, and pkg/binate/link's in about a quarter.  So
# the light packages that take several minutes or more to load on their own run with
# the stack they load, as a group (INTINT_LIGHT_GROUPS: a `name:` word, the name a
# shell name, then the group's packages), and the others, which load in a minute or
# two, go by their cost alone; a new light package slow to load on its own joins the
# group of the stack it loads.  On a shard that runs a part, a light batch is a second
# load for a few minutes of tests, so the groups and packages go only to the shards that
# run no part, when there are any.  Among those they go by their cost, so that none
# carries more than its share: INTINT_LIGHT_COST is a group's or a package's time on
# the lane, its load and its tests, in minutes on a typical one of CI's runners, 1 for
# one not listed -- a group's tests from the job logs, and its load from bni's native
# load of the group, scaled by the light shards' loads in the job logs against theirs.
# INTINT_PART_COST is a part's, from the job logs, which counts only when every shard
# runs a part.  After the loop, each group or package in turn -- the costliest first,
# ties by name -- goes to the shard (of those with no part, when there are any) whose
# parts, groups and packages so far cost least (ties: the lowest index); every shard
# computes the same assignment and keeps its own share.
INTINT_PART_COST="pkg/binate/check:25 pkg/binate/irgen:32"
INTINT_LIGHT_GROUPS="bni: cmd/bni cmd/bnld
native: pkg/binate/native pkg/binate/iropt pkg/binate/native/blockplan pkg/binate/optflags
pkg/binate/native/fold pkg/binate/native/callconv pkg/binate/native/inplace
pkg/binate/irbuild pkg/binate/irgather pkg/binate/ir pkg/binate/iriface
link: pkg/binate/link cmd/bnas"
INTINT_LIGHT_COST="native:33 bni:28 link:28"
# A group's name names the variables its packages gather in (b_gp_<name>, ...).
for b_w in $INTINT_LIGHT_GROUPS; do
    case "$b_w" in
    *:)
        case "${b_w%:}" in
        "" | [0-9]* | *[!A-Za-z0-9_]*)
            echo "run.sh: INTINT_LIGHT_GROUPS: '${b_w%:}' is not a shell name" >&2
            exit 2 ;;
        esac ;;
    esac
done
# intint_cost <table> <pkg>: pkg's cost in table, 1 if it is not listed.
intint_cost() {
    for c_entry in $1; do
        case "$c_entry" in "$2:"*) echo "${c_entry##*:}"; return ;; esac
    done
    echo 1
}
INTINT_LIGHT_CANDS=""
part_pos=0
BATCH_PART_PKGS=""
BATCH_PART_SKIPS=""
BATCH_PART_ONLY=""
BATCH_LIGHT_PKGS=""
BATCH_LIGHT_SKIPS=""
BATCH_LIGHT_ONLY=""

# Counter for the shard's modulo selection.  Incremented for every
# package that survives the substring filter (i.e. would have been
# run absent the --shard flag), so the same shard config produces a
# stable subset regardless of which filters are active.
shard_pos=0

for pkg in $PACKAGES; do
    # Apply filters (substring match on package path)
    if [ $# -gt 0 ]; then
        match=0
        for f in "$@"; do
            case "$pkg" in *"$f"*) match=1; break;; esac
        done
        if [ "$match" -eq 0 ]; then
            skipped=$((skipped + 1))
            continue
        fi
    fi

    # Package key (pkg/binate/ir -> pkg-binate-ir), used by all the marker
    # files below (xfail / skip-pkg / skip / split).
    xfail_key="$(echo "$pkg" | tr '/' '-')"

    # BATCH path (double-VM lane): collect non-excluded packages into the light or
    # heavy batch (see BATCH_MODE above) instead of running each individually.
    # Exclusions (native-only / xfail / skip-pkg) are still decided per package.
    # Bypasses the per-package shard-select / split / runner_test below.
    if [ "$BATCH_MODE" -eq 1 ]; then
        # Native-only packages are injected (not interpreted) under the VM;
        # pkg/std/debug is the deliberate exception (its BC_STACK_FRAMES path is
        # the point).  See the non-batch native-only block below.
        case "$pkg" in
            pkg/std/debug) : ;;
            pkg/std/*|pkg/builtins/rt|pkg/builtins/startup)
                pkgskipped=$((pkgskipped + 1))
                continue ;;
        esac
        # xfail: expected to fail here — keep it OUT of the batch (a real failure
        # among passing packages would obscure it).  --check-xpass already
        # disables BATCH_MODE, so this is the plain skip-the-xfailed-package case.
        b_xf="$SCRIPT_DIR/${xfail_key}.xfail.${MODE}"
        [ -f "$b_xf" ] || b_xf="$SCRIPT_DIR/${xfail_key}.xfail.all"
        if [ -f "$b_xf" ]; then
            xfailed=$((xfailed + 1))
            continue
        fi
        # skip-pkg: omitted from this lane (too slow / no added coverage).
        if [ -f "$SCRIPT_DIR/${xfail_key}.skip-pkg.${MODE}" ]; then
            pkgskipped=$((pkgskipped + 1))
            continue
        fi
        # This package's per-test .skip patterns, qualified as pkg:pattern so they
        # only affect THIS package in the shared batch.
        b_sf="$SCRIPT_DIR/${xfail_key}.skip.${MODE}"
        b_pkg_skips=""
        if [ -f "$b_sf" ]; then
            for b_pat in $(tr ',' ' ' < "$b_sf"); do
                b_pkg_skips="$b_pkg_skips,$pkg:$b_pat"
            done
        fi
        # Its .only allow-list (one test name a line), qualified the same way.
        b_of="$SCRIPT_DIR/${xfail_key}.only.${MODE}"
        b_pkg_only=""
        if [ -f "$b_of" ]; then
            for b_name in $(grep -v '^#' "$b_of"); do
                b_pkg_only="$b_pkg_only,$pkg:$b_name"
            done
        fi
        # int-int representative subset: the double-VM lane runs only the
        # INTINT_WHOLE set and the cheap (non-.split.vm) packages, each whole on
        # one shard, and the INTINT_PARTS packages in parts.  Every OTHER
        # .split.vm package — codegen, vm, the native/* backends, asm/*, lint/
        # bnlint/bnfmt, parser, irdata — is SKIPPED here: their tests compile or
        # RUN whole programs, which is pathological under the VM-interpreting-the-
        # VM (native/arm32's 353 tests alone > 25 min; a shard of {types,ir,vm,
        # codegen} took 5h44m — vm's own tests run a VM, so double-VM is
        # VM-on-VM-on-VM).  Their coverage comes from the single-VM (-int /
        # -comp-int) and native lanes; the double-VM path itself is package-
        # agnostic, so running the type-checker + IR builder under it exercises it.
        # TODO: the real fix is VM execution speed (explorations/claude-todo.md,
        # "VM execution speed (bni)"); until then this subset keeps the lane green
        # and useful.  int-int-specific — the single-VM
        # lanes have no such cost and still use .split.vm via the non-batch
        # shard-selection below.
        b_split="$SCRIPT_DIR/${xfail_key}.split.${MODE}"
        if [ ! -f "$b_split" ]; then
            case "$MODE" in *int*) b_split="$SCRIPT_DIR/${xfail_key}.split.vm" ;; esac
        fi
        b_is_whole=0
        case " $INTINT_WHOLE " in *" $pkg "*) b_is_whole=1 ;; esac
        b_parts=0
        for b_pp in $INTINT_PARTS; do
            case "$b_pp" in "$pkg:"*) b_parts="${b_pp##*:}" ;; esac
        done
        if [ "$SHARD_COUNT" -eq 0 ]; then
            # Unsharded: run the subset (INTINT_WHOLE, INTINT_PARTS + cheap) full in one
            # batch, but still exclude the non-subset expensive (.split.vm) packages.
            if [ "$b_is_whole" -eq 0 ] && [ "$b_parts" -eq 0 ] && [ -f "$b_split" ]; then
                pkgskipped=$((pkgskipped + 1)); continue
            fi
            BATCH_LIGHT_PKGS="$BATCH_LIGHT_PKGS $pkg"
            BATCH_LIGHT_SKIPS="$BATCH_LIGHT_SKIPS$b_pkg_skips"
            BATCH_LIGHT_ONLY="$BATCH_LIGHT_ONLY$b_pkg_only"
            continue
        fi
        if [ "$b_parts" -gt 0 ]; then
            # Split into parts: part j on the shard part_pos picks, as pkg:j:K.
            b_pj=1
            b_pcost=$(intint_cost "$INTINT_PART_COST" "$pkg")
            while [ "$b_pj" -le "$b_parts" ]; do
                if [ $((part_pos % SHARD_COUNT)) -eq $((SHARD_IDX - 1)) ]; then
                    BATCH_PART_PKGS="$BATCH_PART_PKGS $pkg:$b_pj:$b_parts"
                    BATCH_PART_SKIPS="$BATCH_PART_SKIPS$b_pkg_skips"
                    BATCH_PART_ONLY="$BATCH_PART_ONLY$b_pkg_only"
                fi
                b_k=$((part_pos % SHARD_COUNT + 1))
                eval "b_load_$b_k=\$((\${b_load_$b_k:-0} + b_pcost))"
                eval "b_haspart_$b_k=1"
                part_pos=$((part_pos + 1))
                b_pj=$((b_pj + 1))
            done
            continue
        fi
        if [ "$b_is_whole" -eq 0 ] && [ -f "$b_split" ]; then
            # Expensive but NOT in the int-int subset: skip for this lane.
            pkgskipped=$((pkgskipped + 1)); continue
        fi
        # A cheap package or an INTINT_WHOLE one: package-shard — it runs whole on ONE
        # shard, chosen by cost after the loop (INTINT_LIGHT_COST), with its skips and
        # allow-list beside it; a member of an INTINT_LIGHT_GROUPS group goes with its
        # group, gathered here in b_gp_<name>, b_gs_<name> and b_go_<name>.
        b_grp=""
        b_cur=""
        for b_w in $INTINT_LIGHT_GROUPS; do
            case "$b_w" in *:) b_cur="${b_w%:}" ;; "$pkg") b_grp="$b_cur" ;; esac
        done
        if [ -n "$b_grp" ]; then
            eval "b_gp_$b_grp=\"\${b_gp_$b_grp:-} \$pkg\""
            eval "b_gs_$b_grp=\"\${b_gs_$b_grp:-}\$b_pkg_skips\""
            eval "b_go_$b_grp=\"\${b_go_$b_grp:-}\$b_pkg_only\""
        else
            INTINT_LIGHT_CANDS="$INTINT_LIGHT_CANDS
$(intint_cost "$INTINT_LIGHT_COST" "$pkg") $pkg|$b_pkg_skips|$b_pkg_only"
        fi
        continue
    fi

    # Shard selection.  By default a package lands on ONE shard by position
    # (shard_pos % n == i - 1), whole.  But a package marked
    # <pkg-key>.split.<mode> has its TESTS split across ALL shards instead: it
    # runs on every shard, forwarding TEST_SHARD_IDX/TEST_SHARD_COUNT to the test
    # runner (bni --test --shard-index/--shard-count runs `pos % count == idx-1`
    # of the package's tests).  That spreads a single package too heavy to fit one
    # shard, rather than SKIPPING it (which loses its double-VM coverage).  Only
    # the bni-based runners honor the forwarded shard; other modes ignore it.
    # Packages dropped by position-sharding are NOT counted in `skipped` (another
    # shard runs them).
    # A per-mode <pkg-key>.split.<mode> marks one package; <pkg-key>.split.vm marks
    # it for EVERY VM mode (any mode with an `int` leg — single or double VM), the
    # ones where compile-heavy packages blow the shard timeout.  (Splitting a
    # package that would have fit is harmless — it just runs its tests in slices.)
    split_file="$SCRIPT_DIR/${xfail_key}.split.${MODE}"
    if [ ! -f "$split_file" ]; then
        case "$MODE" in *int*) split_file="$SCRIPT_DIR/${xfail_key}.split.vm" ;; esac
    fi
    TEST_SHARD_IDX=""
    TEST_SHARD_COUNT=""
    if [ "$SHARD_COUNT" -gt 0 ]; then
        if [ -f "$split_file" ]; then
            TEST_SHARD_IDX="$SHARD_IDX"
            TEST_SHARD_COUNT="$SHARD_COUNT"
            shard_pos=$((shard_pos + 1))
        elif [ $((shard_pos % SHARD_COUNT)) -ne $((SHARD_IDX - 1)) ]; then
            shard_pos=$((shard_pos + 1))
            continue
        else
            shard_pos=$((shard_pos + 1))
        fi
    fi
    export TEST_SHARD_IDX TEST_SHARD_COUNT

    # Native-only packages are ALWAYS injected (native) in production — the
    # bytecode VM never interprets them.  Unit-testing one under an interpreter
    # mode lowers the package itself to bytecode, a configuration that never
    # ships (and for a __c_call package like pkg/std/os the --test runner rejects
    # it at the frontend — TypecheckPackages sets Checker.Interpreted — as a clean
    # "cannot be interpreted" error rather than running).  The set:
    # pkg/std/* (the injected stdlib) plus pkg/builtins/{rt,startup} (native
    # substrate — rt uses __c_call for malloc/free/exit/…; startup's entry glue
    # _entry is a __c_call'ing c_export'd `main`).  Skip them under the int
    # modes; the stdlib's cross-mode coverage is the conformance/stdlib suite
    # (run.sh under conformance/, where the stdlib is INJECTED), and rt's/startup's
    # logic is covered by their compiled-mode unit tests.  This is a by-design
    # exclusion, NOT a perf .skip-pkg nor a failure .xfail.
    #
    # pkg/std/debug is the deliberate exception: it is the one stdlib package
    # EXEMPT from native injection (scripts/hygiene/stdlib-injected.sh), so under
    # the VM its _stack_frames intrinsic lowers to BC_STACK_FRAMES and walks the
    # VM's own frame stack.  Interpreting it is the POINT — that is how the
    # bytecode stack-capture path gets exercised; injecting/skipping it would
    # bypass exactly the code the test verifies.  So it must NOT be skipped here.
    case "$MODE" in
        *int*)
            case "$pkg" in
                pkg/std/debug)
                    : # fall through — interpret it (see above)
                    ;;
                pkg/std/*|pkg/builtins/rt|pkg/builtins/startup)
                    if [ "$VERBOSE" -eq 1 ]; then
                        echo "SKIP-NATIVE-INT: $pkg (native-only, injected not interpreted)"
                    elif [ "$QUIET" -eq 0 ]; then
                        printf "s"
                    fi
                    pkgskipped=$((pkgskipped + 1))
                    continue
                    ;;
            esac
            ;;
    esac

    # Check for xfail.  is_xfail records that this package carries a marker so
    # the result handler can interpret pass/fail as XPASS/XFAIL.  (xfail_key was
    # computed above, at the shard-selection step.)
    xfail_file="$SCRIPT_DIR/${xfail_key}.xfail.${MODE}"
    # A mode-independent <pkg>.xfail.all marks a package expected to fail in
    # EVERY mode — one marker instead of one per mode. A mode-specific
    # .xfail.<mode> takes precedence (more specific reason). ("all" = every
    # mode, not the scripts/modesets/all set, which omits native_x64_darwin.)
    [ -f "$xfail_file" ] || xfail_file="$SCRIPT_DIR/${xfail_key}.xfail.all"
    is_xfail=0
    if [ -f "$xfail_file" ]; then
        reason="$(cat "$xfail_file")"
        if [ "$CHECK_XPASS" -eq 0 ]; then
            # Default: skip the xfailed package without running it (it may
            # hang or be slow).
            if [ "$VERBOSE" -eq 1 ]; then
                echo "XFAIL: $pkg ($reason)"
            elif [ "$QUIET" -eq 0 ]; then
                printf "x"
            fi
            xfailed=$((xfailed + 1))
            continue
        fi
        # --check-xpass: run it anyway so a now-passing package surfaces as an
        # XPASS (stale marker) below.
        is_xfail=1
    fi

    # Whole-package skip file: <pkg-key>.skip-pkg.<mode>.  Distinct from
    # .xfail (which asserts the package FAILS — skipped by default, but run
    # under --check-xpass, which XPASS-errors if it now passes) and from
    # .skip (which drops individual tests but still runs the package):
    # .skip-pkg omits the whole package from this mode
    # because it is too slow to run here (a pathological double-VM blowup
    # that times out the shard).  It is NOT a failure — the tests pass,
    # they're just not run in this lane — and it is tracked for re-adding
    # once the package is optimized.  Contents are a one-line reason.
    skippkg_file="$SCRIPT_DIR/${xfail_key}.skip-pkg.${MODE}"
    if [ -f "$skippkg_file" ]; then
        reason="$(cat "$skippkg_file")"
        if [ "$VERBOSE" -eq 1 ]; then
            echo "SKIP-PKG: $pkg ($reason)"
        elif [ "$QUIET" -eq 0 ]; then
            printf "s"
        fi
        pkgskipped=$((pkgskipped + 1))
        continue
    fi

    # Per-test skip file: <pkg-key>.skip.<mode>.  Contents are a
    # substring pattern; tests whose name contains the pattern are
    # skipped (passed as --skip to the runner).  The bni-based runners
    # (builder-comp-int, builder-comp-int-int, builder-comp-comp-int) and
    # the arm32 ones (builder-comp_arm32_baremetal, builder-comp_arm32_linux)
    # honor this; other modes ignore SKIP_FILTER.
    skip_file="$SCRIPT_DIR/${xfail_key}.skip.${MODE}"
    SKIP_FILTER=""
    if [ -f "$skip_file" ]; then
        SKIP_FILTER="$(cat "$skip_file")"
    fi
    export SKIP_FILTER

    # Per-test allow-list file: <pkg-key>.only.<mode>, one test name a line, passed
    # as pkg:Name parts in --only by the bni-based runners (builder-comp-int,
    # builder-comp-int-int, builder-comp-comp-int).  In any other mode the package
    # fails here, rather than run the tests its list leaves out.
    only_file="$SCRIPT_DIR/${xfail_key}.only.${MODE}"
    ONLY_FILTER=""
    if [ -f "$only_file" ]; then
        case "$MODE" in
            *-int) : ;;
            *)
                echo ""
                echo "FAIL: $pkg ($only_file: a .only list needs a bni-based mode, *-int)"
                failed=$((failed + 1))
                failures="$failures $pkg"
                continue ;;
        esac
        for o_name in $(grep -v '^#' "$only_file"); do
            ONLY_FILTER="$ONLY_FILTER,$pkg:$o_name"
        done
        ONLY_FILTER="${ONLY_FILTER#,}"
    fi
    export ONLY_FILTER

    # Run tests with timing
    start_time=$(date +%s)
    if [ "$VERBOSE" -eq 1 ]; then echo "STARTING: $pkg"; fi
    output=$(guard_pkg_run runner_test "$pkg" 2>&1)
    rc=$?
    killed=$(guard_reason)
    if [ -n "$RUN_FILTER" ] && printf '%s\n' "$output" | grep -Eq '[1-9][0-9]* (passed|tests)'; then
        run_matched=1
    fi
    if [ -n "$killed" ]; then
        output="$(printf '%s\nkilled: over its %s' "$output" "$killed")"
    fi
    end_time=$(date +%s)
    elapsed=$((end_time - start_time))

    if [ $rc -eq 0 ]; then
        if [ "$is_xfail" -eq 1 ]; then
            # --check-xpass: an xfailed package passed — stale marker.
            if [ "$QUIET" -eq 0 ] || [ "$VERBOSE" -eq 1 ]; then
                echo ""
                echo "XPASS: $pkg [${elapsed}s] (passed despite xfail marker — stale xfail?)"
            fi
            failed=$((failed + 1))
            failures="$failures $pkg(XPASS)"
        else
            count=$(echo "$output" | grep -o '[0-9]* passed' | head -1)
            if [ "$VERBOSE" -eq 1 ]; then
                echo "PASS: $pkg ($count) [${elapsed}s]"
            elif [ "$QUIET" -eq 0 ]; then
                printf "."
            fi
            passed=$((passed + 1))
        fi
    else
        if [ "$is_xfail" -eq 1 ]; then
            # --check-xpass: an xfailed package failed as expected.
            if [ "$VERBOSE" -eq 1 ]; then
                echo "XFAIL: $pkg ($reason) [${elapsed}s]"
            elif [ "$QUIET" -eq 0 ]; then
                printf "x"
            fi
            xfailed=$((xfailed + 1))
        else
            if [ "$QUIET" -eq 0 ] || [ "$VERBOSE" -eq 1 ]; then
                echo ""
                echo "FAIL: $pkg [${elapsed}s]"
                echo "$output" | sed 's/^/  /'
            fi
            failed=$((failed + 1))
            failures="$failures $pkg"
        fi
    fi
done

# The int-int lane's light groups and packages, by cost (INTINT_LIGHT_COST): each in
# turn to the shard whose load so far is least -- of the shards that run no part, when
# there are any -- this shard keeping its own.  A group that holds a light package is
# one candidate, its packages, skips and allow-lists together.
if [ "$BATCH_MODE" -eq 1 ] && [ "$SHARD_COUNT" -gt 0 ]; then
    for b_w in $INTINT_LIGHT_GROUPS; do
        case "$b_w" in *:) ;; *) continue ;; esac
        b_cur="${b_w%:}"
        eval "b_gp=\${b_gp_$b_cur:-}; b_gs=\${b_gs_$b_cur:-}; b_go=\${b_go_$b_cur:-}"
        if [ -n "$b_gp" ]; then
            INTINT_LIGHT_CANDS="$INTINT_LIGHT_CANDS
$(intint_cost "$INTINT_LIGHT_COST" "$b_cur")$b_gp|$b_gs|$b_go"
        fi
    done
fi
if [ "$BATCH_MODE" -eq 1 ] && [ "$SHARD_COUNT" -gt 0 ] && [ -n "$INTINT_LIGHT_CANDS" ]; then
    # b_free is 1 when some shard runs no part; then only such shards take light packages.
    b_free=0
    b_k=1
    while [ "$b_k" -le "$SHARD_COUNT" ]; do
        eval "b_p=\${b_haspart_$b_k:-0}"
        if [ "$b_p" -eq 0 ]; then b_free=1; fi
        b_k=$((b_k + 1))
    done
    b_sorted=$(printf '%s\n' "$INTINT_LIGHT_CANDS" | grep -v '^$' | LC_ALL=C sort -k1,1nr -k2,2)
    while read -r b_cost b_entry; do
        b_best=0
        b_best_load=0
        b_k=1
        while [ "$b_k" -le "$SHARD_COUNT" ]; do
            eval "b_l=\${b_load_$b_k:-0}; b_p=\${b_haspart_$b_k:-0}"
            if [ "$b_free" -eq 0 ] || [ "$b_p" -eq 0 ]; then
                if [ "$b_best" -eq 0 ] || [ "$b_l" -lt "$b_best_load" ]; then
                    b_best=$b_k
                    b_best_load=$b_l
                fi
            fi
            b_k=$((b_k + 1))
        done
        eval "b_load_$b_best=\$((b_best_load + b_cost))"
        if [ "$b_best" -eq "$SHARD_IDX" ]; then
            b_rest="${b_entry#*|}"
            BATCH_LIGHT_PKGS="$BATCH_LIGHT_PKGS ${b_entry%%|*}"
            BATCH_LIGHT_SKIPS="$BATCH_LIGHT_SKIPS${b_rest%%|*}"
            BATCH_LIGHT_ONLY="$BATCH_LIGHT_ONLY${b_rest#*|}"
        fi
    done <<EOF
$b_sorted
EOF
fi

# Run the collected batches (double-VM lane), then map cmd/bni's per-package
# ok/FAIL/? lines back to the tallies.  The LIGHT batch (already package-sharded to
# this shard) runs its packages' FULL tests (no --shard) in one invocation, and each
# part (pkg:j:K) runs in one of its own.  Each cmd/bni load pays the shared core
# (cmd/bni + types/ir/ast) once for its whole batch, so a shard's floor is core + its
# light subset's impls, not all ~50 impls.  Output is tee'd to a temp file when verbose (live progress in CI; a
# diagnosable tail survives a timeout) and grepped afterward.
if [ "$BATCH_MODE" -eq 1 ] && { [ -n "$BATCH_LIGHT_PKGS" ] || [ -n "$BATCH_PART_PKGS" ]; }; then
    b_tmp="$(mktemp)"
    : > "$b_tmp"
    # emit_batch runs one batch, appending its output to $b_tmp; streams live to
    # stdout when verbose (CI passes -v), else silent-to-file.
    # A batch the guard kills ends with its reason and counts as a failure of its own
    # (b_kills): its packages may all have printed their results before the kill, or
    # another part of a package split into parts may have printed the one result.
    b_kills=0
    emit_batch() {
        if [ "$VERBOSE" -eq 1 ]; then
            guard_pkg_run runner_test_batch "$1" "$2" "$3" "$4" "$5" "$6" 2>&1 | tee -a "$b_tmp"
        else
            guard_pkg_run runner_test_batch "$1" "$2" "$3" "$4" "$5" "$6" >> "$b_tmp" 2>&1
        fi
        b_killed=$(guard_reason)
        if [ -n "$b_killed" ]; then
            echo "killed: over its $b_killed" | tee -a "$b_tmp"
            b_kills=$((b_kills + 1))
        fi
    }
    b_start=$(date +%s)
    if [ -n "$BATCH_LIGHT_PKGS" ]; then
        b_ln=$(echo $BATCH_LIGHT_PKGS | wc -w | tr -d ' ')
        if [ "$VERBOSE" -eq 1 ]; then echo "STARTING (batched light/full): $b_ln packages"; fi
        emit_batch "$BATCH_LIGHT_PKGS" "${BATCH_LIGHT_SKIPS#,}" "${BATCH_LIGHT_ONLY#,}" 0
    fi
    # Each part (pkg:j:K) of a package split into parts runs on its own.
    b_part_names=""
    for b_part in $BATCH_PART_PKGS; do
        b_ppkg="${b_part%%:*}"
        b_prest="${b_part#*:}"
        if [ "$VERBOSE" -eq 1 ]; then echo "STARTING (batched part ${b_prest%%:*}-of-${b_prest#*:}): $b_ppkg"; fi
        emit_batch "$b_ppkg" "${BATCH_PART_SKIPS#,}" "${BATCH_PART_ONLY#,}" part "${b_prest%%:*}" \
            "${b_prest#*:}"
        b_part_names="$b_part_names $b_ppkg"
    done
    b_elapsed=$(( $(date +%s) - b_start ))
    if [ "$VERBOSE" -eq 1 ]; then echo "batched run: ${b_elapsed}s"; fi
    for p in $BATCH_LIGHT_PKGS $b_part_names; do
        # cmd/bni prints one line per package: `FAIL<TAB>pkg`, `ok  <TAB>pkg<TAB>…`,
        # or `?   <TAB>pkg<TAB>[no test functions]` (also `ok` with the full count
        # for a heavy package whose tests all fell on other shards).  A package with
        # NO line means the batch died before reaching it — count that a failure.
        if grep -q "^FAIL	${p}$" "$b_tmp"; then
            failed=$((failed + 1))
            failures="$failures $p"
            if [ "$QUIET" -eq 0 ] || [ "$VERBOSE" -eq 1 ]; then
                echo ""
                echo "FAIL: $p (batched)"
            fi
        elif grep -q "^ok  	${p}	" "$b_tmp"; then
            passed=$((passed + 1))
            if [ "$VERBOSE" -eq 1 ]; then echo "PASS: $p (batched)"; fi
        elif grep -q "^?   	${p}	" "$b_tmp"; then
            passed=$((passed + 1))
        else
            failed=$((failed + 1))
            failures="$failures $p(no-result)"
            if [ "$QUIET" -eq 0 ] || [ "$VERBOSE" -eq 1 ]; then
                echo ""
                echo "FAIL: $p (batched — no per-package result; batch aborted?)"
            fi
        fi
    done
    # Non-verbose runs did not stream the output; on failure surface its tail so
    # the batch abort / failing package is diagnosable.  (Verbose already streamed
    # everything via tee.)
    if [ "$b_kills" -gt 0 ]; then
        failed=$((failed + b_kills))
        failures="$failures batch(killed)"
    fi
    if [ "$failed" -gt 0 ] && [ "$QUIET" -eq 0 ] && [ "$VERBOSE" -eq 0 ]; then
        tail -20 "$b_tmp" | sed 's/^/  /'
    fi
    if [ -n "$RUN_FILTER" ] && grep -Eq '[1-9][0-9]* (passed|tests)' "$b_tmp"; then
        run_matched=1
    fi
    rm -f "$b_tmp"
fi

if [ "$VERBOSE" -eq 0 ] && [ "$QUIET" -eq 0 ]; then
    echo ""
fi
echo ""
shard_suffix=""
if [ "$SHARD_COUNT" -gt 0 ]; then
    shard_suffix=" (shard $SHARD_IDX/$SHARD_COUNT)"
fi
echo "=== Summary ($MODE)$shard_suffix: $passed passed, $failed failed, $xfailed xfail, $skipped skipped, $pkgskipped pkg-skipped ==="
if [ $failed -gt 0 ]; then
    echo "Failures:$failures"
    exit 1
fi
if [ -n "$RUN_FILTER" ] && [ "$run_matched" -eq 0 ]; then
    echo "No test matched --run $RUN_FILTER"
    exit 1
fi
