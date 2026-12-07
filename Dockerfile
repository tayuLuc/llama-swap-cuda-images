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
# Nightly ships an empty basalt lane (stub requirements): the stage then bakes
# a bare interpreter + empty venv (~40 MB) for a lane that ships no binaries.
# Accepted knowingly: gating the stage behind a build-arg adds a mode the
# workflow would have to keep in sync with fetch's OPTIONAL_NIGHTLY.
# ============================================================
FROM ghcr.io/astral-sh/uv:0.5.9-python3.13-bookworm-slim@sha256:3c1165f681c3f433fae92b87da9d426282b5b7f10a04409ec3be2ccd28778a65 AS basalt-venv
ARG PYTHON_VERSION=3.13
ENV UV_PYTHON_INSTALL_DIR=/opt/uv/python
COPY --from=fetcher /tmp/out/basalt/requirements.txt /tmp/basalt-requirements.txt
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
uv pip install --python /opt/llama/basalt/.venv/bin/python --no-cache-dir -r /tmp/basalt-requirements.txt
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
# bin/ + serve/ + tools/ + data/ + docs/ + requirements.txt), not a llama.cpp
# fork. bin/basalt serve reads its config (models, port) from basalt_config.json
# - supplied per deployment via the mounted /swap-config, not baked here.
# Nightly mode ships an empty dir (cross-repo lane, no nightly releases).
# No --chmod here: exec bits ride in from the tarball; the RUN below chmods
# bin/ specifically. Blanket 755 on the tree would make JSON, docs and
# requirements.txt executable - noise for anyone auditing the image.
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
# mkdir: nightly ships an empty basalt lane, and COPY of an empty source dir
# is a documented no-op that does NOT create the destination - the symlink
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
# must import everything serve/ needs (requirements.txt, torch-free by design).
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
# No /opt/llama/ffmpeg7 here: basalt's NEEDED (objdump-measured: cudart, cublas,
# cublasLt, stdc++, gcc_s, m, libc) has no libav*, and the ffmpeg7 layer is
# unpacked further down this stage - referencing it now would point the gate at
# a directory that does not exist yet (Inkling review). basalt is CUDA-only.
# libcuda.so.1 exempt: driver library, injected by the container runtime at
# launch, absent at build time - the only NEEDED the image cannot provide.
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
done
echo "basalt ABI gate ok (basalt + basalt-vision; x86-64 e_machine asserted; libcuda.so.1 exempt)"
# Same capture form as the engine gates above (the file is an x86-64
# python-build-standalone interpreter, so ldd's exit code is the signal here,
# not the awk on a NEEDED table: a broken interpreter prints nothing and must
# not read as green).
ldd_py=$(ldd /opt/venv/bin/python 2>&1) || { echo "standalone python arch/ldd gate failed: $ldd_py"; exit 1; }
printf '%s\n' "$ldd_py" | awk '/not found/{print $1}' | grep . && { echo "standalone python gate failed: see not-found above"; exit 1; } || true
/opt/venv/bin/python -c "import sys; print('python', sys.version.split()[0], 'venv gate ok')"
# ssl + sqlite3 are the python-build-standalone classics (libssl/libffi not
# self-contained on a new base); the nine are requirements.txt's runtime set.
/opt/venv/bin/python -c "import ssl, sqlite3, numpy, jinja2, markupsafe, regex, yaml, tqdm, PIL, pypdf, psutil; print('basalt venv imports ok')"
/opt/venv/bin/python -c "import sys; assert sys.version_info[:2] >= (3, 10), 'serve/ needs py>=3.10'"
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
