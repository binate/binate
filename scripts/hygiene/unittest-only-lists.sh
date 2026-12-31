#!/bin/sh
# Usage: ./scripts/hygiene/unittest-only-lists.sh
#
# Checks each per-test allow-list, scripts/unittest/<pkg-key>.only.<mode> (see
# scripts/unittest/run.sh), against its package's test files.  A list names test
# files (<name>_test.bn), the only ones the package then loads, and under each
# file the Test* functions of it that run.  A list gone wrong fails its lane, and
# only after the change that broke it has landed, so this check fails first:
#   - the list is for a bni-based mode (*-int) and a package with tests, and
#     names something (an empty list runs the whole package);
#   - each name is a test file of the package, or a Test* function with no
#     parameters of the file it is listed under, and is listed once;
#   - no listed file names a declaration of a test file left out, so the listed
#     files compile alone.
# A list that names no file loads them all, and its tests may be in any file.
#
# The last check reads names, not scopes: a listed file naming anything a
# left-out test file declares at top level -- a local or a field of the same
# name included -- counts as using it, so the check can ask for a file the
# listed one does not need (then rename the local or field).  A method a test
# file gives a type a test file declares counts as a declaration of that type
# (its name is common, its type is not), and one it gives a type of the
# package itself as a declaration of its own name; a file holding an impl of
# a type uses every test file that gives the type methods.  An impl counts as
# a declaration of its type and of each interface it lists, so the one thing
# the reading misses is an impl a listed file reaches with neither named.
# Comments, strings and character literals are not read.
#
# Exit code: 1 if any list is wrong, 0 otherwise.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BINATE_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
UNITTEST_DIR="$BINATE_DIR/scripts/unittest"

