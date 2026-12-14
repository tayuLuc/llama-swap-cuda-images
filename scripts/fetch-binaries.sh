#!/usr/bin/env bash
# Fetch every backend binary from the source repo's GitHub releases.
#
# Usage: fetch-binaries.sh <stable|nightly> <dest-dir>
#
# Tag selection lives in select-releases.sh so this download and the release
# notes written by build-image.yml can never disagree about what was packed.
#
# The llama.cpp forks all ship llama-server. imp is a separate engine and ships
# imp-server/imp-cli under a differently named asset, so each backend carries
# its own asset pattern and binary list instead of one hardcoded name.
set -euo pipefail

MODE="${1:?usage: fetch-binaries.sh <stable|nightly|--print-lanes> <dest>}"
DEST="${2:-}"
SRC_REPO="${SRC_REPO:-tayuLuc/yet-another-llama.cpp-cuda-fork}"
HERE="$(cd "$(dirname "$0")" && pwd)"

# The basalt manifest-form handoff. It is a HANDOFF between the fetch stage and
# the venv stage of the image, so it lives outside the lane directory: a file
# inside $DEST/<lane> is copied by the lane's COPY line into the published
# image, and the lane dir is exactly the tree the image publishes verbatim.
# /tmp of the fetch stage is copied by ONE explicit COPY line in the Dockerfile
# and disappears with that stage, so the marker ends up in no published layer.
# Overridable so the harness can point it at a temp dir.
HANDOFF_DIR="${HANDOFF_DIR:-/tmp/handoff}"

# manifest-form-writer:begin
# The single writer of the marker (the lane loop below, both of its branches,
# is the only caller). scripts/test-abi-gate-collateral.sh extracts this
# function between the two markers and runs it, so the harness cannot drift
# from the writer that ships.
write_basalt_manifest_form() {
  mkdir -p "$HANDOFF_DIR"
  printf '%s\n' "$1" > "$HANDOFF_DIR/basalt.manifest-form"
}
# manifest-form-writer:end

