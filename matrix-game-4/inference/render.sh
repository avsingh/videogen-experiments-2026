#!/usr/bin/env bash
# Offline neural rendering of a low-poly clip or a recorded game take.
#   bash render.sh --scene ancient-egypt --input lowpoly.mp4 --output out/egypt
#   bash render.sh --take ~/takes/take-1 --output out/take-1      # scene read from the take
# Extra flags pass through to `matrix-game render` (e.g. --preset quality, --sink-rope-mode future).
set -euo pipefail
WORK="${WORK:-$HOME/mg4}"
# shellcheck disable=SC1091
source "$WORK/env.sh"
cd "$MG4"
PRESET_ARGS=(--preset "${PRESET:-realtime}")
case " $* " in *" --preset "*) PRESET_ARGS=();; esac
CUDA_VISIBLE_DEVICES="${CUDA_VISIBLE_DEVICES:-0}" \
  matrix-game render --resources "$RESOURCES" "${PRESET_ARGS[@]}" --prompt-mode fixed "$@"
