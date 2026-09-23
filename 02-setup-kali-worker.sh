#!/usr/bin/env bash
#
# 02-setup-kali-worker.sh
# Builds llama.cpp with RPC (+CUDA if available) on the KALI laptop and
# starts ggml-rpc-server so the Windows head node can borrow this machine's
# GPU/RAM.
#
#   bash 02-setup-kali-worker.sh                 # build + run in foreground
#   LLAMA_TAG=b9897 bash 02-setup-kali-worker.sh # pin a specific version
#   bash 02-setup-kali-worker.sh --service       # also install a systemd unit
#   bash 02-setup-kali-worker.sh --localhost     # bind 127.0.0.1 (SSH-tunnel mode)
#
# IMPORTANT: the Windows node MUST run the exact same llama.cpp version.
# The RPC wire format changes between releases.

set -euo pipefail

SRC_DIR="${SRC_DIR:-$HOME/llama.cpp}"
BUILD_DIR="$SRC_DIR/build"
PORT="${PORT:-50052}"
BIND_HOST="0.0.0.0"
INSTALL_SERVICE=0
RUN_AFTER_BUILD=1

for arg in "$@"; do
    case "$arg" in
        --service)   INSTALL_SERVICE=1 ;;
        --localhost) BIND_HOST="127.0.0.1" ;;
        --build-only) RUN_AFTER_BUILD=0 ;;
        -h|--help)   sed -n '2,20p' "$0"; exit 0 ;;
        *) echo "unknown option: $arg" >&2; exit 1 ;;
    esac
done

say()  { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m[!] %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31m[x] %s\033[0m\n' "$*" >&2; exit 1; }

if [ "$(id -u)" -eq 0 ]; then
    warn "Running as root. The systemd unit will be written for root."
fi

# ---------------------------------------------------------------- 1. packages
say "Installing build dependencies"
sudo apt-get update -qq
sudo apt-get install -y --no-install-recommends \
    build-essential cmake git ccache pkg-config \
    libcurl4-openssl-dev python3 python3-venv curl jq

# ---------------------------------------------------------------- 2. detect GPU
CUDA_FLAG="OFF"
if command -v nvidia-smi >/dev/null 2>&1 && nvidia-smi -L >/dev/null 2>&1; then
    say "NVIDIA GPU detected"
    nvidia-smi --query-gpu=name,memory.total,compute_cap --format=csv,noheader
    if command -v nvcc >/dev/null 2>&1; then
        CUDA_FLAG="ON"
        echo "nvcc: $(nvcc --version | grep -o 'release [0-9.]*')"
    else
        warn "nvidia-smi works but nvcc (CUDA toolkit) is missing."
        read -r -p "Install nvidia-cuda-toolkit via apt now? [Y/n] " ans
        if [[ "${ans:-Y}" =~ ^[Yy]?$ ]]; then
            sudo apt-get install -y nvidia-cuda-toolkit
            command -v nvcc >/dev/null 2>&1 && CUDA_FLAG="ON"
        fi
    fi
    [ "$CUDA_FLAG" = "OFF" ] && warn "Building CPU-only. This node will contribute RAM, not VRAM."
else
    warn "No usable NVIDIA GPU on this node. Building CPU-only backend."
    warn "That is still useful: the head node can offload layers into this machine's RAM."
fi

# ---------------------------------------------------------------- 3. get source
if [ -z "${LLAMA_TAG:-}" ]; then
    say "Resolving latest llama.cpp release tag"
    LLAMA_TAG="$(curl -fsSL https://api.github.com/repos/ggml-org/llama.cpp/releases/latest 2>/dev/null \
                 | jq -r .tag_name 2>/dev/null || true)"
    if [ -z "$LLAMA_TAG" ] || [ "$LLAMA_TAG" = "null" ]; then
        warn "Could not resolve the latest release; falling back to master."
        warn "Pin an explicit tag instead:  LLAMA_TAG=bXXXX bash $0"
        LLAMA_TAG="master"
    fi
fi
say "Using llama.cpp version: $LLAMA_TAG"

if [ -d "$SRC_DIR/.git" ]; then
    git -C "$SRC_DIR" fetch --tags --depth 1 origin "$LLAMA_TAG" || git -C "$SRC_DIR" fetch --tags origin
    git -C "$SRC_DIR" checkout -f "$LLAMA_TAG"
else
    git clone --depth 1 --branch "$LLAMA_TAG" https://github.com/ggml-org/llama.cpp "$SRC_DIR" \
        || git clone https://github.com/ggml-org/llama.cpp "$SRC_DIR"
    git -C "$SRC_DIR" checkout -f "$LLAMA_TAG" 2>/dev/null || true
fi

# ------------------------------------------------- 3b. gcc/nvcc compatibility
# nvcc refuses to run with a host GCC newer than it supports. Kali Rolling
# usually ships a GCC well ahead of whatever CUDA is packaged, so pick a
# compatible g++ explicitly instead of letting the build blow up.
CUDA_HOST_CC=""
if [ "$CUDA_FLAG" = "ON" ]; then
    CUDA_VER="$(nvcc --version | sed -n 's/.*release \([0-9]*\)\.\([0-9]*\).*/\1.\2/p' | head -1)"
    CUDA_MAJ="${CUDA_VER%%.*}"
    CUDA_MIN="${CUDA_VER##*.}"

    # max host GCC major supported, per CUDA release notes
    case "$CUDA_MAJ" in
        13) MAX_GCC=14 ;;
        12) if [ "${CUDA_MIN:-0}" -ge 4 ]; then MAX_GCC=13; else MAX_GCC=12; fi ;;
        11) MAX_GCC=11 ;;
        *)  MAX_GCC=13 ;;
    esac

    CUR_GCC="$(gcc -dumpversion 2>/dev/null | cut -d. -f1 || echo 0)"
    say "CUDA $CUDA_VER supports host GCC up to $MAX_GCC; system gcc is $CUR_GCC"

    if [ "${CUR_GCC:-0}" -gt "$MAX_GCC" ]; then
        for v in $(seq "$MAX_GCC" -1 9); do
            if command -v "g++-$v" >/dev/null 2>&1; then
                CUDA_HOST_CC="$(command -v "g++-$v")"; break
            fi
        done
        if [ -z "$CUDA_HOST_CC" ]; then
            warn "Installing g++-$MAX_GCC for nvcc"
            if sudo apt-get install -y "gcc-$MAX_GCC" "g++-$MAX_GCC"; then
                CUDA_HOST_CC="$(command -v "g++-$MAX_GCC" || true)"
            fi
        fi
        if [ -n "$CUDA_HOST_CC" ]; then
            say "Using CUDA host compiler: $CUDA_HOST_CC"
        else
            warn "No compatible g++ found. If the build fails with"
            warn "'unsupported GNU version', install g++-$MAX_GCC and re-run."
        fi
    fi
