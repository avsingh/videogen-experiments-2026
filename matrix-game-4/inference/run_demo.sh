#!/usr/bin/env bash
# Start the Matrix-Game 4.0 browser demo on a Lambda instance inside tmux.
#   bash run_demo.sh --scene ancient-egypt            # full neural rendering
#   bash run_demo.sh --scene castle --reference-only  # game + streaming only, no model
#   PRESET=quality FPS=20 bash run_demo.sh --scene castle
# Then, on your own computer, open the SSH tunnel from README.md and browse to http://127.0.0.1:8025/
set -euo pipefail
WORK="${WORK:-$HOME/mg4}"
# shellcheck disable=SC1091
source "$WORK/env.sh"

SCENE=ancient-egypt; EXTRA=()
while [ $# -gt 0 ]; do
  case "$1" in
    --scene) SCENE="$2"; shift 2;;
    *) EXTRA+=("$1"); shift;;
  esac
done

# "realtime" is the preset upstream measured on A100 80 GB (TAEHV, 1 step, fused DiT, CUDA graphs).
# On H100/H200/B200 it is the natural starting point but has not been benchmarked upstream.
# "quality" (Wan VAE, 2 steps) is slower; lower FPS with it.
PRESET="${PRESET:-realtime}"
if [ "$SCENE" = racing ]; then
  FPS="${FPS:-24}"; PROMPT_MODE="${PROMPT_MODE:-fixed}"   # set PROMPT_MODE=dynamic for engine captions
else
  FPS="${FPS:-40}"; PROMPT_MODE="${PROMPT_MODE:-fixed}"   # shooters: fixed prompts only; FPS must divide 120
fi

SESSION=mg4
tmux kill-session -t "$SESSION" 2>/dev/null || true
tmux new-session -d -s "$SESSION" -n mediamtx -c "$MG4" "$BIN/mediamtx '${MEDIAMTX_CONFIG:-configs/mediamtx.yml}'; read -r"
# Make EGL offer only NVIDIA devices, so the headless game can't pick Mesa's CPU renderer.
EGL_NVIDIA=/usr/share/glvnd/egl_vendor.d/10_nvidia.json
EGL_ENV=""
if [ -f "$EGL_NVIDIA" ]; then
  EGL_ENV="__EGL_VENDOR_LIBRARY_FILENAMES='$EGL_NVIDIA'"
else
  echo "WARNING: $EGL_NVIDIA missing: no NVIDIA EGL, so the game can only render on the CPU (see README Troubleshooting)." >&2
fi
tmux new-window -t "$SESSION" -n model -c "$MG4" \
  "source '$WORK/env.sh'; $EGL_ENV PYTHONUNBUFFERED=1 CUDA_VISIBLE_DEVICES=\${CUDA_VISIBLE_DEVICES:-0} bash scripts/serve.sh \
     --scene $SCENE --resources '$RESOURCES' --preset $PRESET --prompt-mode $PROMPT_MODE --fps $FPS \
     ${EXTRA[*]:-} 2>&1 | tee '$WORK/serve.log'; read -r"
tmux new-window -t "$SESSION" -n gpu "watch -n1 nvidia-smi"

cat <<EOF
Started tmux session '$SESSION' (windows: mediamtx, model, gpu).
  Attach:   tmux attach -t $SESSION      (Ctrl-b n = next window, Ctrl-b d = detach)
  Logs:     tail -f $WORK/serve.log
  Stop:     tmux kill-session -t $SESSION
Model warm-up (weights + CUDA graph capture) takes a few minutes before the page accepts a session.
EOF
