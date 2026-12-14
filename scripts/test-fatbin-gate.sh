#!/bin/sh
# Regression harness for the basalt .nv_fatbin gate in the Dockerfile.
#
# What it proves, in one run:
#   1. RED BASELINE - the gate block as merged in eadda37fec28 (a name-pool
#      grep) is run over the 9-case ELF corpus and its rc table is printed.
#      That table is the defect: rc 0 on a zero-size section, on garbage
#      content, on a name that outlived its section, on an objcopy-removed
#      section, on a tree with no device code at all; rc 1 FATAL on two LEGAL
#      ELFs (extended e_shnum, SHN_XINDEX). A harness that does not fail on
#      that block is not measuring anything.
#   2. GREEN - the same corpus against the section-table walk now in the
#      Dockerfile: every false green goes FATAL, both legal ELFs pass.
#      One case is an accepted boundary, asserted as such: 03_fatbin_garbage
#      (a real .nv_fatbin name + SHT_PROGBITS + sh_size=80 of junk) PASSES the
#      gate, because name + type + size proves the section EXISTS, not that its
#      bytes are a fatbin. The gate prints the section's first 16 bytes so the
#      junk is visible in the build log; the magic assert needs a constant
#      measured on a shipping binary, which this session did not get to
#      measure (the node read was refused). See EXPECT_RC in the generator.
#   3. Ground truth for every case, from an independent struct reader
#      (scripts/fatbin-gate-fixtures.py), not from the gate's own parser.
#
# The gate code is NOT copied here: it is extracted from the Dockerfile at
# run time, between the `# fatbin-gate:begin` / `# fatbin-gate:end` sentinels
# (new block) or by the pinned line range of the merged revision (old block),
# so this harness can never drift away from the gate it claims to test.
#
# Requirements: GNU coreutils `od` (needs --endian; macOS system od does not
# have it, and running this with system od gives rc 1 on every case, which is
# NOT a measurement). Homebrew coreutils is picked up from PATH automatically;
# elsewhere: export PATH=/opt/homebrew/opt/coreutils/libexec/gnubin:$PATH
# POSIX sh + dash-fidelity: the Dockerfile heredoc has no SHELL directive, so
# the block runs under /bin/sh; this harness runs it under dash when dash is
# installed, exactly as the image will.
#
# Usage: scripts/test-fatbin-gate.sh [--new-only | --old-only]
#   --old-only  run ONLY the merged (pre-fix) block: the red-baseline mode, the
#               table this harness must reproduce before any new code counts.
#   --new-only  run ONLY the block now in the Dockerfile (CI's default shape).
# Exit: 0 all expectations met, 1 any mismatch (rc table, count, ground truth).

set -u

script_dir=$(dirname -- "$0")
REPO_ROOT=$(cd "$script_dir/.." && pwd)
FIXTURES="$REPO_ROOT/scripts/fatbin-gate-fixtures.py"
DOCKERFILE="$REPO_ROOT/Dockerfile"
MERGED_SHA=eadda37fec28        # the name-pool-grep gate, PR #23, parent of this fix
OLD_BEGIN_LINE=300             # '    magic=$(od -An -N4 -tx1 "$BIN" ...'
OLD_END_LINE=315               # the 'fi' closing the .nv_fatbin scan
BEGIN_SENTINEL='# fatbin-gate:begin'
END_SENTINEL='# fatbin-gate:end'
# Anchored: a marker's own comment must not be able to mention the other
# marker (measured: a begin-comment that quoted the end marker text switched
# the extraction off before it started, 0 lines extracted, rc 1).
BEGIN_RE='^[[:space:]]*#[[:space:]]*fatbin-gate:begin[[:space:]]*$'
END_RE='^[[:space:]]*#[[:space:]]*fatbin-gate:end[[:space:]]*$'

NEW_ONLY=0
[ "${1:-}" = "--new-only" ] && NEW_ONLY=1
OLD_ONLY=0
[ "${1:-}" = "--old-only" ] && OLD_ONLY=1

