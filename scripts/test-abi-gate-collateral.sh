#!/bin/sh
# Collateral-gate harness: the four fixes that rode along with the .nv_fatbin
# gate fix (PR for eadda37fec28). Each section runs the MERGED code and the NEW
# code, extracted from the shipping files, over a fixture matrix, and asserts
# the rc table. Nothing here needs docker, CUDA or the network: python3 + coreutils.
#
# Sections:
#   A  cuBLAS search-path split       merged Dockerfile 328-335 vs # cublas-gate:*
#   B  requires-python floor gate     merged Dockerfile 358-365 vs # python-floor-gate:*
#   C  manifest-form handoff          merged fetch-binaries.sh writes vs
#                                     # manifest-form-writer:* + # manifest-form-gate:*
#
# Why extraction and not copy: the harness runs the code that ships. A pasted
# copy drifts, and a gate that tests a copy of itself proves nothing.
#
# Run: sh scripts/test-abi-gate-collateral.sh        (from anywhere)
#      SH=/bin/dash PY=python3.13 sh scripts/...     (override the interpreters)
# Exit 0 = every rc and every log assertion matched. Exit 1 = printed mismatch.
set -u

script_dir=$(dirname -- "$0")
REPO_ROOT=$(cd "$script_dir/.." && pwd)
DOCKERFILE=$REPO_ROOT/Dockerfile
FETCHER=$REPO_ROOT/scripts/fetch-binaries.sh
MERGED_SHA=eadda37fec28

# The Dockerfile heredoc carries no SHELL directive, so on the Debian bookworm
# base /bin/sh is dash; run the same code under dash here. dash prints
# "Illegal option --" for --version, so no version probe, just the path.
SH=${SH:-$(command -v dash || command -v sh)}
# The floor gate compares against the venv python in the image; here it is any
# python3 with tomllib (3.11+), and the printed version is what the table means.
PY=${PY:-$(command -v python3)}

WORK=$(mktemp -d "${TMPDIR:-/tmp}/abi-collateral.XXXXXX")
trap 'rm -rf "$WORK"' EXIT INT TERM

FAILURES=0
COUNT_A=0
COUNT_B=0
COUNT_C=0

note() { printf '%s\n' "$*"; }
fail() { FAILURES=$((FAILURES + 1)); printf '  MISMATCH %s\n' "$*"; }

extract_merged() {  # $1=first $2=last $3=outfile  (boundary-guarded)
    git -C "$REPO_ROOT" show "$MERGED_SHA:Dockerfile" | sed -n "$1,$2p" > "$3"
    [ -s "$3" ] || { echo "FATAL: merged Dockerfile lines $1-$2 are empty"; exit 1; }
}

extract_sentinel() {  # $1=file $2=marker-name $3=outfile
    awk -v b="^[[:space:]]*#[[:space:]]*$2:begin[[:space:]]*\$" \
        -v e="^[[:space:]]*#[[:space:]]*$2:end[[:space:]]*\$" \
        '$0 ~ b {f=1;next} $0 ~ e {f=0} f' "$1" > "$3"
    [ -s "$3" ] || { echo "FATAL: no $2:begin .. $2:end block in $1"; exit 1; }
}

expect_rc() {  # $1=label $2=got $3=want
    [ "$2" = "$3" ] || fail "$1: rc=$2 want=$3"
}

log_has() {  # $1=label $2=file $3=needle
    awk -v n="$3" 'index($0, n) {found = 1} END {exit found ? 0 : 1}' "$2" \
        || fail "$1: log lacks '$3'"
}
log_lacks() {  # $1=label $2=file $3=needle
    # Exit 0 from awk = the needle IS present = the violation. (The first
    # version of this helper inverted that condition and failed two cases whose
    # logs were clean - the same false-red class this whole PR is about, caught
    # by its own rc table, which is why the rc table is printed per case.)
    if awk -v n="$3" 'index($0, n) {found = 1} END {exit found ? 0 : 1}' "$2"; then
        fail "$1: log must NOT contain '$3'"
    fi
}

