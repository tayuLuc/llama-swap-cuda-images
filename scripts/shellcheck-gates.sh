#!/bin/sh
# Static gate over the code the image runs: every block the Dockerfile heredocs
# execute, extracted between its sentinels, plus the harnesses that test them.
# Findings level: warning. Dialect: sh for the /bin/sh blocks (the heredoc
# carries no SHELL directive, so the base image's /bin/sh - dash - is the
# contract), bash for the fetcher (its shebang says bash and it uses arrays).
# This line deliberately does not start with the checker's directive prefix -
# the prefix inside a comment IS a directive to it (measured: SC1072/SC1073 on
# this file's own header, caught by this file's own self-check).
#
# Why extraction and not the whole Dockerfile: shellcheck does not parse
# Dockerfile heredocs, and the line ranges of the blocks move every PR - the
# sentinels are the stable handle, the same ones scripts/test-fatbin-gate.sh and
# scripts/test-abi-gate-collateral.sh extract by.
#
# Run: sh scripts/shellcheck-gates.sh   (exit 0 = every block clean)
set -u

script_dir=$(dirname -- "$0")
REPO_ROOT=$(cd "$script_dir/.." && pwd)
DOCKERFILE=$REPO_ROOT/Dockerfile
FETCHER=$REPO_ROOT/scripts/fetch-binaries.sh

if ! command -v shellcheck >/dev/null 2>&1; then
    echo "FATAL: shellcheck not on PATH. Ubuntu runners ship it; locally: brew install shellcheck"
    exit 1
fi
echo "shellcheck: $(shellcheck --version | awk '/^version:/{print $2}')"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/shellcheck-gates.XXXXXX")
trap 'rm -rf "$WORK"' EXIT INT TERM

FAILURES=0
COUNT=0

check() {  # $1=shell $2=file $3=label
    shellcheck -s "$1" -S warning "$2"
    rc=$?
    printf '  %-46s shell=%-5s lines=%-4s rc=%s\n' "$3" "$1" "$(wc -l < "$2" | tr -d ' ')" "$rc"
    COUNT=$((COUNT + 1))
    [ "$rc" = 0 ] || FAILURES=$((FAILURES + 1))
}

extract() {  # $1=file $2=marker $3=outfile
    awk -v b="^[[:space:]]*#[[:space:]]*$2:begin[[:space:]]*\$" \
        -v e="^[[:space:]]*#[[:space:]]*$2:end[[:space:]]*\$" \
        '$0 ~ b {f=1;next} $0 ~ e {f=0} f' "$1" > "$3"
    [ -s "$3" ] || { echo "FATAL: no $2:begin .. $2:end block in $1"; exit 1; }
}

for m in fatbin-gate cublas-gate python-floor-gate manifest-form-gate; do
    extract "$DOCKERFILE" "$m" "$WORK/$m.sh"
    check sh "$WORK/$m.sh" "Dockerfile #$m"
done
extract "$FETCHER" manifest-form-writer "$WORK/writer.sh"
check bash "$WORK/writer.sh" "fetch-binaries.sh #manifest-form-writer"

check sh "$REPO_ROOT/scripts/test-fatbin-gate.sh" "scripts/test-fatbin-gate.sh"
check sh "$REPO_ROOT/scripts/test-abi-gate-collateral.sh" "scripts/test-abi-gate-collateral.sh"
check sh "$REPO_ROOT/scripts/shellcheck-gates.sh" "scripts/shellcheck-gates.sh (self)"
check bash "$FETCHER" "scripts/fetch-binaries.sh"

echo "OBJECTS_CHECKED=$COUNT"
if [ "$FAILURES" -gt 0 ]; then
    echo "RESULT: FAIL ($FAILURES file(s) with shellcheck findings)"
    exit 1
fi
echo "RESULT: PASS (every shipped gate block and every harness is shellcheck-clean at -S warning)"