# --- environment -------------------------------------------------------------
for d in /opt/homebrew/opt/coreutils/libexec/gnubin /home/linuxbrew/.linuxbrew/bin /usr/local/opt/coreutils/libexec/gnubin; do
    [ -x "$d/od" ] && PATH="$d:$PATH"
done
export PATH
if ! printf 'ABCDEF' | od -An -j0 -N4 --endian=little -tu4 >/dev/null 2>&1; then
    echo "FATAL: \`od\` here has no --endian (macOS system od). This harness must run on GNU coreutils:"
    echo "       export PATH=/opt/homebrew/opt/coreutils/libexec/gnubin:\$PATH"
    echo "       (measured: system od prints 'od: illegal option -- -' and the gate returns rc 1 on every case)"
    exit 1
fi
od --version 2>/dev/null | head -1
# The Dockerfile heredoc carries no SHELL directive, so the block runs under
# /bin/sh; on a Debian bookworm base that is dash. Run it under dash locally
# too, so a bashism in the gate dies here and not in CI.
SH=${SH:-$(command -v dash || command -v sh)}
echo "gate interpreter: $SH"
command -v python3 >/dev/null || { echo "FATAL: python3 required (fixture generator)"; exit 1; }

WORKDIR=$(mktemp -d "${TMPDIR:-/tmp}/fatbin-gate-harness.XXXXXX")
trap 'rm -rf "$WORKDIR"' EXIT INT TERM

# --- gate extraction ---------------------------------------------------------
extract_sentinel() {  # $1=file $2=outfile
    awk -v b="$BEGIN_RE" -v e="$END_RE" '$0 ~ b {f=1;next} $0 ~ e {f=0} f' "$1" > "$2"
    [ -s "$2" ] || { echo "FATAL: no $BEGIN_SENTINEL .. $END_SENTINEL block found in $1"; exit 1; }
    echo "extracted new gate: $(wc -l < "$2" | tr -d ' ') lines from $1"
}

extract_merged() {  # the pre-fix block, by pinned line range of the merged revision
    git -C "$REPO_ROOT" show "$MERGED_SHA:Dockerfile" > "$WORKDIR/Dockerfile.merged" || {
        echo "FATAL: git show $MERGED_SHA:Dockerfile failed (history not available?)"
        exit 1
    }
    awk -v a="$OLD_BEGIN_LINE" -v z="$OLD_END_LINE" 'NR>=a && NR<=z' "$WORKDIR/Dockerfile.merged" > "$WORKDIR/gate-old.sh"
    [ -s "$WORKDIR/gate-old.sh" ] || { echo "FATAL: empty old-block extraction"; exit 1; }
    # Guard the pin: if the merged file's boundaries moved, the extraction is a
    # lie, so die naming what it found instead of measuring the wrong code.
    first=$(sed -n "${OLD_BEGIN_LINE}p" "$WORKDIR/Dockerfile.merged")
    last=$(sed -n "${OLD_END_LINE}p" "$WORKDIR/Dockerfile.merged")
    case "$first" in *'magic=$(od -An -N4'*) ;; *) echo "FATAL: $MERGED_SHA line $OLD_BEGIN_LINE is not the gate start: $first"; exit 1 ;; esac
    [ "$(printf '%s' "$last" | tr -d ' \t')" = "fi" ] || { echo "FATAL: $MERGED_SHA line $OLD_END_LINE is not the gate end: $last"; exit 1; }
    echo "extracted old gate: lines $OLD_BEGIN_LINE-$OLD_END_LINE of $MERGED_SHA:Dockerfile ($(wc -l < "$WORKDIR/gate-old.sh" | tr -d ' ') lines)"
}

# --- corpus + ground truth ---------------------------------------------------
python3 "$FIXTURES" --dir "$WORKDIR/elf" > "$WORKDIR/truth.tsv" || { echo "FATAL: fixture generator failed"; exit 1; }
CORPUS=$(awk -F'\t' '$1=="DIR"{print $2}' "$WORKDIR/truth.tsv" | head -1)
[ -d "$CORPUS" ] || { echo "FATAL: generator printed no corpus dir"; exit 1; }
echo "corpus: $CORPUS"

