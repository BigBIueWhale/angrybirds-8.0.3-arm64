#!/usr/bin/env python3
"""loopvar_clobber.py — find `for VAR in ...` loops that clobber a long-lived shell variable.

WHY THIS EXISTS
---------------
verify_claims.sh set `APK=out/angrybirds-8.0.3-arm64.apk` at line 87, and 700 lines later ran

    for APK in out/angrybirds-8.0.3-arm64.apk out/angrybirds-8.0.3-arm64-audio.apk; do

A bash for-loop assigns the GLOBAL. So from that loop onward `$APK` held the *audio* variant, and
two checks that ran afterwards — the permission / de-phone-home check and the lossless-asset check —
read the audio APK while reporting on the shipping one. Both happened to pass on either file, so the
gate reported true conclusions it had not actually established. An accidentally-correct verdict is
precisely what a validation gate exists to prevent.

Nothing about that is specific to this repo, and it is invisible in review: the loop is correct in
isolation, the far-away read is correct in isolation, and only their interaction is wrong.

WHAT IT FLAGS  (all three must hold — this is the exact shape of the bug above)
    1. VAR is assigned before the loop,
    2. VAR is used AFTER the loop's `done`,
    3. VAR is NOT re-assigned between the `done` and that use.
Condition 3 is what keeps the noise down: a short-lived local like `n` or `f` is re-assigned right
before each use, so the stale loop value never reaches a reader.

WHY LOOP EXTENTS ARE TRACKED RATHER THAN GUESSED
A first pass at this used "first assignment" and "last read" line numbers without knowing where the
loop ended, and reported three false positives — including one where the "read after the loop" was
in fact inside the loop body, where the loop variable is exactly what should be read. Nesting depth
is counted here (for/while/until/case/if ... done/esac/fi) so a `done` belonging to an inner loop
does not end the outer one.

LIMITS, STATED PLAINLY: this is a line-based scanner, not a shell parser. It does not understand
`local`, subshells (where an assignment would not escape anyway), heredocs, or a `done` inside a
string. It is a tripwire for one specific, real, previously-shipped defect — not a linter.

    python3 port/validation/loopvar_clobber.py FILE...      # exit 1 if any finding
"""
import re
import sys

OPEN = re.compile(r'^\s*(for|while|until)\b|\bdo\s*$|^\s*if\b|^\s*case\b')
FOR = re.compile(r'^\s*for\s+([A-Za-z_][A-Za-z_0-9]*)\s+in\b')
CLOSE = re.compile(r'^\s*(done|fi|esac)\b')


HEREDOC = re.compile(r'<<-?\s*(["\']?)([A-Za-z_][A-Za-z_0-9]*)\1')


def _blank_heredocs(lines):
    """Replace heredoc BODY lines with '' so they are not parsed as code.

    Line numbers are preserved by blanking rather than removing — a finding that reported the wrong
    line would be worse than no finding, because the reader would go to correct code and conclude the
    tool is noise. Handles <<EOF, <<'EOF', <<"EOF" and <<-EOF (the last allows a tab-indented
    terminator). A `<<` inside a heredoc body is ignored, since the body is not code.
    """
    out, term = [], None
    for ln in lines:
        if term is None:
            m = HEREDOC.search(ln)
            out.append(ln)
            if m and not ln.lstrip().startswith('#'):
                term = m.group(2)
        else:
            out.append('')
            if ln.strip() == term:
                term = None
    return out


def assigns(line, var):
    return re.search(r'(^|;|\s|\()' + re.escape(var) + r'=', line) is not None


def uses(line, var):
    return re.search(r'\$\{?' + re.escape(var) + r'\b', line) is not None