# name|asset regex|required binaries[|repo][|strip-components][|required files]
# The forks all ship llama-server. imp is a separate engine and ships
# imp-server/imp-cli under a differently named asset. basalt ships a whole tree
# (bin/ serve/ tools/ data/ docs/ + a python manifest) under a versioned top
# directory, from its own repo - hence the strip and repo fields. The basalt
# python manifest ships in TWO live forms that coexist in the same source repo
# indefinitely: the author's release train (v0.7.3: top-level requirements.txt,
# 9 pins) and every tree cut after upstream 6b1012efdb5a (requirements.txt
# deleted, the packer files pyproject.toml + uv.lock, same 9 pins,
# requires-python ">=3.12" - measured tar listings + gh api on 13.12). Stable
# mode fetches the author's repo (field 4 = old form for now), nightly fetches
# the builder's (field 7 = the new form from the first red-ref publish), so the
# image must take both. Field 6 is EMPTY for this lane: a fixed required-file
# list cannot say "A or (B and C)" - a lane-specific predicate below accepts
# either form, fails a tree that carries neither, names both candidates when
# it does, and hands the CHOSEN form to the venv stage through
# $HANDOFF_DIR/basalt.manifest-form - a handoff file THIS script writes OUTSIDE
# the lane tree, so it reaches the venv stage through one named COPY and lands in
# no published image (the merged writer put it in $DEST/<lane>, and the runtime
# stage COPYs that whole tree, marker included). The author's pins are never
# synthesized; our pins posing as theirs are drift with no owner. The builder's
# lane gate (builder PR #9) carries the identical
# predicate - one rule, both sides. The basalt
# asset pattern is pipe-free (the table field separator is a pipe): a '|' in
# field 2 splits the row and silently shifts every field right of it. The lane
# needs TWO patterns - the author's stable and the builder's nightly asset have
# different names - so they ride the '@' mode-separator the infernix row uses:
# the fetcher and the selector each take the half for their own mode. Stable
# half pins the author's basalt-vX.Y.Z-linux-x64: the author uploads
# basalt-vX.Y.Z-linux-arm64 FIRST, so the old loose "basalt.*\.tar\.gz$" plus
# the fetcher's first-match packed arm64 into an amd64 image. Nightly half
# matches the builder's llama.cpp-cuda-<ver>-basalt-nightly-amd64 (the CUDA
# version in the asset name floats, so it stays wildcarded). The author's
# Windows archives are .zip and never match.
# Unsloth ships its own release train (bNNNN-mix-<sha>, author's prebuilt CUDA 13
# bundles, no builder compile): a pr-set of unmerged upstream PRs on llama.cpp
# HEAD. The -newer bundle is dynamically linked and 316 MB; -portable is 437 MB
# of bundled CUDA runtime, -cuda12-* is the wrong toolkit. strip=1: their
# tarball packs ./llama-server at the archive root (no top dir), so one strip
# level lands it in the lane dir.
# imp ships its own release train too (v0.78.0-style tags, author's prebuilt
# imp-<ver>-linux-x86_64.tar.gz, 93 entries): bin/ shell loaders, libexec/ ELF,
# lib/ private loader + libs, share/doc licensing (MIT). strip=1 flattens the
# versioned top dir. The old self-build row (imp-cuda13.4-imp-<mode>-amd64 from
# the builder) died with its source: the builder cloned tayuLuc/imp, a fork of
# kekzl/imp deleted between 09.10 and 07.12 (gh api 404, measured). The
# required-binary path is bin/imp-server relative to the lane dir (basalt's
# bin/basalt pattern), so the loader layout is what the fetcher asserts.
# Nightly rides the author's train too (the unsloth shape): the lane ships NO
# field 7 'builder' marker on purpose. The selector's nightly cross-branch
# prefers a builder <lane>-nightly-<sha> tag in SRC_REPO first, and the builder
# repo still carries dead imp-nightly-<sha> releases from the deleted fork's
# lane (imp-nightly-607ee3003bab, asset 18 MB of 19.10) - the selector picked
# it, the fetch (repo = field 4 = kekzl/imp) found no such asset there, and
# the nightly build died 'No matching asset for imp' (CI run 47827154350,
# job 146656319100, measured on the PR head). No builder marker = no nightly
# in SRC_REPO by design = the author's newest release IS the nightly: imp
# releases v-tags at a daily cadence (v0.74 02.12, v0.78 06.12).
BACKENDS='vanilla|llama\.cpp.*vanilla.*amd64\.tar\.gz$|llama-server
turboquant|llama\.cpp.*turboquant.*amd64\.tar\.gz$|llama-server
prism|llama\.cpp.*prism.*amd64\.tar\.gz$|llama-server
atomic|llama\.cpp.*atomic.*amd64\.tar\.gz$|llama-server
imp|imp-[0-9.]+-linux-x86_64\.tar\.gz$|bin/imp-server|kekzl/imp|1
infernix|infernix-cuda-13\.[0-9]+-infernix-stable-amd64\.tar\.gz$@infernix-cuda-13\.[0-9]+-infernix-nightly-amd64\.tar\.gz$|infernix infernix-serve
basalt|basalt-v[0-9]+\.[0-9]+\.[0-9]+-linux-x64\.tar\.gz$@llama\.cpp-.*basalt-nightly.*-amd64\.tar\.gz$|bin/basalt bin/basalt-vision|jesdga95/basalt|1||builder
unsloth|app-.*linux-x64-cuda13-newer\.tar\.gz$|llama-server|unslothai/llama.cpp|1'