# ---------------------------------------------------------------- section A
# The merged cuBLAS loop splits LD_LIBRARY_PATH by `| tr ':' ' '` inside an
# UNQUOTED command substitution: word splitting breaks a path that contains a
# space, pathname expansion eats a path that contains a glob character, and the
# failing last command of a for-body is the loop's status, which set -e takes.
CUBLAS_OLD=$WORK/cublas-old.sh
CUBLAS_NEW=$WORK/cublas-new.sh
extract_merged 328 335 "$CUBLAS_OLD"
awk 'NR==1 && $0 != "CUBLAS=\"\"" {print "FATAL: merged cuBLAS block line 328 is not CUBLAS=\"\": " $0; exit 1}
     NR==8 && index($0, "basalt ABI gate ok") == 0 {print "FATAL: merged cuBLAS block line 335 is not the OK echo: " $0; exit 1}' "$CUBLAS_OLD" || exit 1
extract_sentinel "$DOCKERFILE" cublas-gate "$CUBLAS_NEW"
note "A: cuBLAS search-path split  (merged 328-335 vs # cublas-gate:* block, $(wc -l < "$CUBLAS_NEW" | tr -d ' ') lines)"

run_cublas() {  # $1=block $2=LD_LIBRARY_PATH  -> rc; log in $WORK/cublas.log
    # set -eu mirrors the heredoc's `set -eux` (the -x is tracing only), and the
    # gate reads LD_LIBRARY_PATH from the environment exactly as in the image.
    "$SH" -c 'set -eu
LD_LIBRARY_PATH=$1; export LD_LIBRARY_PATH
. "$2"' sh "$2" "$1" > "$WORK/cublas.log" 2>&1
}

mklib() {  # $1=dir : create dir + a libcublas.so.13 inside
    mkdir -p "$1"
    : > "$1/libcublas.so.13"
}

SPACEDIR="$WORK/a b/lib"
mklib "$SPACEDIR"
mkdir -p "$WORK/plain1" "$WORK/plain2" "$WORK/tail/lib"
mklib "$WORK/tail/lib"
mkdir -p "$WORK/stars"
mklib "$WORK/star*dir"

cublas_case() {  # $1=id $2=LD $3=want_old $4=want_new $5=what it proves
    printf '  %-26s old=%-3s new=%-3s  (want %s/%s)  %s\n' \
        "$1" "$rc_old" "$rc_new" "$3" "$4" "$5"
    expect_rc "A/$1 old" "$rc_old" "$3"
    expect_rc "A/$1 new" "$rc_new" "$4"
    COUNT_A=$((COUNT_A + 1))
}

