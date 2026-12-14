# syntax=docker/dockerfile:1
ARG CUDA_TAG=13.4.2-cudnn-runtime-ubuntu26.04@sha256:44d81ee374c0c00192935010483c5f5fadf47941fe09ead0f0ad48d5c09cc611

# ============================================================
# Stage 1 — fetch all fork binaries (lightweight Alpine stage,
# discarded after COPY, keeping runtime image lean).
# ============================================================
FROM alpine:3.20 AS fetcher
RUN apk add --no-cache curl jq bash
ARG BUILD_MODE=stable
# SEL_FINGERPRINT is a fingerprint of the release tags this build is supposed to
# pack, computed on the runner from select-releases.sh. Docker's layer cache keys
# this RUN on (base, COPYed scripts, BUILD_MODE) only, so without an argument that
# changes with the selection, a build that selects a newer upstream release ships
# the PREVIOUS run's downloaded binaries (measured 24.11: two runs, byte-identical
# linux/amd64 config digest, 31 s apart). Echoing the arg here is what puts it in
# the cache key; changing it re-runs the fetch, identical selection stays cached.
ARG SEL_FINGERPRINT=unkeyed
# Authenticated API quota for the fetch layer (measured 07.12: unauthenticated
# fetcher dies 'no token: unauthenticated API allows 60 requests/hour per IP'
# on shared runner IPs). BuildKit ARG is build-time only: it never enters the
# image (no ENV) and never enters the layer cache key - the same run's two
# dispatches 47729490315 / 47729256343 ran the layer with and without it.
ARG GITHUB_TOKEN=""
COPY scripts/fetch-binaries.sh scripts/select-releases.sh /tmp/
RUN echo "fetch-binaries: mode=${BUILD_MODE} fingerprint=${SEL_FINGERPRINT}" && \
    chmod +x /tmp/fetch-binaries.sh /tmp/select-releases.sh && \
    GITHUB_TOKEN="${GITHUB_TOKEN}" /tmp/fetch-binaries.sh "${BUILD_MODE}" /tmp/out && \
    rm -f /tmp/fetch-binaries.sh /tmp/select-releases.sh

# ============================================================
# Stage 2 — llama-swap binary source (CPU minimal image;
# binary is CUDA-agnostic).
# ============================================================
FROM ghcr.io/mostlygeek/llama-swap:cpu AS llama-swap

# ============================================================
# Stage 2b — Basalt Python venv (uv-managed standalone CPython).
#
# basalt's server is Python (serve/ tree) and bin/basalt serve uses a .venv
# placed at the archive root when it is there (docs/platforms.md). The venv
# and the interpreter are built here at their FINAL absolute paths - a venv
# hardcodes the interpreter path in bin/python symlinks and pyvenv.cfg, so
# building at /venv and copying elsewhere is the classic broken move.
#
# uv python install ships python-build-standalone: a self-contained CPython
# (openssl/sqlite bundled) built against glibc 2.17, so it runs on this
# ubuntu base and on a future slimmed base unchanged - no apt python enters
# the runtime image.
# The dependency contract is the AUTHOR's, in WHICHEVER of its two live forms
# the lane shipped: the release train (v0.7.3-era: requirements.txt, 9 pins)
# and everything cut after upstream 6b1012efdb5a (pyproject.toml + uv.lock, the
# same 9 pins, requires-python ">=3.12" - measured on the red ref: 19 packages,
# basalt as a virtual project). Stable fetches the author's repo (old form for
# now), nightly the builder's (new form from the first red-ref publish): both
# forms coexist in this image indefinitely, the fetch stage detects the form
# and writes .manifest-form, this stage installs by it and never guesses.
# requires-python ">=3.12" vs this stage's python3.13: compatible, and not by
# hope - measured end-to-end on uv 0.5.9 (the pinned image): uv python install
# 3.13 (cpython-3.13.1) + uv venv + uv sync --locked --no-install-project on
# the red-ref pair = rc 0, all 9 pins installed, venv imports green.
# Synthesizing a manifest here would ship OUR pins posing as the author's -
# drift with no owner.
# Nightly ships an empty basalt lane (lock-form stub trio - minimal valid uv
# project + marker, written by fetch-binaries.sh): the stage then bakes
# a bare interpreter + empty venv (~40 MB) for a lane that ships no binaries.
# Accepted knowingly: gating the stage behind a build-arg adds a mode the
# workflow would have to keep in sync with fetch's OPTIONAL_NIGHTLY.
# ============================================================
FROM ghcr.io/astral-sh/uv:0.5.9-python3.13-bookworm-slim@sha256:3c1165f681c3f433fae92b87da9d426282b5b7f10a04409ec3be2ccd28778a65 AS basalt-venv
ARG PYTHON_VERSION=3.13
ENV UV_PYTHON_INSTALL_DIR=/opt/uv/python
# Whole lane dir, not named manifest files: the form is not known at build-parse
# time and COPY of a missing file kills the build - a fixed manifest COPY can
# only exist for ONE form. The lane tree (~200 MB unpacked, the engine binary
# included) lands in THIS stage's fs only: it is discarded with the stage, the
# runtime image COPYs /opt/uv and /opt/llama/basalt/.venv out of here, never
# the tree. The cost is build-time layer bytes, not image bytes.
COPY --from=fetcher /tmp/out/basalt /opt/llama/basalt
# The manifest-form handoff, by name, OUTSIDE the lane tree: the lane COPY above
# publishes the author's tree as-is, and a marker written into it would ship in
# the image. A named COPY of a file the fetch stage did not write fails the
# build here with docker naming the path - that is the fail-closed direction,
# the reader's own FATAL below stays for a marker that exists and is garbage.
# The source exists on every basalt path that reaches this stage - the writer is
# called on all three of them: the empty-tag optional-lane stub
# (scripts/fetch-binaries.sh:234), the lock form (:322), the requirements form
# (:325). A tree with neither manifest form fails the FETCH stage before any COPY
# (:327-330), and a lane deleted from the table altogether dies right here with
# docker naming the path: loud, named, and it cannot print a green build.
COPY --from=fetcher /tmp/handoff/basalt.manifest-form /tmp/handoff/basalt.manifest-form
# Quoted heredoc: zero escaping, and the builder does NOT expand $vars - the
# shell sees them all. ARG PYTHON_VERSION arrives as env; runtime vars
# ($(...), $1) stay the shell's. Unquoted heredoc would eat the runtime ones.
RUN <<'EOF'
set -eux
uv python install "$PYTHON_VERSION" --no-cache
PYROOT=$(ls -d /opt/uv/python/cpython-${PYTHON_VERSION}.* | head -1)
[ -x "$PYROOT/bin/python${PYTHON_VERSION}" ]
# The venv is built at its FINAL path /opt/llama/basalt/.venv, not at a build
# address copied sideways: bin/basalt serve resolves .venv/bin/python itself,
# and whatever path resolution the author's launcher uses, the venv is real at
# the documented location - pyvenv.cfg sits next to bin/python there.
uv venv --python "$PYROOT/bin/python${PYTHON_VERSION}" /opt/llama/basalt/.venv
# Install by the form the fetch stage DETECTED (basalt.manifest-form, handoff
# file at /tmp/handoff, copied by name above; the fetcher fails the lane when a
# tree carries neither form, so a missing/garbage marker here means a broken
# handoff, not an unknown lane state - FATAL, no guessing):
#  - lock: uv sync resolves the project at the CWD /opt/llama/basalt and
#    installs into .venv THERE - the same final-path venv built above - so
#    bin/basalt serve finds the pins where the author documented them.
#    --locked, NOT --frozen: measured on uv 0.5.9, the exact pinned image -
#    --frozen installs from a lock that CONTRADICTS pyproject.toml (rc 0 on a
#    hand-drifted pair: pyproject numpy==2.5.2 vs lock 2.5.3), while --locked
#    fails the same drift (rc 2, "The lockfile at `uv.lock` needs to be
#    updated"). The author's lock is consumed as-is: a stale lock is a build
#    failure, never a silent re-resolve. --no-install-project: pyproject
#    declares package=false (virtual: the tree runs from source, never
#    installed), and the flag is the belt against a future packaged project
#    table building the tree's shell into the venv.
#  - requirements: the author's flat pin file, pip semantics - the venv built
#    at the final path above, exactly as this stage shipped for a year.
# manifest-form-gate:begin
# HANDOFF_MARKER is overridable so scripts/test-abi-gate-collateral.sh can point
# this reader at a file it just wrote; the default is the image path.
HANDOFF_MARKER=${HANDOFF_MARKER:-/tmp/handoff/basalt.manifest-form}
FORM=$(cat "$HANDOFF_MARKER" 2>/dev/null || echo missing)
case "$FORM" in
  lock|requirements) ;;
  *)
    echo "FATAL basalt venv stage: no .manifest-form in the lane (expected lock|requirements, got '$FORM') - the fetch stage writes it for every basalt lane; a form guess here is the drift this contract forbids"
    exit 1
    ;;
