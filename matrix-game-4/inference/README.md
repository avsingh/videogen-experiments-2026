# Matrix-Game 4.0 inference on Lambda GPUs

A small kit for running [Matrix-Game 4.0](https://github.com/SkyworkAI/Matrix-Game/tree/main/Matrix-Game-4)
on your own Lambda Cloud instance: the playable browser demo and offline rendering.
It wraps the upstream code at a pinned commit and doesn't modify it.

| File | Runs on | Purpose |
| --- | --- | --- |
| `setup.sh` | Lambda instance | Installs packages and Python 3.12, fetches pinned source, downloads and verifies weights, builds the game, installs MediaMTX, runs CPU tests |
| `run_demo.sh` | Lambda instance | Starts MediaMTX and the model server in `tmux` |
| `render.sh` | Lambda instance | Offline render of a low-poly clip or a recorded take |
| `lambda.sh` | Your computer | Launch, list, SSH/tunnel into, and terminate Lambda instances through the Cloud API |

**New to Lambda?** Start with [LAMBDA.md](LAMBDA.md): account, SSH key, persistent filesystem, launching, connecting, terminating, and costs.

## 1. Pick an instance

The model runtime uses one GPU; extra GPUs on the instance sit idle.

| Lambda instance | Use it? | Notes |
| --- | --- | --- |
| **1x A100 40 GB** (`gpu_1x_a100_sxm4`, about $2/h) | **Yes, start here** | Same compute as the 80 GB A100 upstream benchmarked (about 38 FPS with `--preset realtime`). Estimated peak use is 23–30 GB. That's extrapolated from the paper's 18.2 GiB on a 32 GB RTX 5090, not measured on this card. |
| 1x A100 80 GB | Not needed | At Lambda the 80 GB A100 only comes as an 8-GPU machine (about $25/h); the model uses one GPU |
| 1x H100 (PCIe/SXM) | Probably | Same code path, should be at least as fast; not benchmarked upstream |
| 1x B200 | Maybe | Newer architecture; `realtime` should run, but untested |
| A10 (24 GB) | Not recommended | Little memory headroom at start-up (T5 encoder 11 GB plus 10 GB weights) |
| GH200 | No | ARM64; this setup is x86_64 only |

Disk: about **14 GB shared files + 10 GB per scene**, plus room for the Hugging Face cache. Budget 60 GB for one scene.

**Tip: keep downloads between sessions.** Create a Lambda *persistent filesystem* in the same region and attach it when launching. Point `WORK` at it, e.g. `WORK=/lambda/nfs/<fs-name>/mg4`. Later instances then skip the ~25 GB download and rebuild.

## 2. Set up (once per filesystem, about 15–30 min)

```bash
ssh ubuntu@<INSTANCE_IP>
```

Clone this repository on the instance (`git clone https://github.com/avsingh/videogen-experiments-2026`), then:

```bash
cd videogen-experiments-2026/matrix-game-4/inference && SCENE=ancient-egypt bash setup.sh
```

`SCENE` can be `castle`, `ancient-egypt`, `racing` or `all`. Other overrides: `WORK`, `RESOURCES`, `HF_HOME`, `TORCH_INDEX`.

The script stops with a clear message if:
- the NVIDIA driver is older than R580, which the CUDA 13.2 PyTorch build needs (it prints the fix),
- the instance is ARM64,
- disk space is short, or
- PyTorch can't see the GPU.

## 3. Smoke test without the model

This checks the game, headless GPU rendering (EGL), streaming and your tunnel without loading weights:

```bash
bash run_demo.sh --scene ancient-egypt --reference-only
```

The server refuses to start on a software OpenGL renderer (`llvmpipe`). If that happens, headless EGL isn't using the NVIDIA driver; see Troubleshooting.

## 4. Play in your browser

On the instance:

```bash
bash run_demo.sh --scene ancient-egypt
```

On **your own computer**, open the tunnel. Lambda's firewall only needs port 22, and the services bind to localhost on purpose.

```bash
ssh -N -L 8025:127.0.0.1:8025 -L 8890:127.0.0.1:8890 -L 8190:127.0.0.1:8190 ubuntu@<INSTANCE_IP>
```

Open http://127.0.0.1:8025/ in Chrome or Safari and press Play. Click the video to capture the mouse.
- **Shooters:** WASD, mouse, Space, Shift.
- **Racing:** W/S/A/D, Space for the handbrake.

Model warm-up (loading weights, capturing CUDA graphs) takes a few minutes. Watch with `tail -f ~/mg4/serve.log`.

Options:
- `PRESET=quality FPS=20 bash run_demo.sh --scene castle` uses Wan VAE with 2 steps: slower, a different look.
- `PROMPT_MODE=dynamic bash run_demo.sh --scene racing` turns on engine-driven captions (about 25% slower).

The FPS setting is a capture target, not a speed-up. Upstream says to lower it until it's sustainable.

## 5. Offline rendering

The model expects Matrix-Game's own low-poly style: flat colors, black outlines, black sky, checkerboard ground. Arbitrary videos won't render well. Get input by recording the game:

1. On your own Mac or Linux desktop, build and run the game. It needs no GPU or model:

   ```bash
   bash scripts/build_game.sh && bash scripts/play.sh --scene ancient-egypt
   ```

   Press F9 to start and stop a take.
2. Upload the take folder to the instance:

   ```bash
   scp -r <take-dir> ubuntu@<INSTANCE_IP>:~/takes/
   ```

3. Render it on the instance:

   ```bash
   bash render.sh --take ~/takes/take-1 --output ~/out/take-1
   ```

4. Optionally add the HUD and audio back:

   ```bash
   python $MG4/game/tools/finalize-demo.py ~/takes/take-1 --rendered ~/out/take-1/rendered.mp4
   ```

   Run `source ~/mg4/env.sh` first.

A plain low-poly clip works too: `bash render.sh --scene castle --input clip.mp4 --output ~/out/clip`.

## 6. Costs

Lambda bills per minute while the instance exists, **including idle time**. Terminate it when you're done. With a persistent filesystem the next start skips setup: just run `run_demo.sh`.

## Troubleshooting

- **Driver older than R580:** `sudo apt-get update && sudo apt-get full-upgrade -y && sudo reboot`, then re-run `setup.sh` (it skips finished steps). Alternatively set `TORCH_INDEX` to a CUDA 12.x PyTorch index; upstream hasn't validated that combination.
- **"Game is using software OpenGL" / `llvmpipe`:** the headless game can't reach NVIDIA's EGL. Lambda's images ship the compute-only *headless* driver, which has no EGL/OpenGL library. `setup.sh` installs the matching `libnvidia-gl-<branch>-server` package when one exists at the **exact** driver version; `run_demo.sh` then makes EGL use only NVIDIA. When no exact match exists (`apt-cache madison libnvidia-gl-570-server`), either:
  - **Quick test:** `bash run_demo.sh --scene ancient-egypt --allow-software-rendering --fps 24`. The game renders on the CPU; the model still runs on the GPU. Fine for seeing output; upstream says it isn't for measuring FPS.
  - **Proper fix:** upgrade the driver to a version that has a matching `libnvidia-gl` package, then reboot. Dry-run it first with `sudo apt-get install -s ...`; the instance and filesystem survive a reboot.
- **Out of GPU memory:** make sure nothing else is using the GPU (`nvidia-smi`), and run only one model server per GPU.
- **Page loads but no video:** all three ports must be in the tunnel. Only one browser session can be active at a time; stop it before starting another.

## What was verified

These were run in a CPU-only Ubuntu 24.04 container:
- the apt package list,
- both game builds; the shooter tests pass, and the racing tests pass once assets are present (they read the downloaded files),
- the uv Python 3.12 environment,
- the 81 upstream CPU tests,
- the MediaMTX v1.21.4 checksum and config load,
- the script's preflight and error paths.

Not yet run on real Lambda hardware: the Hugging Face download, GPU inference, EGL capture and the end-to-end browser session. The first instance run is that test; send me the output of `setup.sh` and `serve.log` if anything fails.

## Pinned versions

- Matrix-Game source: `51913b2bfa78a6d54de912b8348b1d318f4d36e2` (upstream `main`, 2026-10-29)
- Hugging Face weights: `Skywork/Matrix-Game-4.0` @ `2c53100457da7abcf0e966f75637c644d3423a63` (SHA256-verified by the downloader)
- PyTorch 2.12.0 / torchvision 0.27.0, CUDA 13.2 wheels; Python 3.12 via uv
- MediaMTX v1.21.4 (SHA256 `be0c05d9…a59d2`)

Licenses: Matrix-Game 4.0 code is Apache-2.0; model and asset downloads carry their own license statements (see upstream `THIRD_PARTY_NOTICES.md`).
