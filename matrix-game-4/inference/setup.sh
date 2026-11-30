#!/usr/bin/env bash
# Matrix-Game 4.0 inference setup for a Lambda Cloud GPU instance (x86_64 Ubuntu).
# Run on the instance:  SCENE=ancient-egypt bash setup.sh
# Safe to re-run: every step skips work that is already done.
set -euo pipefail

# ---- configuration (override with environment variables) --------------------
SCENE="${SCENE:-ancient-egypt}"            # castle | ancient-egypt | racing | all
WORK="${WORK:-$HOME/mg4}"                  # put this on a Lambda persistent filesystem to keep downloads
RESOURCES="${RESOURCES:-$WORK/resources}"
export HF_HOME="${HF_HOME:-$WORK/hf-cache}"
# Keep uv's Python interpreter under WORK: the venv links to it, and $HOME is erased on terminate.
export UV_PYTHON_INSTALL_DIR="${UV_PYTHON_INSTALL_DIR:-$WORK/uv-python}"
REPO_URL="https://github.com/SkyworkAI/Matrix-Game.git"
MG_COMMIT="${MG_COMMIT:-51913b2bfa78a6d54de912b8348b1d318f4d36e2}"   # upstream main, 2026-10-29
HF_REPO="Skywork/Matrix-Game-4.0"
HF_REVISION="2c53100457da7abcf0e966f75637c644d3423a63"              # pinned in upstream README
TORCH_INDEX="${TORCH_INDEX:-}"            # empty = pick the newest CUDA build of torch 2.12.0 the driver supports
MEDIAMTX_VERSION="v1.21.4"
MEDIAMTX_SHA256="be0c05d9c8af8338116977e7f1c3fcb409fbf882075e5ab075cf8baad76a59d2"
MIN_FREE_GB="${MIN_FREE_GB:-60}"                            # shared ~14 GB + ~10 GB per scene, plus Hub cache copies

SRC="$WORK/Matrix-Game"
MG4="$SRC/Matrix-Game-4"
BIN="$WORK/bin"
log()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33mWARNING: %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

case "$SCENE" in castle|ancient-egypt|racing|all) ;; *) die "SCENE must be castle, ancient-egypt, racing or all";; esac

# ---- 1. preflight -----------------------------------------------------------
log "Preflight checks"
[ "$(uname -m)" = "x86_64" ] || die "This needs an x86_64 instance. GH200 (ARM64) is not supported by this setup."
command -v nvidia-smi >/dev/null || die "nvidia-smi not found; launch a GPU instance with the default Lambda Stack image."
GPU_NAME="$(nvidia-smi --query-gpu=name --format=csv,noheader | head -1)"
GPU_MEM_MB="$(nvidia-smi --query-gpu=memory.total --format=csv,noheader,nounits | head -1)"
DRIVER="$(nvidia-smi --query-gpu=driver_version --format=csv,noheader | head -1)"
echo "GPU: $GPU_NAME (${GPU_MEM_MB} MiB), driver $DRIVER"
# PyTorch wheels bundle the CUDA runtime, so only the driver limits the choice:
# R580+ runs CUDA 13.x (upstream baseline: cu132), R570 runs up to CUDA 12.8, R560 up to 12.6.
DRIVER_MAJOR="${DRIVER%%.*}"
if [ -z "$TORCH_INDEX" ]; then
  if   [ "$DRIVER_MAJOR" -ge 580 ]; then CANDIDATES="cu132 cu130 cu128"
  elif [ "$DRIVER_MAJOR" -ge 570 ]; then CANDIDATES="cu128 cu126"
  elif [ "$DRIVER_MAJOR" -ge 560 ]; then CANDIDATES="cu126"
  else die "Driver $DRIVER is too old for PyTorch 2.12 (needs R560+). Update it: sudo apt-get update && sudo apt-get full-upgrade -y && sudo reboot"
  fi
  for cu in $CANDIDATES; do
    # Fetch the whole page first: piping curl into `grep -q` lets grep exit early, curl then
    # fails with SIGPIPE, and pipefail turns a successful match into a miss.
    index_page="$(curl -fsSL "https://download.pytorch.org/whl/$cu/torch/" 2>/dev/null || true)"
    if grep -Eq "torch-2\.12\.0(\+|%2B)$cu-cp312-cp312-manylinux[^\"#]*x86_64" <<<"$index_page"; then
      TORCH_INDEX="https://download.pytorch.org/whl/$cu"; break
    fi
  done
  [ -n "$TORCH_INDEX" ] || die "No torch 2.12.0 build for driver $DRIVER (tried: $CANDIDATES). Check that download.pytorch.org is reachable; otherwise update the driver (sudo apt-get update && sudo apt-get full-upgrade -y && sudo reboot) or set TORCH_INDEX."
