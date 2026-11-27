# videogen-experiments-2026

Experiments with open-source interactive video / world models on rented Lambda GPUs.

| Directory | Status | What it is |
| --- | --- | --- |
| [`matrix-game-4/inference`](matrix-game-4/inference) | Ready for first GPU run | Run [Matrix-Game 4.0](https://github.com/SkyworkAI/Matrix-Game/tree/main/Matrix-Game-4) (browser demo + offline rendering) on a Lambda instance |
| `matrix-game-4/finetune` | Planned | Lightweight per-game fine-tuning (prompt/sink customization, then LoRA on paired low-poly / high-fidelity frames) |

Upstream code, weights and game assets are downloaded at pinned revisions by the scripts and are not stored here.