# `read` ASSIGNS ITS NAMES, and not modelling that produced a false positive on the real gate:
# `while read -r h f; do` / `[ -n "$f" ] || continue` was reported as a stale read of an $f set by a
# for-loop 150 lines above, because the scan below walked straight past the `read` — it is neither a
# `VAR=` assignment nor a `for VAR in`, so nothing broke the chain and the very next line counted as
# the use. The finding was wrong in the direction that matters least (it fails, it does not pass),
# but a detector that cries wolf on correct code is one that gets switched off.
#
# Only the RE-ASSIGNMENT test consults this, never the "assigned before the loop" test. Treating a
# read as an establishing assignment would ADD candidate variables and could invent findings; using
# it only to break the chain can only ever REMOVE a finding, and it removes it for the true reason:
# a use after `read f` observes what read stored, not what the loop left behind.
READ = re.compile(r'(?:^|[|;&]|\bwhile\b|\buntil\b|\bdo\b)\s*(?:IFS=\S*\s+)?read\b([^#;|&]*)')
_READ_OPT_WITH_VALUE = {'-d', '-n', '-N', '-p', '-t', '-u', '-a', '-i'}


def read_assigns(line, var):
    """True if `line` runs a `read` that stores into `var`."""
    for m in READ.finditer(line):
        toks, skip = m.group(1).split(), False
        for t in toks:
            if skip:                       # this token is the previous option's argument
                skip = False
                continue
            if t.startswith('-'):
                skip = t in _READ_OPT_WITH_VALUE
                continue
            if t.rstrip(';') == var:
                return True
    return False


def scan(path):
    """Returns (findings, loops_examined). The second value is not decoration: '0 findings across 98
    files' is exactly the shape of message that hides a scan which parsed nothing, and this project
    has shipped that failure twice (a fence check that inspected 0 files and one that inspected 2 of
    10, both printing OK). Report the denominator so a broken scan cannot look like a clean one."""
    lines = open(path, errors='replace').read().split('\n')
    # HEREDOC BODIES ARE DATA, NOT CODE. This tool's own self-test writes a deliberate bug fixture
    # into a `cat > f <<'EOF' ... EOF` block, and the first version dutifully reported that fixture as
    # a real finding in the test file — a scanner reading its own test's input as source. Several
    # scripts here stub `adb` the same way, so this is not a self-inflicted special case: any
    # heredoc-generated shell would be scanned as if it were the generator's own code.
    # Blanked (not deleted) so every line number below still refers to the real file.
    lines = _blank_heredocs(lines)
    findings = []
    loops = 0
    for i, line in enumerate(lines):
        m = FOR.match(line)
        if not m:
            continue
        loops += 1
        var = m.group(1)
        # locate this loop's matching `done` by depth, so an inner loop's done does not end it
        depth, end = 0, None
        for j in range(i, len(lines)):
            s = lines[j]
            if re.match(r'^\s*(for|while|until)\b', s) or re.match(r'^\s*(if|case)\b', s):
                depth += 1
            if CLOSE.match(s):
                depth -= 1
                if depth <= 0:
                    end = j
                    break
        if end is None:
            continue
        # 1. assigned before the loop?
        before = any(assigns(lines[k], var) and not FOR.match(lines[k]) for k in range(0, i))
        if not before:
            continue
        # 2/3. used after `done` with no intervening re-assignment
        for k in range(end + 1, len(lines)):
            s = lines[k]
            if (assigns(s, var) or read_assigns(s, var)) and not FOR.match(s):
                break          # re-assigned, so the reader below sees a fresh value, not the loop's
            if FOR.match(s) and FOR.match(s).group(1) == var:
                break          # a later loop over the same var re-establishes it
            if uses(s, var):
                findings.append((var, i + 1, end + 1, k + 1, s.strip()[:88]))
                break
    return findings, loops


def main(argv):
    if len(argv) < 2:
        print(__doc__.strip().split('\n\n')[0])
        return 2
    bad = 0
    loops = 0
    for p in argv[1:]:
        f, n = scan(p)
        loops += n
        for var, lp, dn, use, txt in f:
            bad += 1
            print(f"{p}:{lp}: `for {var} in ...` clobbers ${var}, which is assigned earlier and read "
                  f"at line {use} after the loop ends at {dn}")
            print(f"    {use}: {txt}")
    print(f"loopvar-clobber: {bad} finding(s) across {len(argv)-1} file(s), "
          f"{loops} for-loop(s) examined")
    # A sweep of many shell files that finds no for-loops at all did not parse them. Say so and fail,
    # rather than emitting a reassuring zero.
    if loops == 0 and len(argv) > 2:
        print("loopvar-clobber: examined 0 for-loops — the scan is broken, not the corpus clean")
        return 1
    return 1 if bad else 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