fi
echo "PyTorch build: $TORCH_INDEX"
case "$TORCH_INDEX" in */cu132) ;; *) warn "Using ${TORCH_INDEX##*/} instead of upstream's CUDA 13.2 baseline. Expected to work; upstream says other combinations need throughput checks.";; esac
[ "$GPU_MEM_MB" -ge 40000 ] || warn "Less than 40 GB of GPU memory. Upstream measured A100 80 GB; smaller data-center GPUs are untested."
mkdir -p "$WORK" "$BIN"
FREE_GB=$(( $(df --output=avail -k "$WORK" | tail -1) / 1024 / 1024 ))
[ "$FREE_GB" -ge "$MIN_FREE_GB" ] || die "Only ${FREE_GB} GB free under $WORK; need about ${MIN_FREE_GB} GB per scene."

# ---- 2. system packages -----------------------------------------------------
log "Installing system packages (game build, headless EGL, GStreamer media sidecar)"
sudo DEBIAN_FRONTEND=noninteractive apt-get update -qq
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
  build-essential cmake pkg-config git curl tmux \
  libsdl2-dev libglew-dev libgl-dev libegl-dev zlib1g-dev \
  libavcodec-dev libavformat-dev libavutil-dev libswscale-dev ffmpeg \
  python3-gi python3-numpy gir1.2-gstreamer-1.0 gir1.2-gst-plugins-base-1.0 \
  gstreamer1.0-tools gstreamer1.0-plugins-base gstreamer1.0-plugins-good \
  gstreamer1.0-plugins-bad gstreamer1.0-plugins-ugly gstreamer1.0-rtsp
for el in appsrc videoconvert x264enc h264parse rtspclientsink; do
  gst-inspect-1.0 "$el" >/dev/null 2>&1 || die "GStreamer element '$el' is missing."
done

# The game renders headless through EGL and needs NVIDIA's EGL/OpenGL library. Lambda's images ship
# the compute-only "headless" driver, which lacks it; the game then falls back to Mesa's CPU renderer.
# Install the matching user-space package (exact driver version, no kernel change, no reboot).
install_nvidia_egl() {   # returns non-zero, with a reason, when it can't safely install
  local p versions plan DRIVER_PKG_VERSION="" GL_PKG=""
  for p in "nvidia-utils-${DRIVER_MAJOR}-server" "nvidia-utils-${DRIVER_MAJOR}"; do
    DRIVER_PKG_VERSION="$(dpkg-query -W -f='${Version}' "$p" 2>/dev/null || true)"
    [ -n "$DRIVER_PKG_VERSION" ] && break
  done
  [ -n "$DRIVER_PKG_VERSION" ] || { warn "Cannot tell which NVIDIA driver package is installed."; return 1; }
  for p in "libnvidia-gl-${DRIVER_MAJOR}-server" "libnvidia-gl-${DRIVER_MAJOR}"; do
    # Capture before grepping: `cmd | grep -q` under pipefail misreads early matches (SIGPIPE).
    versions="$(apt-cache madison "$p" 2>/dev/null | awk -F'|' '{gsub(/ /,"",$2); print $2}' || true)"
    if grep -qxF "$DRIVER_PKG_VERSION" <<<"$versions"; then GL_PKG="$p"; break; fi
  done
  [ -n "$GL_PKG" ] || { warn "No libnvidia-gl-${DRIVER_MAJOR}(-server) at the driver's exact version $DRIVER_PKG_VERSION (a different version would mismatch the driver)."; return 1; }
  # Refuse anything that would remove packages (for example the running driver).
  plan="$(sudo apt-get install -s --no-install-recommends "$GL_PKG=$DRIVER_PKG_VERSION")" || { warn "apt cannot plan installing $GL_PKG=$DRIVER_PKG_VERSION."; return 1; }
  if grep -q '^Remv' <<<"$plan"; then warn "Installing $GL_PKG=$DRIVER_PKG_VERSION would remove packages; not doing that automatically."; return 1; fi
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends "$GL_PKG=$DRIVER_PKG_VERSION"
}
if ! ls /usr/lib/x86_64-linux-gnu/libEGL_nvidia.so.* >/dev/null 2>&1; then
  log "Installing NVIDIA EGL/OpenGL libraries for driver $DRIVER"
  install_nvidia_egl || true