# Cross lanes (field 4) carry their asset regex as a third @segment, so the
# selector filters their release list by the SAME regex the fetcher downloads
# by (one source of truth; the global cross pattern stays the default).
# A lane whose asset name embeds the mode (infernix: -stable-/-nightly- in the
# tarball name) carries the two patterns separated by '@' - the selector's own
# lane separator (select-releases.sh splits name@repo@pattern on the FIRST two
# '@'s). A '|' in a pattern would split the table row itself: the table field
# separator is '|', and an alternation in field 2 silently shifts every field
# right of it (measured 07.12, run 47731021948: 'stable|nightly' made the
# builder repo land in field 3 - the fetcher asked the AUTHOR repo,
# Wallawalla47/Infernix ships windows zips only, 404 Not Found).
# Lanes whose field 4 IS SRC_REPO (infernix) stay plain: the selector's SRC
# path resolves their tags from the builder repo by tag prefix (stable =
# newest <lane>-<sha>, nightly = <lane>-nightly-<sha>), and the field-4
# repo equals SRC_REPO, so the fetcher lands there without the @spec.
NAMES=$(printf '%s\n' "$BACKENDS" | awk -F'|' '{ if ($4 != "" && $4 != SRC) print $1"@"$4"@"$2; else print $1 }' SRC="$SRC_REPO")

# Single source of truth for the lane list: the workflow's tags step asks this
# script instead of keeping its own copy (a repo rename edited one list and the
# fingerprint and the download drifted - the comment in build-image.yml).
if [ "$MODE" = "--print-lanes" ]; then
  echo "$NAMES"
  exit 0
fi
[ -n "$DEST" ] || { echo "usage: fetch-binaries.sh <stable|nightly> <dest>" >&2; exit 2; }

mkdir -p "$DEST"

echo "==> Fetching mode=$MODE binaries for: $(echo "$NAMES" | tr '\n' ' ')"

TOKEN="${GH_TOKEN:-${GITHUB_TOKEN:-}}"
AUTH=()
# ${AUTH[@]+"${AUTH[@]}"}: an empty array under set -u is an unbound variable on
# bash 3.2 (the macOS shell our probes run) - expand defensively.
[ -n "$TOKEN" ] && AUTH=(-H "Authorization: token $TOKEN")

# Resolve every backend's tag in one pass; a missing one fails the whole run
# rather than shipping an image that is quietly one backend short. Exception:
# lanes listed in OPTIONAL_NIGHTLY (select-releases.sh) may be absent in nightly
# mode, and get an empty directory below so the Dockerfile COPY still resolves.
selected=$("$HERE/select-releases.sh" "$MODE" $NAMES) || {
  echo "!! FAILED: at least one required backend has no $MODE release" >&2
  exit 1
}

# Asset URLs come from the release list of each lane's repo, cached per repo in
# $tmprels. Page 1 holds the tags select-releases.sh picked for the forks repo
# (it walks pages until every backend is visible, newest-first); cross-repo lanes
# are selected from their newest non-prerelease, which is on page 1 of their
# repo - the page walk here is the safety net, not the selector.
tmprels=$(mktemp -d)
trap 'rm -rf "$tmprels"' EXIT
rels_for() {
  local key
  key=$(echo "$1" | tr '/@' '__')
  if [ ! -s "$tmprels/$key" ]; then
    local out="[]" page n
    # 10 pages, mirroring select-releases.sh: a selector that walks to page N
    # must never pick a tag the fetcher is too short-sighted to find - the
    # "No matching asset" red lands on a tag the build was told to pack.
    for page in 1 2 3 4 5 6 7 8 9 10; do
      local chunk
      chunk=$(curl -s "${AUTH[@]+"${AUTH[@]}"}" "https://api.github.com/repos/${1}/releases?per_page=100&page=${page}")
      # An unauthenticated rate-limit reply is a JSON object and jq 'length'
      # counts its keys as releases - the class select-releases.sh carries a
      # guard for. Die naming the class; never count keys.
      if ! echo "$chunk" | jq -e 'type == "array"' >/dev/null 2>&1; then
        echo "!! $1: page ${page}: GitHub did not return an array (rate limit or auth?)" >&2
        exit 1
      fi
      n=$(echo "$chunk" | jq 'length')
      [ "$n" -eq 0 ] && break
      out=$(jq -s 'add' <<<"$out$(printf '%s\n' "$chunk")")
      [ "$n" -lt 100 ] && break
    done
    echo "$out" > "$tmprels/$key"
  fi
  cat "$tmprels/$key"
}

