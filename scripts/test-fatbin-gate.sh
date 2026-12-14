#!/bin/sh
# Regression harness for the basalt .nv_fatbin gate in the Dockerfile.
#
# What it proves, in one run:
#   1. TWO RED BASELINES, both extracted from git, both run over the same
#      14-case ELF corpus, rc printed per case next to the independent truth:
#      - pr23: the block as merged in eadda37fec28 (a name-pool grep). Its
#        defect table: rc 0 on a zero-size section, on garbage content, on a
#        name that outlived its section, on a NOBITS section, on an
#        objcopy-removed section; rc 1 FATAL on two LEGAL ELFs (extended
#        e_shnum, SHN_XINDEX).
#      - pr24: the block as merged in 5098bbca (the section-table walk, content
#        PRINTED not asserted). It closes every pr23 row and stays rc 0 on the
#        three rows this PR closes: 03_fatbin_garbage (junk under a real name),
#        11_wrapper_form_payload (the host-side wrapper shape) and
#        12_section_shorter_than_header (sh_size smaller than the header). All
#        three are named, typed and sized; none is a fatbin container.
#   2. GREEN - the same corpus against the block now in the Dockerfile: 14/14,
#      including the content rows, which is what the fatBinaryHeader assert
#      buys. 01_valid_fatbin carries the container payload on purpose (the shape
#      CI measured on the shipping binaries); case 11 carries the host-side
#      wrapper payload, so the assert has a row it can only pass by reading
#      content, and a gate that does not read content cannot fail it. Cases
#      12-14 cover the rest of the assert's branches: the sh_size floor (a
#      section smaller than the 16-byte header), a wrong version and a wrong
#      headerSize with the magic intact. Five red rows in total: 03, 11, 12,
#      13, 14 - every one of them named, typed and sized.
#   3. Ground truth for every case, from an independent struct reader
#      (scripts/fatbin-gate-fixtures.py), not from the gate's own parser.
#
# The gate code is NOT copied here: it is extracted from the Dockerfile at
# run time, between the `# fatbin-gate:begin` / `# fatbin-gate:end` sentinels
# (the new block and the pr24 block, both revisions carry the sentinels) or by
# the pinned line range of the pr23 revision (that block predates the sentinels)
# with the boundaries asserted, so this harness cannot drift from its subjects.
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
MERGED2_SHA=5098bbca443e3fc7cc06d7c7a8077d24bab8f7f2   # PR #24 squash: the walk, content printed
MERGED2_LABEL=pr24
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