note "  paths: '$SPACEDIR' (lib inside), '$WORK/plain1', '$WORK/plain2' (no lib), '$WORK/tail/lib' (lib inside), '$WORK/star*dir' (lib inside)"
for id in A1 A2 A3 A4 A5 A6; do
    case $id in
        A1) LD="$SPACEDIR:$WORK/plain1";       WO=1; WN=0; WHAT="one entry with a space: word splitting invents a path" ;;
        A2) LD="$WORK/plain1:$WORK/tail/lib";  WO=0; WN=0; WHAT="lib in the LAST entry (tail-only match)" ;;
        A3) LD="$WORK/tail/lib:$WORK/plain1";  WO=0; WN=0; WHAT="no match in the last entry: agreement, the errexit corner is not taken by dash" ;;
        # A3 is an AGREEMENT row, measured: dash 0.5.10.2 does not abort the
        # sourced script when the last entry has no match (rc 0, OK line), the
        # failing test inside an AND list is errexit-exempt. The new block's
        # if/fi removes the dependency on that shell corner; the table records
        # that removing it changed no rc.
        # A4b is the false green: the merged loop's unquoted command
        # substitution GLOB-EXPANDS the entry, so a directory the operator never
        # put on LD_LIBRARY_PATH satisfies the gate - and the runtime loader does
        # not expand globs in LD_LIBRARY_PATH, so the dlopen dies at the first
        # cuBLAS call with a green build behind it.
        A4) LD="$WORK/star*dir";               WO=0; WN=0; WHAT="literal '*' inside a directory name: both find the lib (control)" ;;
        A5) LD="";                             WO=1; WN=1; WHAT="empty LD_LIBRARY_PATH: both must FATAL" ;;
        A6) LD="$WORK/plain1:$WORK/plain2";    WO=1; WN=1; WHAT="no libcublas anywhere: both must FATAL" ;;
    esac
    run_cublas "$CUBLAS_OLD" "$LD"; rc_old=$?
    OLD_LOG=$id.old.log; cp "$WORK/cublas.log" "$WORK/$OLD_LOG"
    run_cublas "$CUBLAS_NEW" "$LD"; rc_new=$?
    cp "$WORK/cublas.log" "$WORK/$id.new.log"
    cublas_case "$id" "$LD" "$WO" "$WN" "$WHAT"
    case $id in
        A1) log_lacks "$id new (the lib IS on the path, it must be found)" "$WORK/$id.new.log" "FATAL basalt cuBLAS gate"
            log_has "$id old FATAL on a path that DOES contain the lib (false red)" "$WORK/$OLD_LOG" "FATAL basalt cuBLAS gate"
            log_has "$id new OK line names the spaced file it found" "$WORK/$id.new.log" "$SPACEDIR/libcublas.so.13" ;;
        A3) log_has "$id old agreement (errexit corner not taken)" "$WORK/$OLD_LOG" "basalt ABI gate ok"
            log_has "$id new gate finds the lib in the first entry" "$WORK/$id.new.log" "basalt ABI gate ok" ;;
        A4) log_has "$id old searches the literal name" "$WORK/$OLD_LOG" "basalt ABI gate ok"
            log_has "$id new searches the literal name" "$WORK/$id.new.log" "basalt ABI gate ok" ;;
        A5) log_has "$id new FATAL names the empty path" "$WORK/$id.new.log" "FATAL basalt cuBLAS gate: no libcublas.so.13* on LD_LIBRARY_PATH ()" ;;
        A6) log_has "$id new FATAL names the file class" "$WORK/$id.new.log" "FATAL basalt cuBLAS gate: no libcublas.so.13*" ;;
    esac
done
# The glob-expansion false green: the LD_LIBRARY_PATH entry names a directory
# that does not exist; a SIBLING matching the glob carries a libcublas.so.13.
mkdir -p "$WORK/g1zz"
mklib "$WORK/g1zz"
run_cublas "$CUBLAS_OLD" "$WORK/g1*"; rc_old=$?; cp "$WORK/cublas.log" "$WORK/A4b.old.log"
run_cublas "$CUBLAS_NEW" "$WORK/g1*"; rc_new=$?; cp "$WORK/cublas.log" "$WORK/A4b.new.log"
cublas_case "A4b_glob_expansion" "$WORK/g1*" 0 1 "entry does not exist, sibling matches the glob: merged is green on a path the loader will not search"
log_has "A4b old green came from the sibling dir" "$WORK/A4b.old.log" "$WORK/g1zz/libcublas.so.13"
log_has "A4b new FATAL names the search path it refused" "$WORK/A4b.new.log" "FATAL basalt cuBLAS gate"
note "  A: OBJECTS_CHECKED=$COUNT_A"