missing=""
while IFS=' ' read -r name tag; do
  [ -n "$name" ] || continue
  lane="${name%%@*}"
  if [ -z "$tag" ]; then
    # An optional lane with no tag in this mode: ship the image without it and
    # leave an empty directory, so COPY resolves and the runtime slot for that
    # engine is the thing that is missing - named in this line, not in a build
    # that died on a path.
    echo "-> $lane: no $MODE release, optional lane, shipping image without it"
    mkdir -p "$DEST/$lane"
    # The basalt venv stage reads the form marker from $HANDOFF_DIR (named COPY,
    # not from this dir) and installs from the manifest it names, so a fully
    # empty lane dir must carry the
    # lock-form pair (stub pyproject + stub uv.lock) and the writer below must
    # still be called: uv sync
    # --locked audits it green and bakes an empty venv (probed on uv 0.5.9, the
    # pinned stage version: rc 0, site-packages empty), and the basalt gate
    # skips on the missing binary. An empty dir with no marker dies in the
    # stage as an unnamed "no .manifest-form" FATAL, and a 0-byte pair - the
    # shape the old requirements.txt stub had - as a TOML parse error: the stub
    # names the lane's state instead. The dir must also be dereferencable
    # by the final-stage symlink; the RUN mkdir -p there is the primary fix,
    # this stub is the belt.
    if [ "$lane" = "basalt" ]; then
      cat > "$DEST/$lane/pyproject.toml" <<'STUB_PYPROJECT'
# Nightly-lane stub written by scripts/fetch-binaries.sh: this lane shipped no
# basalt release, the stub only keeps the venv stage and the Dockerfile COPYs
# resolving (COPY of a missing file fails the build). uv sync installs nothing
# here; the basalt gate in the final stage skips on the missing binary.
[project]
name = "basalt"
version = "0"
requires-python = ">=3.12"
dependencies = []

[tool.uv]
package = false
STUB_PYPROJECT
      cat > "$DEST/$lane/uv.lock" <<'STUB_LOCK'
version = 1
requires-python = ">=3.12"