fi
if [ ! -f /usr/share/glvnd/egl_vendor.d/10_nvidia.json ]; then
  warn "No NVIDIA EGL: the headless game would render on the CPU, and the demo server refuses that by default.
  Setup continues (the model and offline rendering don't need it). For the browser demo, see README Troubleshooting:
  'Game is using software OpenGL'."
fi

# ---- 3. source at a pinned commit -------------------------------------------
log "Fetching Matrix-Game source at $MG_COMMIT"
if [ ! -d "$SRC/.git" ]; then
  git init -q "$SRC"
  git -C "$SRC" remote add origin "$REPO_URL"
fi
if [ "$(git -C "$SRC" rev-parse HEAD 2>/dev/null || true)" != "$MG_COMMIT" ]; then
  git -C "$SRC" fetch -q --depth 1 origin "$MG_COMMIT"
  git -C "$SRC" checkout -q --detach FETCH_HEAD
fi

# ---- 4. Python 3.12 environment ---------------------------------------------
log "Creating the Python 3.12 environment with uv"
if ! command -v uv >/dev/null; then
  curl -LsSf https://astral.sh/uv/install.sh | sh
  export PATH="$HOME/.local/bin:$PATH"
fi
cd "$MG4"
if ! .venv/bin/python -c '' 2>/dev/null; then   # missing, or broken interpreter link
  rm -rf .venv
  uv venv -q --python 3.12 .venv
fi
# shellcheck disable=SC1091
source .venv/bin/activate
uv pip install -q torch==2.12.0 torchvision==0.27.0 --index-url "$TORCH_INDEX"
uv pip install -q -e '.[inference,server,download,test]'
python - <<'PY'
import torch, sys
if not torch.cuda.is_available():
    sys.exit("ERROR: PyTorch cannot see the GPU (driver/CUDA mismatch?)")
p = torch.cuda.get_device_properties(0)
print(f"torch {torch.__version__} (CUDA {torch.version.cuda}) on {p.name}, sm_{p.major}{p.minor}, {p.total_memory/2**30:.0f} GiB")
PY

# ---- 5. resources (game assets + model weights, SHA256-verified) ------------
log "Downloading game assets and model weights for '$SCENE' into $RESOURCES"
for manifest in game-assets models; do
  matrix-game download --manifest "releases/$manifest.json" \
    --repo-id "$HF_REPO" --repo-type model --revision "$HF_REVISION" \
    --scene "$SCENE" --resources "$RESOURCES"
  matrix-game verify --manifest "releases/$manifest.json" --scene "$SCENE" --resources "$RESOURCES"
done

# ---- 6. native games (after assets: the racing tests read them) -------------
JOBS="$(nproc)"
if [ "$SCENE" != "racing" ]; then
  log "Building the shooter game"
  BUILD_JOBS="$JOBS" bash scripts/build_game.sh
fi
if [ "$SCENE" = "racing" ] || [ "$SCENE" = "all" ]; then
  log "Building the racing game"
  BUILD_JOBS="$JOBS" bash scripts/build_racing.sh -DRACING_ASSET_ROOT="$RESOURCES/racing"
fi

# ---- 7. MediaMTX (WebRTC relay for the browser demo) ------------------------
if [ ! -x "$BIN/mediamtx" ]; then
  log "Installing MediaMTX $MEDIAMTX_VERSION (checksum-verified)"
  tmp="$(mktemp -d)"
  tarball="mediamtx_${MEDIAMTX_VERSION}_linux_amd64.tar.gz"
  curl -fsSL -o "$tmp/$tarball" "https://github.com/bluenviron/mediamtx/releases/download/$MEDIAMTX_VERSION/$tarball"
  echo "$MEDIAMTX_SHA256  $tmp/$tarball" | sha256sum -c --quiet
  tar -xzf "$tmp/$tarball" -C "$BIN" mediamtx
  rm -rf "$tmp"
fi

# ---- 8. CPU test suite ------------------------------------------------------
log "Running the upstream CPU tests"
python -m pytest -q tests

cat > "$WORK/env.sh" <<EOF
# Source this before using the scripts in this kit.
export WORK="$WORK" RESOURCES="$RESOURCES" HF_HOME="$HF_HOME" MG4="$MG4" BIN="$BIN" UV_PYTHON_INSTALL_DIR="$UV_PYTHON_INSTALL_DIR"
source "$MG4/.venv/bin/activate"
EOF
log "Done. Next: bash run_demo.sh --scene $([ "$SCENE" = all ] && echo ancient-egypt || echo "$SCENE")"