# ---------------------------------------------------------------- section B
# The merged floor gate parses requires-python with sed anchored to a
# double-quoted `>=X.Y` at column 0, and compares only MAJOR.MINOR.
FLOOR_OLD=$WORK/floor-old.sh
FLOOR_NEW=$WORK/floor-new.sh
extract_merged 358 365 "$FLOOR_OLD.raw"
awk 'NR==1 && $0 != "if [ -f /opt/llama/basalt/pyproject.toml ]; then" {print "FATAL: merged floor block line 358 moved: " $0; exit 1}
     NR==8 && $0 != "fi" {print "FATAL: merged floor block line 365 moved: " $0; exit 1}' "$FLOOR_OLD.raw" || exit 1
# The merged block hardcodes the image paths. The harness redirects them to a
# fixture manifest and a local python - a mechanical, counted substitution of
# the two paths and nothing else, printed so the rewrite is on the record.
TOML_PLACEHOLDER=__TOML__
PY_PLACEHOLDER=__PY__
awk -v t="$TOML_PLACEHOLDER" -v p="$PY_PLACEHOLDER" \
    'BEGIN{FS=OFS=""} {gsub(/\/opt\/llama\/basalt\/pyproject\.toml/, t); gsub(/\/opt\/venv\/bin\/python/, p); print}' \
    "$FLOOR_OLD.raw" > "$FLOOR_OLD.tmpl"
n_toml=$(awk '{n += gsub(/__TOML__/, "&")} END {print n+0}' "$FLOOR_OLD.tmpl")
n_py=$(awk   '{n += gsub(/__PY__/,   "&")} END {print n+0}' "$FLOOR_OLD.tmpl")
note "  B: merged floor block placeholders substituted: TOML=$n_toml (merged carries 2), PY=$n_py (merged carries 3)"
# Counted in the merged text: the manifest path in the -f test (line 358) and as
# the sed file argument (359); the venv python in 361, 362 and 364. A shape
# change here means the block under test is no longer the block that shipped,
# so the harness refuses to run instead of comparing a rewrite against itself.
[ "$n_toml" = 2 ] && [ "$n_py" = 3 ] || { echo "FATAL: merged floor block no longer carries 2 manifest paths + 3 python paths; re-read the merged block before comparing"; exit 1; }
extract_sentinel "$DOCKERFILE" python-floor-gate "$FLOOR_NEW"
note "  B: requires-python floor gate (merged 358-365 vs # python-floor-gate:* block, $(wc -l < "$FLOOR_NEW" | tr -d ' ') lines)"
"$PY" -V 2>&1 | sed -e 's/^/  B: comparison interpreter: /'

floor_case() {  # $1=id $2=toml-file $3=want_old $4=want_new $5=what it proves
    printf '  %-26s old=%-3s new=%-3s  (want %s/%s)  %s\n' \
        "$1" "$rc_old" "$rc_new" "$3" "$4" "$5"
    expect_rc "B/$1 old" "$rc_old" "$3"
    expect_rc "B/$1 new" "$rc_new" "$4"
    COUNT_B=$((COUNT_B + 1))
}

run_floor_old() {  # $1=toml
    sed -e "s#$TOML_PLACEHOLDER#$1#g" -e "s#$PY_PLACEHOLDER#$PY#g" "$FLOOR_OLD.tmpl" > "$WORK/floor-old.run"
    "$SH" -c 'set -eu; . "$1"' sh "$WORK/floor-old.run" > "$WORK/floor.log" 2>&1
}
run_floor_new() {  # $1=toml
    BASALT_TOML=$1 BASALT_PY=$PY "$SH" -c 'set -eu; . "$1"' sh "$FLOOR_NEW" > "$WORK/floor.log" 2>&1
}