extract_merged2() {  # the PR #24 block (the code that ships today), by sentinels
    git -C "$REPO_ROOT" show "$MERGED2_SHA:Dockerfile" > "$WORKDIR/Dockerfile.pr24" || {
        echo "FATAL: git show $MERGED2_SHA:Dockerfile failed (history not available? CI needs fetch-depth: 0)"
        exit 1
    }
    awk -v b="$BEGIN_RE" -v e="$END_RE" '$0 ~ b {f=1;next} $0 ~ e {f=0} f' "$WORKDIR/Dockerfile.pr24" > "$WORKDIR/gate-pr24.sh"
    [ -s "$WORKDIR/gate-pr24.sh" ] || { echo "FATAL: no sentinels in $MERGED2_SHA:Dockerfile"; exit 1; }
    # Guard: the subject must be the PRINT-only block. If it ever carries the
    # magic assert, this column is no longer a red baseline and the run must die
    # saying so instead of reporting an empty defect table.
    if awk '/fb_magic=/{found=1} END{exit found ? 0 : 1}' "$WORKDIR/gate-pr24.sh"; then
        echo "FATAL: $MERGED2_SHA block already asserts the fatbin magic - the red baseline has no subject"
        exit 1
    fi
    echo "extracted $MERGED2_LABEL gate: sentinels of $MERGED2_SHA:Dockerfile ($(wc -l < "$WORKDIR/gate-pr24.sh" | tr -d ' ') lines)"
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
        # Two cases added after PR #23. The name-pool grep sees the name in the
        # pool of both and greps the section bytes for nothing, so it is green on
        # both: agreement with the truth on 10, a false green on 11 (a real,
        # named, sized section whose content is the host-side wrapper).
        10_real_fatbin_entry) echo 0 ;;
        11_wrapper_form_payload) echo 0 ;;
        # 12: a named, sized section is all the pr23 name-pool scan asks about,
        # and 13/14 differ from a valid file in header fields it never reads.
        12_section_shorter_than_header) echo 0 ;;
        13_right_magic_wrong_version) echo 0 ;;
        14_right_magic_wrong_headersize) echo 0 ;;
    esac
}
mid_expect() {  # the PR #24 block: the walk, content printed and not asserted
    case $1 in
        01_valid_fatbin|05_shnum_zero_extended) echo 0 ;;
        06_shstrndx_SHN_XINDEX|10_real_fatbin_entry) echo 0 ;;
        # 02 is PR #24's own fix (sh_size=0 goes FATAL), so it is green here.
        02_fatbin_size_zero) echo 1 ;;
        # The red rows of this PR: each has a real name, SHT_PROGBITS and a
        # sh_size the walk accepts, so its existence proof is green on them.
        03_fatbin_garbage|11_wrapper_form_payload) echo 0 ;;
        # The size floor is green there too: the walk asks sh_size > 0, 8 > 0.
        12_section_shorter_than_header) echo 0 ;;
        # So are the header-field rows: the walk reads no fatBinaryHeader fields.
        13_right_magic_wrong_version|14_right_magic_wrong_headersize) echo 0 ;;
        04_name_in_pool_only|07_stripped_no_sht|08_nobits_named_section|09_objcopy_removed_section) echo 1 ;;
    esac
}
new_expect() {
    case $1 in
        # Only the container-shaped sections pass: 01 (container payload),
        # 05/06 (the legal ELF shapes, container payload), 10 (the payload
        # measured off CI, self-consistent single record).
        01_valid_fatbin|05_shnum_zero_extended|06_shstrndx_SHN_XINDEX|10_real_fatbin_entry) echo 0 ;;
        # 03 (junk under a real name), 11 (the host-side wrapper payload), 12
        # (section shorter than the header), 13/14 (right magic, wrong version /
        # headerSize) are this PR's whole point: named, typed, sized, and NOT a
        # fatbin container header of the shape the shipping binaries carry.
        # PR #24 passed all five; the fatBinaryHeader assert measured off those
        # binaries (magic 50 ed 55 ba, version 1, headerSize 16, sh_size >= 16)
        # refuses each one, and the FATAL names the field it tripped on.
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
COUNT_MID=0

printf '%-30s %-6s %-6s %-4s %-4s  %s\n' 'CASE' 'pr23' 'pr24' 'new' 'want' 'ground truth (struct reader, independent)'
printf '%s\n' '------------------------------------------------------------------------------------------------'

if [ "$OLD_ONLY" != "1" ]; then
    extract_sentinel "$DOCKERFILE" "$WORKDIR/gate-new.sh"