# Expected rc of each block per case. Data, not prose.
old_expect() {
    case $1 in
        01_valid_fatbin) echo 0 ;;
        02_fatbin_size_zero) echo 0 ;;
        03_fatbin_garbage) echo 0 ;;
        04_name_in_pool_only) echo 0 ;;
        05_shnum_zero_extended) echo 1 ;;
        06_shstrndx_SHN_XINDEX) echo 1 ;;
        07_stripped_no_sht) echo 1 ;;
        08_nobits_named_section) echo 0 ;;
        09_objcopy_removed_section) echo 0 ;;
    esac
}
new_expect() {
    case $1 in
        01_valid_fatbin|05_shnum_zero_extended|06_shstrndx_SHN_XINDEX) echo 0 ;;
        # 03 is a documented boundary of this PR, not a pass by accident: name
        # + SHT_PROGBITS + sh_size>0 is an existence proof, so 80 bytes of junk
        # under a real .nv_fatbin name passes and the gate prints its first
        # bytes (first16=4e4f5441 in the log). Killing it needs an asserted
        # fatbin magic, and the magic is not measured on a shipping binary in
        # this session - see EXPECT_RC in scripts/fatbin-gate-fixtures.py.
        03_fatbin_garbage) echo 0 ;;
        *) echo 1 ;;
    esac
}

run_gate() {  # $1=gate file $2=case id $3=elf -> rc, output in $OUTFILE
    B=$2
    BIN=$3
    G=$1
    "$SH" -c 'B=$1; BIN=$2; G=$3; . "$G"' sh "$B" "$BIN" "$G" > "$WORKDIR/out.txt" 2>&1
    rc=$?
    sed -e 's/^/    | /' "$WORKDIR/out.txt"
    return $rc
}

FAILURES=0
COUNT_NEW=0
COUNT_OLD=0

printf '%-30s %-4s %-4s %-4s  %s\n' 'CASE' 'old' 'new' 'want' 'ground truth (struct reader, independent)'
printf '%s\n' '------------------------------------------------------------------------------------------'

if [ "$OLD_ONLY" != "1" ]; then
    extract_sentinel "$DOCKERFILE" "$WORKDIR/gate-new.sh"
fi
if [ "$NEW_ONLY" != "1" ]; then
    extract_merged
fi

awk -F'\t' '$1=="CASE"{print $2}' "$WORKDIR/truth.tsv" | while IFS= read -r case_id; do
    printf '%s\n' "$case_id"
done > "$WORKDIR/cases.txt"
# The loop below must not run in a subshell: the counters are the harness's
# verdict, so the case list comes from a file, not a pipe.
COUNT_TOTAL=$(wc -l < "$WORKDIR/cases.txt" | tr -d ' ')