mkdir -p "$WORK/toml"
mk_toml() { printf '%s\n' "$2" > "$WORK/toml/$1"; }
# Variants, one per line. The `>=3.15.4` and `>=3.16` numbers are set against
# the interpreter running this probe (printed above), so the table reads:
# patch level and a too-high floor must go red in the NEW gate.
PYV=$("$PY" -c 'import sys; print("%d.%d.%d" % sys.version_info[:3])')
PYV_HI=$("$PY" -c 'import sys; print("%d.%d.%d" % (sys.version_info[0], sys.version_info[1], sys.version_info[2] + 1))')
mk_toml v1.toml '[project]
name = "basalt"
requires-python = ">=3.12"
'
mk_toml v2_single_quote.toml "[project]
name = \"basalt\"
requires-python = '>=3.12'
"
mk_toml v3_indented.toml '[project]
name = "basalt"
  requires-python = ">=3.12"
'
mk_toml v4_compatible.toml '[project]
name = "basalt"
requires-python = "~=3.12"
'
mk_toml v5_tool_section.toml "[tool.ruff]
requires-python = \">=3.9\"

[project]
name = \"basalt\"
requires-python = \">=$PYV_HI\"
"
mk_toml v6_patch_level.toml "[project]
name = \"basalt\"
requires-python = \">=$PYV_HI\"
"
mk_toml v7_range.toml '[project]
name = "basalt"
requires-python = ">=3.12, <4"
'
mk_toml v8_no_floor.toml '[project]
name = "basalt"
version = "0"
'
mk_toml v9_broken_toml.toml '[project]
name = "basalt"
requires-python = ">=3.12
'
mk_toml v10_satisfied.toml "[project]
name = \"basalt\"
requires-python = \">=$PYV\"
"
# PYV is the interpreter's own version, so >=PYV is satisfied exactly, at full
# patch precision - the merged gate's MAJOR.MINOR comparison cannot see the
# difference between v10 (exact) and v6 (one patch too high); the new one can.

for v in v1 v2_single_quote v3_indented v4_compatible v5_tool_section v6_patch_level v7_range v8_no_floor v9_broken_toml v10_satisfied; do
    case $v in
        v1)              WO=0; WN=0; WHY='canonical ">=3.12": both agree (control)' ;;
        v2_single_quote) WO=1; WN=0; WHY="single-quoted floor: sed sees no floor, FATAL on a green venv" ;;
        v3_indented)     WO=1; WN=0; WHY="indented key (a nested table is legal TOML): sed anchor misses" ;;
        v4_compatible)   WO=1; WN=0; WHY='~=3.12: sed anchor (">=X.Y") misses, false red' ;;
        v5_tool_section) WO=0; WN=1; WHY="[tool.ruff] floor above [project]: merged takes the FIRST match, floor $PYV_HI ignored" ;;
        v6_patch_level)  WO=0; WN=1; WHY="floor $PYV_HI above this python: merged truncates to MAJOR.MINOR and passes" ;;
        v7_range)        WO=0; WN=0; WHY='">=3.12, <4": both satisfied' ;;
        v8_no_floor)     WO=1; WN=1; WHY="no requires-python at all: both FATAL (fail closed, agreement)" ;;
        v9_broken_toml)  WO=0; WN=1; WHY="TOML uv cannot even read: sed does not parse TOML, it matches the line and passes; new gate dies naming the parse failure" ;;
        v10_satisfied)   WO=0; WN=0; WHY="floor == this interpreter exactly ($PYV): both pass" ;;
    esac
    run_floor_old "$WORK/toml/$v.toml"; rc_old=$?; cp "$WORK/floor.log" "$WORK/$v.old.log"
    run_floor_new "$WORK/toml/$v.toml"; rc_new=$?; cp "$WORK/floor.log" "$WORK/$v.new.log"
    floor_case "$v" "$WORK/toml/$v.toml" "$WO" "$WN" "$WHY"
    case $v in
        v8_no_floor) log_has "$v new FATAL names [project]" "$WORK/$v.new.log" "no [project].requires-python string" ;;
        v9_broken_toml) log_has "$v new FATAL names TOML" "$WORK/$v.new.log" "not readable as TOML" ;;
        v5_tool_section) log_has "$v new FATAL is a floor violation" "$WORK/$v.new.log" "below requires-python" ;;
        v6_patch_level)  log_has "$v new FATAL is a floor violation" "$WORK/$v.new.log" "below requires-python" ;;
        v10_satisfied)   log_has "$v new OK line carries the patch level" "$WORK/$v.new.log" "venv python $PYV satisfies requires-python" ;;
    esac