esac
# manifest-form-gate:end
case "$FORM" in
  lock)
    cd /opt/llama/basalt && uv sync --locked --no-install-project --no-cache
    ;;
  requirements)
    uv pip install --python /opt/llama/basalt/.venv/bin/python --no-cache-dir -r /opt/llama/basalt/requirements.txt
    ;;
esac
# --no-cache / --no-cache-dir: keep the stage layer free of the wheel cache.
chown -R 10001:10001 /opt/uv /opt/llama
EOF

# ============================================================
# Stage 3 — final runtime image
# ============================================================
FROM nvidia/cuda:${CUDA_TAG}

LABEL org.opencontainers.image.title="llama-swap CUDA 13 image" \
      org.opencontainers.image.description="llama-swap + 4 llama.cpp CUDA forks (vanilla/turboquant/atomic/prism) + imp + Infernix + Basalt for CUDA 13.4 / RTX 5090 (sm_120), amd64" \
      org.opencontainers.image.source="https://github.com/tayuLuc/llama-swap-cuda-images" \
      org.opencontainers.image.licenses="MIT"

ENV DEBIAN_FRONTEND=noninteractive

# Runtime deps for the bundled binaries.
#  ca-certificates  any HTTPS calls at runtime (model downloads etc)
#  libgomp1         OpenMP, used by llama.cpp
#  libcurl4/jpeg    imp links both: without them imp-server dies at exec with
#                   "error while loading shared libraries: libcurl.so.4". The
#                   CUDA runtime base ships neither.
RUN apt-get update -qq && \
    apt-get install -y --no-install-recommends \
        ca-certificates libc6 libgomp1 libcurl4 libjpeg-turbo8 curl && \
    rm -rf /var/lib/apt/lists/*

# Non-root app user (GID/UID 10001 matches upstream llama-swap image).
RUN groupadd --system --gid 10001 app && \
    useradd --uid 10001 --gid 10001 --home-dir /app --create-home app

# llama-swap binary — multi-stage COPY sets ownership; chmod for execute.
COPY --chown=app:app --from=llama-swap /app/llama-swap /usr/local/bin/llama-swap
RUN chmod +x /usr/local/bin/llama-swap

# Fork binaries from the fetcher stage.
# COPY --chown + --chmod sets ownership and permissions in one instruction,
# replacing manual tar --owner / chmod +x in the script.
COPY --from=fetcher --chown=app:app --chmod=755 /tmp/out/vanilla /opt/llama/vanilla
COPY --from=fetcher --chown=app:app --chmod=755 /tmp/out/turboquant /opt/llama/turboquant
COPY --from=fetcher --chown=app:app --chmod=755 /tmp/out/prism /opt/llama/prism
COPY --from=fetcher --chown=app:app --chmod=755 /tmp/out/atomic /opt/llama/atomic
# imp is a separate engine, not a llama.cpp fork: the author's own prebuilt
# release (kekzl/imp, v-tags), packed with its own runtime: bin/ shell loaders
# (#!/bin/sh) that exec lib/ld-linux-x86-64.so.2 --library-path lib against
# libexec/imp-*, so the engine resolves its bundled glibc/libcurl/cuBLASLt and
# the apt ones above are not its route. strip=1 in fetch-binaries.sh flattens
# the versioned top dir. The self-build lane died with its source: it cloned
# tayuLuc/imp, a fork of kekzl/imp, deleted between 09.10 and 07.12 (gh api
# 404) - the next lane rebuild would have failed at git clone.
# libcudart.so.13 already exists in the 13.x base, so no CUDA asset is needed.
COPY --from=fetcher --chown=app:app --chmod=755 /tmp/out/imp /opt/llama/imp
# Old-slot bridge (transitional, delete when no config references the old
# path): the self-build lane shipped flat /opt/llama/imp/imp-server, the
# author's tree is bin/+libexec/+lib/ with the loader in bin/. A symlink at
# the old path keeps existing slots launching through the loader; a raw
# exec of libexec/imp-server would die on the bundled glibc (the loader is
# the contract, not a wrapper).
RUN mkdir -p /opt/llama/imp && ln -sf /opt/llama/imp/bin/imp-server /opt/llama/imp/imp-server
# Infernix: NInfer-lineage engine (Dense8/NVFP4 reader), not a llama.cpp fork.
# ffmpeg/curl shared libs installed above; libcudart comes from the CUDA base.
COPY --from=fetcher --chown=app:app --chmod=755 /tmp/out/infernix /opt/llama/infernix
# Unsloth's llama.cpp pr-set (daily HEAD + pinned unmerged PRs, author's own
# prebuilt CUDA 13 bundle - no builder compile). --link: their release train is
# daily, the isolated layer keeps every later layer cache-valid on content
# change. Numeric chown: --link layers have no parent fs to resolve "app".
COPY --link --from=fetcher --chown=10001:10001 --chmod=755 /tmp/out/unsloth /opt/llama/unsloth

# Basalt: MoE engine (jesdga95/basalt, author's linux-x64 release archive:
# bin/ + serve/ + tools/ + data/ + docs/ + a python manifest - requirements.txt
# in the release-train form, pyproject.toml + uv.lock in the post-6b1012efdb5a
# form) - the fetcher's manifest-form handoff marker is NOT in this tree, it
# rides the named /tmp/handoff COPY in the venv stage above, so the published
# image carries the author's files and nothing of ours. bin/basalt serve reads
# its config (models, port) from basalt_config.json
# - supplied per deployment via the mounted /swap-config, not baked here.
# Nightly mode ships an empty dir (cross-repo lane, no nightly releases).
# No --chmod here: exec bits ride in from the tarball; the RUN below chmods
# bin/ specifically. Blanket 755 on the tree would make JSON, docs and the
# manifest files executable - noise for anyone auditing the image.
# --chown numeric: an isolated (--link) layer has no parent filesystem to
# resolve "app" against, buildkit demands uid:gid (10001 = the app user).
COPY --link --from=fetcher --chown=10001:10001 /tmp/out/basalt /opt/llama/basalt
# The venv is COPYed to the author's documented location (.venv at the archive
# root, which bin/basalt serve uses when present) at the same absolute path it
# was built at - venvs hardcode paths, this one hardcodes its own. /opt/venv
# symlink keeps build-time shebangs (#! /opt/venv/bin/python) alive.
# --link on the engine + venv COPYs: their content changes on every selection
# bump, and the isolated layers keep everything declared after them (the
# ffmpeg7 unpack, ENV tail) cache-valid - the gate RUN below is a RUN, it
# re-runs on content change by design, isolation does not skip verification.
COPY --link --from=basalt-venv --chown=10001:10001 /opt/uv /opt/uv
COPY --link --from=basalt-venv --chown=10001:10001 /opt/llama/basalt/.venv /opt/llama/basalt/.venv
# mkdir: nightly ships the stub-only basalt lane (a dir is always COPYed then);
# mkdir -p stays as the belt against COPY of an empty source dir being a
# documented no-op that does NOT create the destination - the symlink
# dereferences the directory, so the dir must exist independently of the lane.
# chmod: exec bits for the engine binaries (the gate checks -x); uv/venv trees
# keep the modes uv set (python launchers, activate scripts).
RUN mkdir -p /opt/llama/basalt \
    && ln -sfn /opt/llama/basalt/.venv /opt/venv \
    && [ ! -d /opt/llama/basalt/bin ] || chmod 755 /opt/llama/basalt/bin/*

# Basalt gates (same ldd-not---help doctrine as the ffmpeg7 gate below):
# every NEEDED of the 176 MB engine binary must resolve here, libcuda.so.1
# exempt (driver library, injected by the container runtime at launch);
# the standalone interpreter must be self-contained on this base; the venv
# must import everything serve/ needs (the author's 9 pins, torch-free by
# design).
# Empty lane dir (nightly): the whole gate is skipped with a note, like infernix.
#
# The ldd gate cannot be `ldd $BIN | awk '/not found/'` alone. glibc's ldd
# (elf/ldd.bash.in) verifies a foreign-architecture binary in the --verify
# probe: it dies BEFORE printing the NEEDED table - message on STDERR, exit 1,
# stdout empty. The 'not found' lines exist only on the trace path of a
# loadable binary, so a pipe-fed awk sees nothing, MISSING stays empty, and an
# arm64 binary in an amd64 image prints 'gate ok' (measured in CI: run
# 47780794743, job stable: 'not a dynamic executable' x2, then 'basalt ABI
# gate ok'). Capture ldd's output WITH STDERR and fail the run on ldd's own
# exit code. The architecture assert below is the belt: the ldd exit code is a
# proxy that fires only when the loader refuses the binary, e_machine is the
# fact - it also catches an arm64 ELF on an arm64 runner, where glibc ldd
# verifies the native ELF and exits 0.
RUN <<'EOF'
set -eux
if [ ! -x /opt/llama/basalt/bin/basalt ]; then
    echo "note: no basalt binaries in this build (cross-repo lane, nightly mode)"
    exit 0
fi
export LD_LIBRARY_PATH="/usr/local/cuda/lib64${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
# No /opt/llama/ffmpeg7 here: basalt's NEEDED has no libav* (pyelftools-measured
# on the v0.7.3 + nightly-000b22f0ea46 binaries: libcudart.so.13,
# libcublas.so.13, libcublasLt.so.13, libstdc++, libm, libgcc_s, libc), and the
# ffmpeg7 layer is unpacked further down this stage - referencing it now would
# point the gate at a directory that does not exist yet (Inkling review).
# basalt is CUDA-only.
# libcuda.so.1 exempt: driver library, injected by the container runtime at
# launch, absent at build time - the only NEEDED the image cannot provide.
# ERA NOTE (upstream 6b1012efdb5a..: CMakeLists.txt:85-88 "The CUDA runtime is
# linked statically everywhere ... a program never needs a cudart library",
# cmake/cublas.cmake "Nothing links cuBLAS itself"): from that commit the
# NEEDED table of bin/basalt carries NO CUDA entry at all (builder CI, run
# 49105822725: libstdc++, libm, libgcc_s, libc, ld-linux only), so the ldd walk
# below - which only sees NEEDED - goes blind exactly where the engine is CUDA.
# Two era-proof probes join it: the .nv_fatbin section (device code is embedded
# in the ELF, invisible to ldd under static cudart) and the presence of the
# dlopen target on the runtime search path (cuBLAS is reached by
# dlopen("libcublas.so.<CUDA major>", src/platform/cublas_library.cpp), never
# by a NEEDED entry, so no ldd form can ever check it).
# e_machine (ELF offset 18, little-endian u16) in hex: x86-64 = 0x003e.
# The compare accepts every od -tx2 width: GNU coreutils prints a 2-byte unit
# zero-padded to 4 digits ('003e'), busybox strips leading zeros ('3e') - both
# forms compared below (measured 12.07: the CI coreutils od prints '003e', the
# leading-zero-strip doctrine is the compact form, not the coreutils one).
# A file too short for the field makes od print nothing, so the compare fails
# closed; a non-ELF file lands on the mismatch the same way.
for B in basalt basalt-vision; do
    BIN="/opt/llama/basalt/bin/$B"
    machine=$(od -An -j18 -N2 --endian=little -tx2 "$BIN" | tr -d ' \n')
    case "$machine" in 3e|003e) ;; *) echo "basalt arch gate failed for $B: e_machine=$machine, expected 3e/003e (EM_X86_64)"; exit 1 ;; esac
    ldd_out=$(ldd "$BIN" 2>&1) || { echo "basalt arch/ldd gate failed on $BIN: $ldd_out"; exit 1; }
    MISSING=$(printf '%s\n' "$ldd_out" | awk '/not found/{print $1}' | grep -v -x -e 'libcuda.so.1' || true)
    if [ -n "$MISSING" ]; then
        echo "basalt ABI gate failed for $B: unresolved libraries: $MISSING"
        printf '%s\n' "$ldd_out" | grep "not found"
        exit 1
    fi
    # .nv_fatbin gate, coreutils-only: readelf lives in binutils and binutils
    # is not a measured fact on this base (the gates here run on od/awk/dd,
    # coreutils is what the base provably ships), so the section table is
    # parsed by hand. ELF64 words: e_ident[EI_CLASS] at 4 and [EI_DATA] at 5,
    # e_shoff at 40 (u64 LE), e_shentsize at 58, e_shnum at 60, e_shstrndx at
    # 62 (u16); entries are 64 bytes: sh_name at +0, sh_type at +4, sh_offset
    # at +24, sh_size at +32, sh_link at +40; the shstrndx-th entry's sh_offset
    # / sh_size locate the section-name string table.
    # THIS IS A SECTION-TABLE WALK, NOT A NAME-POOL GREP: every entry is read,
    # its sh_name is RESOLVED against the pool, and the match must be the name
    # .nv_fatbin with sh_type == SHT_PROGBITS (1) and sh_size > 0; then the
    # section's own bytes are read. elf.h, opened this session (gh api
    # contents): SHT_NULL 0, SHT_PROGBITS 1, SHT_STRTAB 3, SHT_NOBITS 8,
    # SHN_UNDEF 0, SHN_XINDEX 0xffff (ziglibc inc/linux/elf.h:88-94, mirrored
    # by picotool elf/elf.h:25-27). PROGBITS is 1, not 7: 7 is SHT_NOTE
    # (torvalds/linux include/uapi/linux/elf.h:281 SHT_PROGBITS 1, :287 SHT_NOTE
    # 7, :289 SHT_REL 9 - opened this session, gh api contents).
    # The pool is a string table of names that
    # outlive their sections, and a name carries no size - measured
    # (scripts/test-fatbin-gate.sh, 9-case corpus): the PR #23 scan
    # `dd shstrtab | tr '\0' '\n' | grep -qxF .nv_fatbin` returned rc 0 on a
    # sh_size=0 section, on a section whose bytes are 80 bytes of junk, on a
    # NOBITS section, on a name with no section at all, on an objcopy-removed
    # section and on a tree with no device code, and rc 1 FATAL on two LEGAL
    # ELFs (e_shnum == 0 extended numbering, e_shstrndx == SHN_XINDEX).
    # Extended numbering is resolved the way readelf does it: e_shnum == 0 means
    # the real count is shdr[0].sh_size, e_shstrndx == 0xffff (SHN_XINDEX) means
    # the real index is shdr[0].sh_link - a big shipped binary is allowed to use
    # the escape values, that is not a defect.
    # Fails CLOSED, loudly, naming the binary and the header words it read:
    # non-ELF magic, a non-ELF64 / non-little-endian file (the walk reads
    # ELF64 LE words and would parse garbage green), a missing, non-numeric or
    # out-of-file-bounds section header table, an shstrndx that is not a
    # section, a shstrtab that runs past the file end, a named section that is
    # not PROGBITS, a zero-size section, and a section whose bytes run past the
    # file end. An unparseable file never exits 0. Measured green on all four
    # shipping bins
    # (v0.7.3 + nightly-000b22f0ea46, basalt + basalt-vision; fatbin 191.5 MB /
    # 194.6 MB / 531 KB / 543 KB, pyelftools cross-check - those sizes are
    # sh_size of this section, the same field the walk now requires; the walk's
    # own numbers print in the OK line below, measured on the shipping bins by
    # every PR build of this file).
    # fatbin-gate:begin
    # scripts/test-fatbin-gate.sh extracts the lines between this marker and
    # the closing marker of the same name and runs them per case file, so the
    # harness tests THIS code and cannot drift from it. Needs $B (name) + $BIN.
    magic=$(od -An -N4 -tx1 "$BIN" | tr -d ' \n')
    [ "$magic" = "7f454c46" ] || { echo "FATAL basalt fatbin gate: $B is not an ELF (magic=$magic)"; exit 1; }
    # Every word below is read through `| tr -d ' \n'`, so a failed od leaves
    # the variable EMPTY (measured: GNU coreutils 9.12 od exits 1 and prints
    # nothing when -j skips past the file end; the pipeline tail hides its rc,
    # which is also why `set -e` cannot be the guard here). The digit check
    # below is the guard, and every file size is checked against the file.
    e_class=$(od -An -j4 -N1 -tu1 "$BIN" 2>/dev/null | tr -d ' \n')
    e_data=$(od -An -j5 -N1 -tu1 "$BIN" 2>/dev/null | tr -d ' \n')
    if [ "$e_class" != "2" ] || [ "$e_data" != "1" ]; then
        echo "FATAL basalt fatbin gate: $B is not a little-endian ELF64 (e_ident[EI_CLASS]=$e_class e_ident[EI_DATA]=$e_data, expected 2/1) - the walk reads ELF64 little-endian words, device code cannot be proven, refusing"
        exit 1
    fi
    fsz=$(wc -c < "$BIN" | tr -d ' ')
    shoff=$(od -An -j40 -N8 --endian=little -tu8 "$BIN" 2>/dev/null | tr -d ' \n')
    shentsize=$(od -An -j58 -N2 --endian=little -tu2 "$BIN" 2>/dev/null | tr -d ' \n')
    shnum=$(od -An -j60 -N2 --endian=little -tu2 "$BIN" 2>/dev/null | tr -d ' \n')
    shstrndx=$(od -An -j62 -N2 --endian=little -tu2 "$BIN" 2>/dev/null | tr -d ' \n')
    hdrwords="e_shoff=$shoff e_shentsize=$shentsize e_shnum=$shnum e_shstrndx=$shstrndx filesize=$fsz"
    for W in "$shoff" "$shentsize" "$shnum" "$shstrndx" "$fsz"; do
        case "$W" in
            ''|*[!0-9]*)
                echo "FATAL basalt fatbin gate: $B section table unreadable / out of bounds (read: $hdrwords) - device code cannot be proven, refusing"
                exit 1
                ;;
        esac
    done
    [ "$shentsize" = "64" ] || { echo "FATAL basalt fatbin gate: $B has e_shentsize=$shentsize, not the 64 of Elf64_Shdr this walk reads ($hdrwords) - device code cannot be proven, refusing"; exit 1; }
    # The table must sit inside the file; shnum is then bounded by the bytes
    # left for it, so no arithmetic overflow on a hostile u64 shdr[0].sh_size.
    if [ "$shoff" -le 0 ] || [ "$shoff" -ge "$fsz" ] || [ $((shoff + 64)) -gt "$fsz" ]; then
        echo "FATAL basalt fatbin gate: $B section table unreadable / out of bounds (read: $hdrwords) - a fully stripped binary carries no proof of device code, refusing"
        exit 1
    fi
    # ELF64 extended numbering (elf.h: SHN_UNDEF count and SHN_XINDEX live in
    # the first section header). readelf does the same two substitutions.
    sec0_size=$(od -An -j$((shoff + 32)) -N8 --endian=little -tu8 "$BIN" 2>/dev/null | tr -d ' \n')
    sec0_link=$(od -An -j$((shoff + 40)) -N4 --endian=little -tu4 "$BIN" 2>/dev/null | tr -d ' \n')
    for W in "$sec0_size" "$sec0_link"; do
        case "$W" in
            ''|*[!0-9]*)
                echo "FATAL basalt fatbin gate: $B section table unreadable / out of bounds (read: $hdrwords shdr[0].sh_size=$sec0_size shdr[0].sh_link=$sec0_link) - device code cannot be proven, refusing"
                exit 1
                ;;
        esac
    done
    [ "$shnum" != "0" ] || shnum="$sec0_size"
    [ "$shstrndx" != "65535" ] || shstrndx="$sec0_link"
    max_shnum=$(( (fsz - shoff) / 64 ))
    if [ "$shnum" -le 0 ] || [ "$shnum" -gt "$max_shnum" ] || [ "$shstrndx" -ge "$shnum" ]; then
        echo "FATAL basalt fatbin gate: $B section table unreadable / out of bounds (read: $hdrwords resolved: shnum=$shnum shstrndx=$shstrndx max_shnum=$max_shnum) - device code cannot be proven, refusing"
        exit 1
    fi
    str_base=$((shoff + shstrndx * 64))
    str_off=$(od -An -j$((str_base + 24)) -N8 --endian=little -tu8 "$BIN" 2>/dev/null | tr -d ' \n')
    str_sz=$(od -An -j$((str_base + 32)) -N8 --endian=little -tu8 "$BIN" 2>/dev/null | tr -d ' \n')
    case "$str_off$str_sz" in
        ''|*[!0-9]*)
            echo "FATAL basalt fatbin gate: $B section table unreadable / out of bounds (read: $hdrwords shstrndx=$shstrndx sh_offset=$str_off sh_size=$str_sz) - device code cannot be proven, refusing"
            exit 1
            ;;
    esac
    if [ "$str_sz" -le 0 ] || [ "$str_off" -ge "$fsz" ] || [ "$str_sz" -gt $((fsz - str_off)) ]; then
        echo "FATAL basalt fatbin gate: $B section table unreadable / out of bounds (read: $hdrwords shstrndx=$shstrndx sh_offset=$str_off sh_size=$str_sz filesize=$fsz) - the section-name string table runs past the file, refusing"
        exit 1
    fi
    i=0
    found=0
    while [ "$i" -lt "$shnum" ]; do
        ent=$((shoff + i * 64))
        sh_name=$(od -An -j"$ent" -N4 --endian=little -tu4 "$BIN" 2>/dev/null | tr -d ' \n')
        sh_type=$(od -An -j$((ent + 4)) -N4 --endian=little -tu4 "$BIN" 2>/dev/null | tr -d ' \n')
        sh_off=$(od -An -j$((ent + 24)) -N8 --endian=little -tu8 "$BIN" 2>/dev/null | tr -d ' \n')
        sh_size=$(od -An -j$((ent + 32)) -N8 --endian=little -tu8 "$BIN" 2>/dev/null | tr -d ' \n')
        case "$sh_name$sh_type$sh_off$sh_size" in
            ''|*[!0-9]*)
                echo "FATAL basalt fatbin gate: $B section table unreadable / out of bounds (section $i of $shnum read: sh_name=$sh_name sh_type=$sh_type sh_offset=$sh_off sh_size=$sh_size; $hdrwords) - device code cannot be proven, refusing"
                exit 1
                ;;
        esac
        # The name is an offset into the pool; out of the pool means "not our
        # section", 32 bytes is the read window (.nv_fatbin is 10 + NUL).
        name=""
        if [ "$sh_name" -lt "$str_sz" ]; then
            name=$(dd if="$BIN" bs=1 skip=$((str_off + sh_name)) count=32 2>/dev/null | tr '\0' '\n' | head -n1)
        fi
        if [ "$name" = ".nv_fatbin" ]; then
            if [ "$sh_type" != "1" ]; then
                echo "FATAL basalt fatbin gate: $B has a .nv_fatbin section (index $i) with sh_type=$sh_type, not SHT_PROGBITS(1) - a named section that is not file-backed content (SHT_NOBITS(8) is named and sized and carries no bytes at all) proves no device code, refusing"
                exit 1
            fi
            if [ "$sh_size" -le 0 ]; then
                echo "FATAL basalt fatbin gate: $B has a .nv_fatbin section (index $i) with sh_size=$sh_size - the name is real, the bytes are not: no device code, refusing"
                exit 1
            fi
            if [ "$sh_off" -ge "$fsz" ] || [ "$sh_size" -gt $((fsz - sh_off)) ]; then
                echo "FATAL basalt fatbin gate: $B section table unreadable / out of bounds (.nv_fatbin index $i sh_offset=$sh_off sh_size=$sh_size filesize=$fsz) - the section runs past the file, refusing"
                exit 1
            fi
            head16=$(od -An -j"$sh_off" -N16 -tx1 "$BIN" 2>/dev/null | tr -d ' \n')
            if [ "${#head16}" -lt 8 ]; then
                echo "FATAL basalt fatbin gate: $B .nv_fatbin (index $i, sh_size=$sh_size) at sh_offset=$sh_off yields '$head16' - fewer than 4 readable bytes, device code cannot be proven, refusing"
                exit 1
            fi
            # Content assert. The constant is not a guess: PR #24 shipped this
            # gate as PRINT-only and let the CI log read the bytes off the
            # shipping binaries, and four samples across BOTH lanes agree -
            # run 49183073252 (build-image (stable), basalt v0.7.3):
            #   basalt         sh_size=191554912 sh_offset=20188136 first16=50ed55ba01001000684b010000000000
            #   basalt-vision  sh_size=531688    sh_offset=747048   first16=50ed55ba01001000b018000000000000
            # run 49183872022 (build-image (nightly), basalt-nightly-2f0ccd71e7a3):
            #   basalt         sh_size=212908288 sh_offset=24474312 first16=50ed55ba01001000184d010000000000
            #   basalt-vision  sh_size=542928    sh_offset=1435704  first16=50ed55ba01001000a018000000000000
            # Bytes 0-3 = 50 ed 55 ba = 0xBA55ED50, the file-side container
            # header: CUDA include/fatbinary.h:61 `#define FATBIN_MAGIC
            # 0xBA55ED50` with struct fatBinaryHeader { u32 magic; u16 version;
            # u16 headerSize; u64 fatSize; } at :78-84, mirrored by Mesa
            # src/nouveau/cubin/nv_fatbin_defs.h:12. It is NOT the host-side
            # __fatBinC_Wrapper_t (magic 0x466243B1, lupine lupine_fatbin.h:6-15,46)
            # - the linked .so stores the container, not the wrapper; fixture
            # 11_wrapper_form_payload is that wrapper shape and this gate refuses
            # it, which is what proves the assert is live and not a tautology.
            # The words asserted are exactly the four samples support: magic,
            # version=1, headerSize=16, and a section big enough to hold the
            # 16-byte header. fatSize is READ and PRINTED, never compared to
            # sh_size: the section is a CHAIN of fatbin records, the first
            # record's fatSize is a fraction of the section (stable basalt
            # 0x14b68 = 84840 inside sh_size = 191554912). Walking the whole
            # chain is the boundary this gate does NOT take: it would mean a
            # second fatbinary parser in POSIX sh with no second implementation
            # to cross-check, and it buys no evidence the OK line does not
            # already print. HONEST CONSTRAINT: this is a regression fence
            # around what nvcc 13.x emits for THIS image - measured on our four
            # shipping samples - not a claim about the fatbinary format beyond
            # the two headers cited above.
            if [ "$sh_size" -lt 16 ]; then
                echo "FATAL basalt fatbin gate: $B .nv_fatbin (index $i) sh_size=$sh_size is shorter than the 16-byte fatBinaryHeader (u32 magic + u16 version + u16 headerSize + u64 fatSize, CUDA include/fatbinary.h:78-84) read at sh_offset=$sh_off - observed first16=$head16, refusing"
                exit 1
            fi
            fb_magic=$(od -An -j"$sh_off" -N4 -tx1 "$BIN" 2>/dev/null | tr -d ' \n')
            fb_ver=$(od -An -j$((sh_off + 4)) -N2 --endian=little -tu2 "$BIN" 2>/dev/null | tr -d ' \n')
            fb_hsz=$(od -An -j$((sh_off + 6)) -N2 --endian=little -tu2 "$BIN" 2>/dev/null | tr -d ' \n')
            fb_fsize=$(od -An -j$((sh_off + 8)) -N8 --endian=little -tu8 "$BIN" 2>/dev/null | tr -d ' \n')
            fb_words="magic_bytes=$fb_magic version=$fb_ver headerSize=$fb_hsz fatSize=$fb_fsize sh_size=$sh_size sh_offset=$sh_off first16=$head16"
            case "$fb_magic" in
                ''|*[!0-9a-f]*)
                    echo "FATAL basalt fatbin gate: $B .nv_fatbin (index $i) fatBinaryHeader unreadable (read: $fb_words) - od returned a non-hex/decimal word, device code cannot be proven, refusing"
                    exit 1
                    ;;
            esac
            case "$fb_ver$fb_hsz$fb_fsize" in
                ''|*[!0-9]*)
                    echo "FATAL basalt fatbin gate: $B .nv_fatbin (index $i) fatBinaryHeader unreadable (read: $fb_words) - od returned a non-numeric word, device code cannot be proven, refusing"
                    exit 1
                    ;;
            esac
            if [ "$fb_magic" != "50ed55ba" ]; then
                echo "FATAL basalt fatbin gate: $B .nv_fatbin (index $i) does not start with the fatBinaryHeader magic: bytes 0-3 = $fb_magic, expected 50ed55ba (0xBA55ED50 little-endian, CUDA include/fatbinary.h:61) (read: $fb_words) - the section is named and sized and its content is not a CUDA fatbin container, refusing"
                exit 1
            fi
            if [ "$fb_ver" != "1" ] || [ "$fb_hsz" != "16" ]; then
                echo "FATAL basalt fatbin gate: $B .nv_fatbin (index $i) magic is right but the header is not: version=$fb_ver headerSize=$fb_hsz, expected version=1 headerSize=16 (struct fatBinaryHeader, CUDA include/fatbinary.h:78-84; measured version=1 headerSize=16 on all four shipping samples) (read: $fb_words) - refusing"
                exit 1
            fi
            # The content witness stays printed, and now it prints what it
            # asserted: a build that ever sees a different record shape has the
            # numbers on record in the same line, next to the section fields.
            echo "basalt fatbin gate ok: $B .nv_fatbin section index $i sh_type=$sh_type sh_size=$sh_size sh_offset=$sh_off first16=$head16 fatBinaryHeader magic=0x$fb_magic version=$fb_ver headerSize=$fb_hsz fatSize=$fb_fsize (first record of the chain)"
            found=1
            break
        fi
        i=$((i + 1))
    done
    if [ "$found" != "1" ]; then
        echo "FATAL basalt fatbin gate: $B has no .nv_fatbin section - a CUDA build embeds device code there; a CPU-only build of this tree carries none, and under static cudart ldd cannot tell the two apart"
        exit 1
    fi
    # fatbin-gate:end
done
# The dlopen blind spot, closed on the file side: the engine opens cuBLAS at
# the first call through the system loader (cublas_library.cpp builds the name
# as "libcublas.so." + CUDA major; a CUDA 13 build opens libcublas.so.13), so
# the soname must exist on the search path the container runs with - here the
# export above, in the runtime ENV LD_LIBRARY_PATH (bottom of this stage).
# What this probe does NOT catch, by construction: dlopen() SUCCESS (a libcublas
# with a glibc newer than this base opens the file, then dies on symbols -
# invisible at build time), SASS COVERAGE (.nv_fatbin proves device code
# exists, not that it carries sm_120 SASS - that reading needs cuobjdump, not
# shipped in the CUDA runtime base; the builder's device-code/arch gate is the
# compile-side half), and the driver side (libcuda.so.1 exists only at launch).
# cublas-gate:begin
CUBLAS=""
# ':'-separated search path, split POSIX-style. The merged loop was
# `for D in $(printf '%s' "$LD_LIBRARY_PATH" | tr ':' ' ')`: word splitting
# turns one path containing a space into two paths (measured: an entry
# '<tmp>/cublas probe/lib' became '<tmp>/cublas' + 'probe/lib', old loop rc 1
# with libcublas.so.13 sitting in the first one), and every entry is
# glob-expanded by that unquoted command substitution before the body sees it.
# No bash here: this heredoc carries no SHELL directive, /bin/sh is dash, dash
# has no arrays - the positional parameters ARE the array. set -f stops
# pathname expansion, IFS=':' makes ':' the only split character, "$@" keeps
# each field whole. A ':' cannot occur inside a search path (it is the
# separator), so the split loses nothing.
# if/fi, not `[ -e "$F" ] && CUBLAS=...`: a failing LAST command of a for-body
# becomes the loop's exit status, and whether `set -e` then takes the compound
# command is a corner POSIX leaves to the shell (measured here, dash 0.5.10.2,
# LD_LIBRARY_PATH ending in a directory with no match: rc 0, OK line printed -
# the AND-list's failing test is exempt from errexit). if/fi has status 0 by
# construction, so this gate's rc never depends on that corner.
set -f
OLD_IFS=$IFS
IFS=':'
# shellcheck disable=SC2086  # the IFS split is the point of this line
set -- $LD_LIBRARY_PATH
IFS=$OLD_IFS
set +f
for D in "$@"; do
    for F in "$D"/libcublas.so.13*; do
        if [ -e "$F" ]; then CUBLAS="$F"; fi
    done
done
[ -n "$CUBLAS" ] || { echo "FATAL basalt cuBLAS gate: no libcublas.so.13* on LD_LIBRARY_PATH ($LD_LIBRARY_PATH) - the engine dlopens it at the first cuBLAS call, and a runtime dlopen failure is invisible to every build-time ldd"; exit 1; }
# The evidence line is inside the block: the harness asserts the green run names
# the file it found, so a block that goes green silently cannot pass.
echo "basalt ABI gate ok (basalt + basalt-vision; x86-64 e_machine asserted; libcuda.so.1 exempt; .nv_fatbin present; $CUBLAS visible on the runtime search path)"
# cublas-gate:end
# Same capture form as the engine gates above (the file is an x86-64
# python-build-standalone interpreter, so ldd's exit code is the signal here,
# not the awk on a NEEDED table: a broken interpreter prints nothing and must
# not read as green).
ldd_py=$(ldd /opt/venv/bin/python 2>&1) || { echo "standalone python arch/ldd gate failed: $ldd_py"; exit 1; }
printf '%s\n' "$ldd_py" | awk '/not found/{print $1}' | grep . && { echo "standalone python gate failed: see not-found above"; exit 1; } || true
/opt/venv/bin/python -c "import sys; print('python', sys.version.split()[0], 'venv gate ok')"
# ssl + sqlite3 are the python-build-standalone classics (libssl/libffi not
# self-contained on a new base); the nine below are the author's runtime set
# in BOTH forms (requirements.txt's 9 pins == pyproject.toml's 9 project
# dependencies, measured byte-identical on 13.12), and in lock form uv.lock
# pins every one of them (measured: a uv 0.5.9 --locked sync of the red-ref
# pair imports every module below, rc 0). If upstream ever drops a module
# from the manifest, this line goes red on the import, not on a guess.
/opt/venv/bin/python -c "import ssl, sqlite3, numpy, jinja2, markupsafe, regex, yaml, tqdm, PIL, pypdf, psutil; print('basalt venv imports ok')"
# python-floor-gate:begin
# Interpreter floor: lock form carries the author's OWN number - requires-python
# in pyproject.toml (measured ">=3.12" at the red ref, upstream a9c553b19416
# "serve: require Python 3.12") - so the venv interpreter is compared against
# the floor parsed from the shipped file. A pyproject present with no parsable
# floor is FATAL: silence here would ship an old interpreter green.
# Requirements form ships no pyproject (its 3.12 floor is a commit-message
# claim, not a shipped file) - the documented serve/ 3.10 floor stays.
# The floor is read by tomllib in the venv python, not by sed: the merged sed
# was `s/^requires-python[[:space:]]*=[[:space:]]*">=\([0-9]*\.[0-9]*\).*/\1/p`,
# which (measured, scripts/test-abi-gate-collateral.sh) read NO floor from
# `requires-python = '>=3.12'` (single quote), from an indented key, from
# `>=3.12` in single quotes, and from `~=3.12`, so those FATALed a build with a
# green venv (false red); and it took the FIRST match anywhere in the file
# (false green: a `[tool.ruff] requires-python = ">=3.9"` above `[project]`
# became the floor), collapsed `>=3.13.1` to `3.13` and then passed a 3.13.0
# venv (patch level invisible), and turned `~=3.12` into a `>=3.12` claim.
# tomllib sees [project].requires-python and nothing else, quotes and
# whitespace included, and the comparison runs in the venv python at full
# patch level. BASALT_TOML / BASALT_PY exist so the harness can run THIS block
# against fixture manifests and a local python; the defaults are the image
# paths.
BASALT_TOML=${BASALT_TOML:-/opt/llama/basalt/pyproject.toml}
BASALT_PY=${BASALT_PY:-/opt/venv/bin/python}
if [ -f "$BASALT_TOML" ]; then
    floor_rc=0
    pyout=$("$BASALT_PY" - "$BASALT_TOML" <<'PYFLOOR'
import re, sys, tomllib
# Line 1 of stdout = the floor (the shell echoes it in its own messages);
# line 2 = the OK line, printed only when every specifier holds. rc: 0 ok,
# 1 venv below the floor, 2 no [project].requires-python, 3 TOML unreadable,
# 4 a specifier this gate does not implement (fail CLOSED, never a guess).
try:
    with open(sys.argv[1], "rb") as fh:
        data = tomllib.load(fh)
except Exception as exc:
    print("tomllib: " + type(exc).__name__, file=sys.stderr)
    raise SystemExit(3)
proj = data.get("project")
spec = proj.get("requires-python") if isinstance(proj, dict) else None
if not isinstance(spec, str) or not spec.strip():
    raise SystemExit(2)
spec = spec.strip()
print(spec)
v = sys.version_info[:3]
def key(text):
    return tuple(int(p) for p in re.findall(r"\d+", text))
def pad(pair, n):
    return pair + (0,) * (n - len(pair))
def ge(a, b):
    n = max(len(a), len(b)); a, b = pad(a, n), pad(b, n)
    return a >= b
def eq(a, b):
    n = max(len(a), len(b)); return pad(a, n) == pad(b, n)
for item in (part.strip() for part in spec.split(",")):
    m = re.fullmatch(r"(>=|~=|==|<=|!=|<|>)?\s*([0-9][0-9A-Za-z.\-+]*)", item)
    if not m:
        print("specifier '" + item + "' is not implemented by this gate", file=sys.stderr)
        raise SystemExit(4)
    op, want = m.group(1) or "==", key(m.group(2))
    if op == ">=" and not ge(v, want): raise SystemExit(1)
    if op == ">" and not (ge(v, want) and not eq(v, want)): raise SystemExit(1)
    if op == "==" and not eq(v, want): raise SystemExit(1)
    if op == "!=" and eq(v, want): raise SystemExit(1)
    if op == "<=" and not ge(want, v): raise SystemExit(1)
    if op == "<" and not (ge(want, v) and not eq(v, want)): raise SystemExit(1)
    # ~=X.Y[.Z]: at least X.Y[.Z] and the same prefix before its last part.
    # `==` here is exact on the padded tuple, not PEP 440 prefix matching: a
    # manifest shipping `==3.12` against a 3.12.1 venv fails CLOSED, which is
    # the safe direction for a build gate.
    if op == "~=" and not (ge(v, want) and v[:len(want) - 1] == want[:len(want) - 1]):
        raise SystemExit(1)
print("venv python %d.%d.%d satisfies requires-python %s" % (v[0], v[1], v[2], spec))
PYFLOOR
) || floor_rc=$?
    floor=$(printf '%s\n' "$pyout" | head -n1)
    case "$floor_rc" in
        0) printf '%s\n' "$pyout" | tail -n +2 ;;
        1) echo "basalt python gate failed: venv interpreter below requires-python $floor"; exit 1 ;;
        2) echo "FATAL basalt python gate: pyproject.toml present, no parsable requires-python floor ($BASALT_TOML carries no [project].requires-python string - a requires-python under a [tool.*] table is not the project floor)"; exit 1 ;;
        3) echo "FATAL basalt python gate: pyproject.toml present, no parsable requires-python floor ($BASALT_TOML is not readable as TOML by the venv python)"; exit 1 ;;
        *) echo "FATAL basalt python gate: pyproject.toml present, no parsable requires-python floor (requires-python '$floor' carries a specifier this gate does not implement, and guessing a floor is the false-green this gate exists to prevent)"; exit 1 ;;
    esac
else
    "$BASALT_PY" -c "import sys; assert sys.version_info[:2] >= (3, 10), 'serve/ needs py>=3.10'"
fi
# python-floor-gate:end
EOF

# Unsloth ABI gate (same doctrine as the basalt gate): every NEEDED of the
# author's prebuilt must resolve on THIS base - we ship their binary without
# compiling it, so the image is the first place linkage can be checked.
# -newer bundle: CUDA static, glibc floor 2.4 (objdump-measured 27.11), no
# libav* NEEDED (ffmpeg statically bundled), so it runs before the ffmpeg7
# unpack. libcuda.so.1 exempt: driver library, injected at launch.
# Empty lane dir: COPY of an empty dir is a no-op - mkdir, gate skips with a
# note (basalt pattern).
RUN set -eux; \
    mkdir -p /opt/llama/unsloth; \
    if [ ! -x /opt/llama/unsloth/llama-server ]; then \
        echo "note: no unsloth binaries in this build (cross-repo lane, no release this mode)"; \
    else \
        BIN=/opt/llama/unsloth/llama-server; \
        machine=$(od -An -j18 -N2 --endian=little -tx2 "$BIN" | tr -d ' \n'); \
        case "$machine" in 3e|003e) ;; *) echo "unsloth arch gate failed: e_machine=$machine, expected 3e/003e (EM_X86_64)"; exit 1 ;; esac; \
        ldd_out=$(LD_LIBRARY_PATH=/usr/local/cuda/lib64 ldd "$BIN" 2>&1) || { echo "unsloth arch/ldd gate failed on $BIN: $ldd_out"; exit 1; }; \
        MISSING=$(printf '%s\n' "$ldd_out" | awk '/not found/{print $1}' | grep -v -x -e 'libcuda.so.1' || true); \
        if [ -n "$MISSING" ]; then \
            echo "unsloth ABI gate failed: unresolved libraries: $MISSING"; \
            printf '%s\n' "$ldd_out" | grep "not found"; \
            exit 1; \
        fi; \
        echo "unsloth ABI gate ok (x86-64 e_machine asserted)"; \
    fi

# imp ABI gate (same doctrine as basalt/unsloth, one addition: the author's
# prebuilt resolves its libraries through its OWN loader - bin/imp-server execs
# lib/ld-linux-x86-64.so.2 --library-path lib against libexec/imp-server - so
# ldd must run through that same loader, not the base image's: the plain ldd
# route resolves the binary against Ubuntu 26.04 symbols the base does not
# carry and cries "not found" at a shipping tree, and the loader path is the
# one the container will actually run. Empty lane dir: gate skips with a note.
RUN set -eux; \
    mkdir -p /opt/llama/imp; \
    if [ ! -f /opt/llama/imp/bin/imp-server ]; then \
        echo "note: no imp binaries in this build (cross-repo lane, no release this mode)"; \
    else \
        LD=/opt/llama/imp/lib/ld-linux-x86-64.so.2; \
        test -x "$LD" || { echo "imp loader gate failed: $LD missing"; exit 1; }; \
        for B in imp-server imp-cli; do \
            BIN=/opt/llama/imp/libexec/$B; \
            test -x "$BIN" || { echo "imp gate failed: $BIN missing"; exit 1; }; \
            machine=$(od -An -j18 -N2 --endian=little -tx2 "$BIN" | tr -d ' \n'); \
            case "$machine" in 3e|003e) ;; *) echo "imp arch gate failed for $B: e_machine=$machine, expected 3e/003e (EM_X86_64)"; exit 1 ;; esac; \
            ldd_out=$("$LD" --library-path /opt/llama/imp/lib --verify "$BIN" "" 2>&1) || { echo "imp loader gate failed on $B: $ldd_out"; exit 1; }; \
        done; \
        head -n1 /opt/llama/imp/bin/imp-server | grep -q '^#!' || { echo "imp gate failed: bin/imp-server is not an interpreter script"; exit 1; }; \
        echo "imp gate ok (x86-64 e_machine asserted on libexec; loader --verify green on both binaries)"; \
    fi

# vanilla is the default llama-server on PATH.
# CUDA runtime .so's come from the nvidia/cuda base image (/usr/local/cuda/lib64).
ENV PATH="/opt/llama/vanilla:${PATH}"
# ffmpeg 7 ABI: all fork binaries (Infernix and the llama.cpp lanes) carry
# NEEDED libav*60/58/7 with versioned symbols LIBAV*_* — built on Ubuntu 24.04.
# SONAME aliases are NOT enough: ffmpeg 8 does not export the old version
# nodes. Install the real noble packages --download-only (they would conflict
# with the resolute system ffmpeg), unpack them to a private directory and put
# it on LD_LIBRARY_PATH. -t noble pins the whole dependency closure to noble so
# every NEEDED soname comes from the same distro the binaries were built on.
# Drop when the lanes build on 26.04 or upstream ships ffmpeg-8 binaries.
RUN set -eux; \
    echo 'deb http://archive.ubuntu.com/ubuntu noble main universe' > /etc/apt/sources.list.d/noble.list; \
    apt-get update -qq; \
    mkdir -p /tmp/ff7 /opt/llama/ffmpeg7; \
    apt-get install -y -d -t noble --no-install-recommends libavcodec60 libavformat60 libavutil58 libswscale7; \
    cd /var/cache/apt/archives; \
    for f in ./*.deb; do dpkg -x "$f" /tmp/ff7; done; \
    find /tmp/ff7/usr/lib/x86_64-linux-gnu -maxdepth 1 -name '*.so.*' -exec mv -t /opt/llama/ffmpeg7/ {} +; \
    if [ ! -x /opt/llama/infernix/infernix-serve ]; then \
        echo "note: no infernix binaries in this build (optional lane, nightly mode)"; \
    else \
        BIN=/opt/llama/infernix/infernix-serve; \
        machine=$(od -An -j18 -N2 --endian=little -tx2 "$BIN" | tr -d ' \n'); \
        case "$machine" in 3e|003e) ;; *) echo "ffmpeg7 arch gate failed: e_machine=$machine, expected 3e/003e (EM_X86_64)"; exit 1 ;; esac; \
        ldd_out=$(LD_LIBRARY_PATH=/opt/llama/ffmpeg7 ldd "$BIN" 2>&1) || { echo "ffmpeg7 arch/ldd gate failed on $BIN: $ldd_out"; exit 1; }; \
        MISSING=$(printf '%s\n' "$ldd_out" | awk '/not found/{print $1}' | grep -v -x -e 'libcuda.so.1' || true); \
        if [ -n "$MISSING" ]; then \
            echo "ffmpeg7 ABI gate failed: unresolved libraries: $MISSING"; \
            printf '%s\n' "$ldd_out" | grep "not found"; \
            exit 1; \
        fi; \
        echo "ffmpeg7 ABI gate ok (x86-64 e_machine asserted; libcuda.so.1 exempt: the driver library is injected by the container runtime, absent at build time)"; \
    fi; \
    rm -rf /tmp/ff7 /var/cache/apt/archives /var/lib/apt/lists/* /etc/apt/sources.list.d/noble.list
ENV LD_LIBRARY_PATH="/opt/llama/ffmpeg7"

ENV LD_LIBRARY_PATH="/usr/local/cuda/lib64:${LD_LIBRARY_PATH:-}"

# llama-swap config.
COPY --chown=app:app llama-swap/config.yaml /etc/llama-swap/config.yaml

EXPOSE 8080
WORKDIR /models

# Run as the non-root app user (matches upstream llama-swap image).
USER app

CMD ["llama-swap", "--config", "/etc/llama-swap/config.yaml", "--host", "0.0.0.0", "--port", "8080"]