# The awk program reads the list, then the package's test files, and reports
# on the list.  Its own text holds no single quote (the shell quotes it); awk
# gets the quote character as q.
CHECK_LIST='
function err(msg) { print lname ": " msg; nerr++ }
function bname(p) { sub(/.*\//, "", p); return p }

# code(s): s with its comments, strings and character literals blanked.
# inblock carries an open block comment from one line to the next.
function code(s,    out, c, d, i, n) {
    out = ""
    while (s != "") {
        if (inblock) {
            i = index(s, "*/")
            if (i == 0) return out
            s = substr(s, i + 2); inblock = 0; out = out " "
            continue
        }
        if (!match(s, special)) return out s
        out = out substr(s, 1, RSTART - 1)
        c = substr(s, RSTART, 1)
        s = substr(s, RSTART + 1)
        if (c == "/") {
            d = substr(s, 1, 1)
            if (d == "/") return out
            if (d == "*") { inblock = 1; s = substr(s, 2); continue }
            out = out "/"
            continue
        }
        n = length(s)
        for (i = 1; i <= n; i++) {
            d = substr(s, i, 1)
            if (d == "\\") { i++; continue }
            if (d == c) break
        }
        s = substr(s, i + 1); out = out " "
    }
    return out
}

function declare(f, nm) {
    if (nm == "" || nm == "_" || (f, nm) in owns) return
    owns[f, nm] = 1
    declby[nm] = declby[nm] " " f
}

# lastword(s): the last identifier in s, before any type arguments.
function lastword(s,    n, w) {
    sub(/\[.*/, "", s)
    n = split(s, w, /[^A-Za-z0-9_]+/)
    while (n > 0 && (w[n] == "" || w[n] == "readonly")) n--
    return n > 0 ? w[n] : ""
}

# names(f, s, kind): declare the names a var, const or type spec s starts with.
function names(f, s, kind,    n, w, i) {
    sub(/^[ \t]+/, "", s)
    if (!match(s, /^[A-Za-z_][A-Za-z0-9_]*([ \t]*,[ \t]*[A-Za-z_][A-Za-z0-9_]*)*/)) return
    n = split(substr(s, 1, RLENGTH), w, /[ \t]*,[ \t]*/)
    for (i = 1; i <= n; i++) {
        declare(f, w[i])
        if (kind == "type") istype[w[i]] = 1
    }
}

function uses(f, s,    w) {
    while (match(s, /[A-Za-z0-9_]+/)) {
        w = substr(s, RSTART, RLENGTH); s = substr(s, RSTART + RLENGTH)
        if (w ~ /^[0-9]/ || (f, w) in used) continue
        used[f, w] = 1
        usedby[f] = usedby[f] " " w
    }
}

BEGIN { special = "[\"" q "/]" }

FILENAME == list {
    if ($0 ~ /^#/) next
    for (i = 1; i <= NF; i++) {
        w = $i
        if (w in listedw) { err("lists " w " twice"); continue }
        listedw[w] = 1
        if (w ~ /^[A-Za-z0-9_]+_test\.bn$/) { lf[++nlf] = w; listed[w] = 1; cur = w }
        else if (w ~ /^Test[A-Za-z0-9_]*$/) { lt[++nlt] = w; under[w] = cur }
        else err(w " is neither a Test function nor a _test.bn file")
    }
    next
}

FNR == 1 { f = bname(FILENAME); isfile[f] = 1; ingroup = ""; inblock = 0 }

{
    lines[f]++
    t = code($0)
    if (ingroup != "") {
        if (t ~ /^\)/) ingroup = ""
        else if (t ~ /^\t[A-Za-z_]/) names(f, t, ingroup)
    } else if (t ~ /^func[ \t]*\(/) {
        # A method: kept for the END block, which knows every type the test files declare.
        r = t; sub(/^func[ \t]*\(/, "", r)
        recv = r; sub(/\).*/, "", recv)
        sub(/^[^)]*\)[ \t]*/, "", r)
        if (match(r, /^[A-Za-z_][A-Za-z0-9_]*/)) {
            mfile[++nmeth] = f; mrecv[nmeth] = lastword(recv); mname[nmeth] = substr(r, 1, RLENGTH)
        }
    } else if (t ~ /^func[ \t]/) {
        r = t; sub(/^func[ \t]+/, "", r)
        if (match(r, /^[A-Za-z_][A-Za-z0-9_]*/)) declare(f, substr(r, 1, RLENGTH))
        if (match(r, /^Test[A-Za-z0-9_]*[ \t]*\([ \t]*\)/)) {
            nm = substr(r, 1, RLENGTH); sub(/[ \t]*\(.*/, "", nm); tests[f, nm] = 1
        }
    } else if (t ~ /^(type|var|const)[ \t]*\(/) {
        ingroup = t; sub(/[ \t]*\(.*/, "", ingroup)
    } else if (t ~ /^(type|var|const)[ \t]/) {
        kind = t; sub(/[ \t].*/, "", kind)
        r = t; sub(/^(type|var|const)[ \t]+/, "", r); names(f, r, kind)
    } else if (t ~ /^interface[ \t]/) {
        r = t; sub(/^interface[ \t]+/, "", r)
        if (match(r, /^[A-Za-z_][A-Za-z0-9_]*/)) declare(f, substr(r, 1, RLENGTH))
    } else if (t ~ /^impl[ \t]/) {
        r = t; sub(/^impl[ \t]+/, "", r)
        ifaces = r; sub(/^[^:]*:/, "", ifaces); sub(/:.*/, "", r)
        while (sub(/\[[^][]*\]/, "", ifaces)) {}
        ifile[++nimpl] = f; itype[nimpl] = lastword(r); declare(f, itype[nimpl])
        n = split(ifaces, iw, /,/)
        for (i = 1; i <= n; i++) declare(f, lastword(iw[i]))
    }
    uses(f, t)
}

END {
    for (i = 1; i <= nlf; i++)
        if (!(lf[i] in isfile)) err(lf[i] " is not a test file of " pkg)
    for (i = 1; i <= nlt; i++) {
        w = lt[i]; g = under[w]
        if (g != "") {
            if ((g in isfile) && !((g, w) in tests))
                err(w " is not a test function of " g ", the file it is listed under")
            continue
        }
        if (nlf > 0) { err(w " is listed before any test file"); continue }
        found = 0
        for (g in isfile) if ((g, w) in tests) found = 1
        if (!found) err(w " is not a test function in the test files of " pkg)
    }
    if (nlf == 0 && nlt == 0) err("names nothing, and an empty list runs the whole package")
    if (nlf == 0) exit (nerr > 0)

    # A method on a type a test file declares is reached through that type, so
    # its file counts as declaring the type; one on a type of the package itself
    # is reached by its own name.
    for (i = 1; i <= nmeth; i++) {
        declare(mfile[i], (mrecv[i] in istype) ? mrecv[i] : mname[i])
        methodsof[mrecv[i]] = methodsof[mrecv[i]] " " mfile[i]
    }

    # dep[a, b]: a name file a uses that file b declares.
    for (a in usedby) {
        n = split(usedby[a], ws, " ")
        for (j = 1; j <= n; j++) {
            if (!(ws[j] in declby)) continue
            m = split(declby[ws[j]], ds, " ")
            for (k = 1; k <= m; k++) {
                b = ds[k]
                if (b == a || (a, b) in dep) continue
                dep[a, b] = ws[j]
                deps[a] = deps[a] " " b
            }
        }
    }
    # An impl needs every method of its type, though its file may name none.
    for (i = 1; i <= nimpl; i++) {
        a = ifile[i]
        m = split(methodsof[itype[i]], ds, " ")
        for (k = 1; k <= m; k++) {
            b = ds[k]
            if (b == a || (a, b) in dep) continue
            dep[a, b] = itype[i]
            deps[a] = deps[a] " " b
        }
    }
    nmiss = 0
    for (i = 1; i <= nlf; i++) {
        a = lf[i]
        n = split(deps[a], ds, " ")
        for (k = 1; k <= n; k++) {
            b = ds[k]
            if (b in listed) continue
            err(a " names " dep[a, b] ", which " b " declares, and " b " is not listed")
            if (!(b in inset)) { inset[b] = 1; queue[++nmiss] = b }
        }
    }
    if (nmiss == 0) exit (nerr > 0)

    # What listing the missing files would bring in, with every file they use.
    for (i = 1; i <= nmiss; i++) {
        n = split(deps[queue[i]], ds, " ")
        for (k = 1; k <= n; k++) {
            if ((ds[k] in listed) || (ds[k] in inset)) continue
            inset[ds[k]] = 1; queue[++nmiss] = ds[k]
        }
    }
    total = 0; all = ""
    for (i = 1; i <= nmiss; i++) { total += lines[queue[i]]; all = all " " queue[i] }
    print lname ": listing them brings in" all " (" nmiss " files, " total " lines);"
    print lname ": or take the listed files that name them off the list; or, where a name is a"
    print lname ": local or a field of the listed file, not a use of the declaration, rename it."
    exit 1
}
'

status=0
for only in "$UNITTEST_DIR"/*.only.*; do
    [ -f "$only" ] || continue
    lname="${only##*/}"
    key="${lname%%.only.*}"
    mode="${lname#*.only.}"
    case "$mode" in
        *-int) ;;
        *)
            echo "$lname: a .only list needs a bni-based mode (*-int), not $mode"
            status=1
            continue ;;
    esac
    # The package's test directories, named as run.sh names packages.
    dirs=""
    for d in $(find "$BINATE_DIR/pkg" "$BINATE_DIR/cmd" "$BINATE_DIR/impls" -name '*_test.bn' \
            -not -path '*/testdata/*' 2>/dev/null | sed 's#/[^/]*$##' | LC_ALL=C sort -u); do
        rel="${d#"$BINATE_DIR"/}"
        case "$rel" in
            impls/*/pkg/*) pkg="pkg/${rel#*/pkg/}" ;;
            *) pkg="$rel" ;;
        esac
        [ "$(echo "$pkg" | tr '/' '-')" = "$key" ] && dirs="$dirs $d"
    done
    # shellcheck disable=SC2086
    set -- $dirs
    if [ $# -ne 1 ]; then
        echo "$lname: names a package with tests in $# directories (this check reads exactly one)"
        status=1
        continue
    fi
    pdir="$1"
    pkg="${pdir#"$BINATE_DIR"/}"
    awk -v q="'" -v list="$only" -v lname="$lname" -v pkg="$pkg" "$CHECK_LIST" \
        "$only" "$pdir"/*_test.bn || status=1
done

if [ "$status" -ne 0 ]; then
    echo ""
    echo "=== a unit-test .only list is out of step with its package's tests ==="
fi
exit $status