done
note "  B: OBJECTS_CHECKED=$COUNT_B"

# ---------------------------------------------------------------- section C
# The manifest-form handoff: the merged fetcher wrote the marker INSIDE
# $DEST/<lane>, and the runtime stage COPYs that whole tree, so the marker
# shipped in the published image. The writer now lands it in $HANDOFF_DIR, the
# Dockerfile COPYs it by name, and the venv stage reads it from there.
WRITER=$WORK/writer.sh
READER=$WORK/reader.sh
extract_sentinel "$FETCHER" manifest-form-writer "$WRITER"
extract_sentinel "$DOCKERFILE" manifest-form-gate "$READER"
# The merged writer, verbatim from the merged fetcher (three sites, same line).
git -C "$REPO_ROOT" show "$MERGED_SHA:scripts/fetch-binaries.sh" | sed -n '297p' > "$WORK/writer-old.sh"
awk 'NR==1 && $0 != "      echo lock > \"\$DEST/\$lane/.manifest-form\"" {print "FATAL: merged writer line 297 moved: " $0; exit 1}' "$WORK/writer-old.sh" || exit 1
note "  C: manifest-form handoff (writer: # manifest-form-writer:* from $FETCHER, reader: # manifest-form-gate:* from $DOCKERFILE)"

LANE=$WORK/dest/basalt
HANDOFF=$WORK/handoff
mkdir -p "$LANE"
run_writer_new() {  # $1=value
    HANDOFF_DIR=$HANDOFF DEST=$WORK/dest lane=basalt \
        "$SH" -c '. "$1"; write_basalt_manifest_form "$2"' sh "$WRITER" "$1"
}
run_writer_old() {
    DEST=$WORK/dest-merged lane=basalt \
        "$SH" -c '. "$1"' sh "$WORK/writer-old.sh"
}

# C1: new writer - file lands in HANDOFF_DIR with the value, lane tree stays clean
run_writer_new lock; rc_new=$?
expect_rc "C1 writer rc" "$rc_new" 0
marker_content=$(cat "$HANDOFF/basalt.manifest-form" 2>/dev/null || echo MISSING)
[ "$marker_content" = "lock" ] || fail "C1 marker content: '$marker_content' want 'lock'"
leak_new=$(find "$WORK/dest" -name 'basalt.manifest-form' -o -name '.manifest-form' | wc -l | tr -d ' ')
printf '  %-26s new: HANDOFF_DIR file=%s, marker files inside the lane tree=%s\n' "C1_new_writer" "$marker_content" "$leak_new"
[ "$leak_new" = 0 ] || fail "C1 marker present inside the lane tree ($leak_new files)"
COUNT_C=$((COUNT_C + 1))

# C2: merged writer - the same call leaves the marker inside the lane tree, the
# exact path the runtime COPY publishes (merged Dockerfile:203).
mkdir -p "$WORK/dest-merged/basalt"
run_writer_old; rc_old=$?
expect_rc "C2 merged writer rc" "$rc_old" 0
leak_old=$(find "$WORK/dest-merged" -name '.manifest-form' | wc -l | tr -d ' ')
printf '  %-26s merged: marker files inside the lane tree=%s (published by merged Dockerfile:203)\n' "C2_merged_writer" "$leak_old"
[ "$leak_old" = 1 ] || fail "C2 merged writer did not reproduce the leak (expected 1 marker in the lane tree)"
COUNT_C=$((COUNT_C + 1))