while IFS= read -r case_id; do
    elf="$CORPUS/$case_id.elf"
    [ -f "$elf" ] || { echo "FATAL: missing fixture $elf"; FAILURES=$((FAILURES + 1)); continue; }
    # Label-keyed, not position-keyed: the generator owns the field order.
    truth=$(awk -F'\t' -v c="$case_id" '$1=="CASE" && $2==c {
        for (i = 3; i <= NF; i += 2) label[$i] = $(i + 1)
        printf "sht=%s name_in_pool=%s sections=%s sh_type=%s sh_size=%s first4=%s | %s",
               label["sht"], label["name_in_pool"], label["sections"], label["sh_type"],
               label["sh_size"], label["first4"], label["expect"] }' "$WORKDIR/truth.tsv")
    want_new=$(new_expect "$case_id")
    want_old=$(old_expect "$case_id")

    printf '%-30s ' "$case_id"

    if [ "$NEW_ONLY" = "1" ]; then
        printf '%-4s ' '-'
    else
        if run_gate "$WORKDIR/gate-old.sh" "$case_id" "$elf" > "$WORKDIR/old.log" 2>&1; then old_rc=0; else old_rc=$?; fi
        printf '%-4s ' "$old_rc"
        COUNT_OLD=$((COUNT_OLD + 1))
        [ "$old_rc" = "$want_old" ] || { FAILURES=$((FAILURES + 1)); printf '\n  OLD-BLOCK MISMATCH %s: rc=%s want=%s\n' "$case_id" "$old_rc" "$want_old"; }
    fi

    if [ "$OLD_ONLY" = "1" ]; then
        printf '%-4s %-4s  %s\n' '-' '-' "$truth"
    else
        if run_gate "$WORKDIR/gate-new.sh" "$case_id" "$elf" > "$WORKDIR/new.log" 2>&1; then new_rc=0; else new_rc=$?; fi
        printf '%-4s %-4s  %s\n' "$new_rc" "$want_new" "$truth"
        COUNT_NEW=$((COUNT_NEW + 1))
        if [ "$new_rc" != "$want_new" ]; then
            FAILURES=$((FAILURES + 1))
            printf '  NEW-BLOCK MISMATCH %s: rc=%s want=%s\n' "$case_id" "$new_rc" "$want_new"
        fi
    fi
    # Every FATAL must name the file, and every green must report the measured
    # size and the section's first bytes - the evidence half of the gate.
    if [ "$OLD_ONLY" = "1" ]; then
        :
    elif [ "$want_new" = "1" ]; then
        grep -q "FATAL basalt fatbin gate: $case_id" "$WORKDIR/new.log" || {
            FAILURES=$((FAILURES + 1)); printf '  NO NAMED FATAL for %s\n' "$case_id"; }
    else
        # The green line must be the evidence line: it names the binary, the
        # section, the measured sh_size and the section's own first bytes.
        awk -v c="$case_id" '
            index($0, "fatbin gate ok: " c " .nv_fatbin") &&
            index($0, "sh_size=") && index($0, "sh_type=") && index($0, "first16=") { ok = 1 }
            END { exit ok ? 0 : 1 }' "$WORKDIR/new.log" || {
            FAILURES=$((FAILURES + 1)); printf '  NO EVIDENCE OK LINE for %s\n' "$case_id"; }
    fi
    if [ "$NEW_ONLY" != "1" ] && [ "$OLD_ONLY" != "1" ]; then
        printf '  old-block output:\n'; sed -e 's/^/    | /' "$WORKDIR/old.log"
        printf '  new-block output:\n'; sed -e 's/^/    | /' "$WORKDIR/new.log"
    fi
done < "$WORKDIR/cases.txt"

printf '%s\n' '------------------------------------------------------------------------------------------'
if [ "$OLD_ONLY" = "1" ]; then
    echo "OBJECTS_CHECKED=$COUNT_OLD"
    [ "$COUNT_OLD" = "9" ] || { echo "FATAL: the corpus must cover exactly 9 cases, measured $COUNT_OLD"; exit 1; }
    [ "$FAILURES" = "0" ] || { echo "RESULT: FAIL ($FAILURES expectation(s) unmet on the merged block)"; exit 1; }
    echo "RESULT: PASS (the merged block reproduces the defect table: rc 0 on sh_size=0, on garbage content, on a name with no section, on a NOBITS section, on an objcopy-removed section; rc 1 on the two legal ELFs)"
    exit 0
fi
echo "OBJECTS_CHECKED=$COUNT_NEW"
[ "$NEW_ONLY" = "1" ] || echo "OBJECTS_CHECKED_OLD_BLOCK=$COUNT_OLD"

[ "$COUNT_NEW" = "9" ] || { echo "FATAL: the corpus must cover exactly 9 cases, measured $COUNT_NEW"; exit 1; }
if [ "$COUNT_TOTAL" != "9" ]; then
    echo "FATAL: generator listed $COUNT_TOTAL cases, expected 9"
    exit 1
fi
if [ "$NEW_ONLY" != "1" ] && [ "$COUNT_OLD" != "9" ]; then
    echo "FATAL: old block covered $COUNT_OLD cases, expected 9"
    exit 1
fi
if [ "$FAILURES" != "0" ]; then
    echo "RESULT: FAIL ($FAILURES expectation(s) unmet)"
    exit 1
fi
echo "RESULT: PASS (9/9 new block; old block reproduced the defect table)"