fi
if [ "$NEW_ONLY" != "1" ]; then
    extract_merged
    extract_merged2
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
    want_mid=$(mid_expect "$case_id")

    printf '%-30s ' "$case_id"

    if [ "$NEW_ONLY" = "1" ]; then
        printf '%-6s %-6s ' '-' '-'
    else
        if run_gate "$WORKDIR/gate-old.sh" "$case_id" "$elf" > "$WORKDIR/old.log" 2>&1; then old_rc=0; else old_rc=$?; fi
        printf '%-6s ' "$old_rc"
        COUNT_OLD=$((COUNT_OLD + 1))
        [ "$old_rc" = "$want_old" ] || { FAILURES=$((FAILURES + 1)); printf '\n  OLD-BLOCK MISMATCH %s: rc=%s want=%s\n' "$case_id" "$old_rc" "$want_old"; }
        if run_gate "$WORKDIR/gate-pr24.sh" "$case_id" "$elf" > "$WORKDIR/pr24.log" 2>&1; then mid_rc=0; else mid_rc=$?; fi
        printf '%-6s ' "$mid_rc"
        COUNT_MID=$((COUNT_MID + 1))
        [ "$mid_rc" = "$want_mid" ] || { FAILURES=$((FAILURES + 1)); printf '\n  PR24-BLOCK MISMATCH %s: rc=%s want=%s\n' "$case_id" "$mid_rc" "$want_mid"; }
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
        # section, the measured sh_size, the section's own first bytes AND the
        # fields the gate just asserted, at the values it asserted them at.
        # A gate that asserts silently is not a gate: the build log has to show
        # the numbers, which is also how a future format change gets noticed.
        awk -v c="$case_id" '
            index($0, "fatbin gate ok: " c " .nv_fatbin") &&
            index($0, "sh_size=") && index($0, "sh_type=") && index($0, "first16=") &&
            index($0, "magic=0x50ed55ba") && index($0, "version=1") &&
            index($0, "headerSize=16") && index($0, "fatSize=") { ok = 1 }
            END { exit ok ? 0 : 1 }' "$WORKDIR/new.log" || {
            FAILURES=$((FAILURES + 1)); printf '  NO EVIDENCE OK LINE for %s\n' "$case_id"; }
    fi
    if [ "$NEW_ONLY" != "1" ] && [ "$OLD_ONLY" != "1" ]; then
        printf '  pr23-block output:\n'; sed -e 's/^/    | /' "$WORKDIR/old.log"
        printf '  pr24-block output:\n'; sed -e 's/^/    | /' "$WORKDIR/pr24.log"
        printf '  new-block output:\n'; sed -e 's/^/    | /' "$WORKDIR/new.log"
    fi
done < "$WORKDIR/cases.txt"

printf '%s\n' '------------------------------------------------------------------------------------------------'
if [ "$OLD_ONLY" = "1" ]; then
    echo "OBJECTS_CHECKED=$COUNT_OLD"
    echo "OBJECTS_CHECKED_PR24_BLOCK=$COUNT_MID"
    [ "$COUNT_OLD" = "14" ] || { echo "FATAL: the corpus must cover exactly 14 cases, measured $COUNT_OLD"; exit 1; }
    [ "$COUNT_MID" = "14" ] || { echo "FATAL: the pr24 block must cover exactly 14 cases, measured $COUNT_MID"; exit 1; }
    [ "$FAILURES" = "0" ] || { echo "RESULT: FAIL ($FAILURES expectation(s) unmet on the merged block)"; exit 1; }
    echo "RESULT: PASS (both red baselines reproduced: pr23 rc 0 on sh_size=0, garbage, a name with no section, a NOBITS section, an objcopy-removed section and the wrapper payload, rc 1 on the two legal ELFs; pr24 closes every pr23 row and stays rc 0 on the two content rows 03_fatbin_garbage and 11_wrapper_form_payload)"
    exit 0
fi
echo "OBJECTS_CHECKED=$COUNT_NEW"
[ "$NEW_ONLY" = "1" ] || echo "OBJECTS_CHECKED_PR23_BLOCK=$COUNT_OLD"
[ "$NEW_ONLY" = "1" ] || echo "OBJECTS_CHECKED_PR24_BLOCK=$COUNT_MID"

[ "$COUNT_NEW" = "14" ] || { echo "FATAL: the corpus must cover exactly 14 cases, measured $COUNT_NEW"; exit 1; }
if [ "$COUNT_TOTAL" != "14" ]; then
    echo "FATAL: generator listed $COUNT_TOTAL cases, expected 14"
    exit 1
fi
if [ "$NEW_ONLY" != "1" ] && [ "$COUNT_OLD" != "14" ]; then
    echo "FATAL: pr23 block covered $COUNT_OLD cases, expected 14"
    exit 1
fi
if [ "$NEW_ONLY" != "1" ] && [ "$COUNT_MID" != "14" ]; then
    echo "FATAL: pr24 block covered $COUNT_MID cases, expected 14"
    exit 1
fi
if [ "$FAILURES" != "0" ]; then
    echo "RESULT: FAIL ($FAILURES expectation(s) unmet)"
    exit 1
fi
echo "RESULT: PASS ($COUNT_NEW/$COUNT_NEW new block, the five content/size/field rows included; pr23 reproduced the section-table defect table and pr24 stayed green on the five rows this PR closes (03, 11, 12, 13, 14))"