# C3: the shipped script has no writer of the lane-dir path left
old_writes=$(awk '/echo (lock|requirements) > "\$DEST\/\$lane\/\.manifest-form"/ {n++} END {print n+0}' "$FETCHER")
printf '  %-26s lane-dir marker writes left in the shipping script: %s\n' "C3_no_lane_writes" "$old_writes"
[ "$old_writes" = 0 ] || fail "C3 fetch-binaries.sh still writes the marker into the lane dir ($old_writes sites)"
COUNT_C=$((COUNT_C + 1))

# C4..C6: the reader, on the three states the fetcher can leave behind
read_marker() {  # $1=file-that-may-exist
    HANDOFF_MARKER=$1 "$SH" -c 'set -eu; . "$1"' sh "$READER" > "$WORK/reader.log" 2>&1
}
read_marker "$HANDOFF/basalt.manifest-form"; rc_lock=$?
printf '  %-26s rc=%s (want 0)  value=lock, no output\n' "C4_reader_lock" "$rc_lock"
expect_rc "C4 reader lock" "$rc_lock" 0
log_lacks "C4 reader (a good marker must not print a FATAL)" "$WORK/reader.log" "FATAL"
COUNT_C=$((COUNT_C + 1))

mkdir -p "$WORK/bad"; printf 'sideways\n' > "$WORK/bad/basalt.manifest-form"
read_marker "$WORK/bad/basalt.manifest-form"; rc_garbage=$?
printf '  %-26s rc=%s (want 1)  FATAL prints the value: %s\n' "C5_reader_garbage" "$rc_garbage" \
    "$(awk '/FATAL/{print; exit}' "$WORK/reader.log")"
expect_rc "C5 reader garbage" "$rc_garbage" 1
log_has "C5 reader garbage" "$WORK/reader.log" "expected lock|requirements, got 'sideways'"
COUNT_C=$((COUNT_C + 1))

read_marker "$WORK/nope/basalt.manifest-form"; rc_missing=$?
printf '  %-26s rc=%s (want 1)  FATAL prints the missing value: %s\n' "C6_reader_missing" "$rc_missing" \
    "$(awk '/FATAL/{print; exit}' "$WORK/reader.log")"
expect_rc "C6 reader missing" "$rc_missing" 1
log_has "C6 reader missing" "$WORK/reader.log" "expected lock|requirements, got 'missing'"
COUNT_C=$((COUNT_C + 1))

# C7: the writer's call-site count. The runtime stage COPYs the marker BY NAME,
# and a named COPY whose source is absent fails the build - so every basalt path
# that reaches that stage must call the writer. Three today: the empty-tag
# optional-lane stub, the lock form, the requirements form (fetch-binaries.sh
# 234, 322, 325). A lane added without a call dies in CI with docker naming the
# path; this object names it here, in seconds, with the count.
sites=$(awk '/^[[:space:]]*write_basalt_manifest_form (lock|requirements)[[:space:]]*$/ {n++} END {print n+0}' "$FETCHER")
printf '  %-26s writer call sites in the shipping script: %s (want 3)\n' "C7_writer_sites" "$sites"
[ "$sites" = 3 ] || fail "C7 writer call sites: $sites, want 3 (stub + lock + requirements) - a basalt path without a writer call breaks the named COPY"
COUNT_C=$((COUNT_C + 1))
note "  C: OBJECTS_CHECKED=$COUNT_C"

# ---------------------------------------------------------------- verdict
TOTAL=$((COUNT_A + COUNT_B + COUNT_C))
note "------------------------------------------------------------------------------------------"
note "OBJECTS_CHECKED=$TOTAL  (A cuBLAS=$COUNT_A, B requires-python=$COUNT_B, C marker handoff=$COUNT_C)"
if [ "$FAILURES" -gt 0 ]; then
    note "RESULT: FAIL ($FAILURES assertion(s) not met)"
    exit 1
fi
note "RESULT: PASS (merged blocks reproduce every defect row, new blocks match the fixed table)"