[[package]]
name = "basalt"
version = "0"
source = { virtual = "." }
STUB_LOCK
      write_basalt_manifest_form lock
    fi
    continue
  fi

  row=$(printf '%s\n' "$BACKENDS" | grep "^${lane}|" || true)
  pattern=$(printf '%s' "$row" | cut -d'|' -f2)
  # Mode-qualified asset pattern ('@' pair, see the table comment): the first
  # half is the stable asset, the second the nightly one.
  case "$pattern" in
    *@*)
      case "$MODE" in
        stable)  pattern="${pattern%%@*}" ;;
        nightly) pattern="${pattern#*@}" ;;
      esac ;;
  esac
  want_bins=$(printf '%s' "$row" | cut -d'|' -f3)
  lane_repo=$(printf '%s' "$row" | cut -d'|' -f4)
  strip=$(printf '%s' "$row" | cut -d'|' -f5)
  want_files=$(printf '%s' "$row" | cut -d'|' -f6)
  nightly_repo=$(printf '%s' "$row" | cut -d'|' -f7)
  [ -n "$lane_repo" ] || lane_repo="$SRC_REPO"
  # Field 7 "builder": a cross-repo lane whose nightly lives in OUR builder
  # repo (basalt-nightly-<sha>), selected by select-releases.sh the same way
  # as any SRC lane. Stable keeps the author's repo (field 4).
  if [ "$MODE" = "nightly" ] && [ "$nightly_repo" = "builder" ]; then
    lane_repo="$SRC_REPO"
  fi

  # first(...) // empty, NOT 'jq | head -1': on a wide release list jq writes
  # its output in one flush, head exits after the first line and closes the
  # pipe, jq dies of SIGPIPE (141), pipefail kills this script mid-lane with
  # zero output - measured by the reviewer on macOS bash 3.2 (0/20 deaths at
  # 19 KB payload, 8/20 at 20 KB, 20/20 from 22 KB) and the stable PR leg of
  # run 47746097604 died rc 141 right after '-> infernix:' (pre-existing
  # pattern, blame 2085813; the fix is semantic-preserving: 0 matches ->
  # empty, many -> first).
  url=$(rels_for "$lane_repo" | jq -r --arg t "$tag" --arg p "$pattern" \
    'first(.[] | select(.tag_name==$t) | .assets[] | select(.name|test($p)) | .browser_download_url) // empty')

  if [ -z "$url" ]; then
    echo "!! No matching asset for $lane at tag=$tag ($lane_repo)" >&2
    missing="$missing $lane"
    continue
  fi

  echo "-> $lane: $tag ($lane_repo)"
  tmp="/tmp/${lane}.tar.gz"
  # -f: without it curl writes an error page into the tarball and the failure
  # surfaces at tar, one backend later than it should.
  curl -sfL "${AUTH[@]+"${AUTH[@]}"}" "$url" -o "$tmp"
  if [ -n "$strip" ]; then
    # basalt packs a versioned top directory (basalt-v0.5.7-linux-x64/); the
    # image path /opt/llama/basalt is its archive root, so flatten one level.
    mkdir -p "$DEST/$lane"
    tar -xzf "$tmp" -C "$DEST/$lane" --strip-components="$strip"
  else
    tar -xzf "$tmp" -C "$DEST/"
  fi
  rm -f "$tmp"

  # Verify the result, not the download: a truncated tarball used to pass here
  # and fail later in the Dockerfile on a missing COPY path.
  for b in ${want_bins//,/ }; do
    if [ ! -x "$DEST/$lane/$b" ]; then
      echo "!! $lane: $tag unpacked without $b" >&2
      missing="$missing $lane"
    fi
  done
  # Field 6 lists UNCONDITIONALLY required files (basalt opts out: its manifest
  # is the conditional form below, its lane dir must always exist). A tree
  # missing one fails the run here, naming the file, instead of dying later in
  # the Dockerfile as a cryptic COPY/uv error on a path.
  for f in $want_files; do
    if [ ! -f "$DEST/$lane/$f" ]; then
      echo "!! $lane: $tag unpacked without $f" >&2
      missing="$missing $lane"
    fi
  done
  # basalt's python manifest is a two-form union (table comment above; the
  # builder's lane gate carries the same predicate). Detect, record, move on:
  # the venv stage installs by the marker, never by a guess. The lock pair
  # wins over a coexisting requirements.txt (exact pins beat a flat file; a
  # tree carrying both is lock-era, its requirements.txt the leftover). A tree
  # with NEITHER is the red the old single-form assert existed to catch: name
  # both candidates, fail the lane.
  if [ "$lane" = "basalt" ]; then
    if [ -f "$DEST/$lane/pyproject.toml" ] && [ -f "$DEST/$lane/uv.lock" ]; then
      write_basalt_manifest_form lock
      echo "   form: lock (pyproject.toml + uv.lock)"
    elif [ -f "$DEST/$lane/requirements.txt" ]; then
      write_basalt_manifest_form requirements
      echo "   form: requirements (requirements.txt)"
    else
      echo "!! $lane: $tag unpacked with neither pyproject.toml+uv.lock nor requirements.txt - unknown manifest form" >&2
      missing="$missing $lane"
    fi
  fi
done <<< "$selected"

if [ -n "$missing" ]; then
  echo "!! FAILED: no usable binaries for:$missing (mode=$MODE)" >&2
  exit 1
fi

echo "==> Done. Layout under $DEST:"
find "$DEST" -name VERSION.txt | sort