fi

# ---------------------------------------------------------------- 4. build
say "Configuring (GGML_RPC=ON, GGML_CUDA=$CUDA_FLAG)"
CMAKE_EXTRA=()
[ -n "$CUDA_HOST_CC" ] && CMAKE_EXTRA+=( "-DCMAKE_CUDA_HOST_COMPILER=$CUDA_HOST_CC" )

cmake -S "$SRC_DIR" -B "$BUILD_DIR" \
    -DCMAKE_BUILD_TYPE=Release \
    -DGGML_RPC=ON \
    -DGGML_CUDA="$CUDA_FLAG" \
    -DLLAMA_CURL=ON \
    -DGGML_NATIVE=ON \
    "${CMAKE_EXTRA[@]}"

say "Building with $(nproc) jobs (this takes a while)"
cmake --build "$BUILD_DIR" --config Release -j "$(nproc)"

# binary was renamed from rpc-server -> ggml-rpc-server; handle both
RPC_BIN=""
for cand in "$BUILD_DIR/bin/ggml-rpc-server" "$BUILD_DIR/bin/rpc-server"; do
    [ -x "$cand" ] && RPC_BIN="$cand" && break
done
[ -n "$RPC_BIN" ] || die "RPC server binary not found. Did the build finish? Check $BUILD_DIR/bin"

say "Built: $RPC_BIN"
echo "$LLAMA_TAG" > "$SRC_DIR/.cluster-version"

# ---------------------------------------------------------------- 5. firewall
if [ "$BIND_HOST" != "127.0.0.1" ]; then
    say "Opening TCP/$PORT to the local subnet only"
    if command -v ufw >/dev/null 2>&1 && sudo ufw status 2>/dev/null | grep -q "Status: active"; then
        sudo ufw allow from 192.168.50.0/24 to any port "$PORT" proto tcp
        sudo ufw status numbered | tail -5
    else
        echo "  ufw is not active -- no host firewall to configure."
        echo "  If you enable one later, allow: 192.168.50.0/24 -> tcp/$PORT"
    fi
fi

# ---------------------------------------------------------------- 6. systemd
if [ "$INSTALL_SERVICE" -eq 1 ]; then
    say "Installing systemd unit: ggml-rpc.service"

    # The cache directory must exist BEFORE systemd builds the mount namespace,
    # otherwise the unit dies with 226/NAMESPACE.
    CACHE_DIR="$HOME/.cache/llama.cpp"
    mkdir -p "$CACHE_DIR"

    sudo tee /etc/systemd/system/ggml-rpc.service >/dev/null <<UNIT
[Unit]
Description=llama.cpp ggml-rpc-server (LLM cluster worker)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$(id -un)
Environment=LLAMA_CACHE=$CACHE_DIR
WorkingDirectory=$HOME
ExecStart=$RPC_BIN -H $BIND_HOST -p $PORT -c
Restart=on-failure
RestartSec=5
# Modest hardening. Deliberately NOT using ProtectSystem=strict or
# PrivateDevices -- the first needs every writable path enumerated, the
# second hides /dev/nvidia*, and both break this daemon.
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ProtectKernelTunables=true
ProtectControlGroups=true

[Install]
WantedBy=multi-user.target
UNIT
    sudo systemctl daemon-reload
    sudo systemctl enable --now ggml-rpc.service
    sleep 2
    sudo systemctl --no-pager status ggml-rpc.service || true
    say "Worker running as a service. Logs: journalctl -u ggml-rpc -f"
    RUN_AFTER_BUILD=0
fi

# ---------------------------------------------------------------- 7. run
cat <<INFO

==========================================================
 KALI WORKER READY
==========================================================
 version   : $LLAMA_TAG      <-- use the SAME on Windows
 binary    : $RPC_BIN
 endpoint  : $BIND_HOST:$PORT
 cache     : enabled (\$HOME/.cache/llama.cpp/rpc)

 On the Windows head node, run llama-server with:
     --rpc 192.168.50.2:$PORT

 SECURITY: the RPC protocol has no authentication and is
 explicitly documented as insecure. Only run it on this
 direct laptop-to-laptop link, never on Wi-Fi you share.
==========================================================
INFO

if [ "$RUN_AFTER_BUILD" -eq 1 ]; then
    say "Starting worker in the foreground (Ctrl-C to stop)"
    exec "$RPC_BIN" -H "$BIND_HOST" -p "$PORT" -c
fi
