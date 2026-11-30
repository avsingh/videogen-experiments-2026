# Operating a Lambda GPU: a walkthrough

How to rent a Lambda Cloud GPU, run Matrix-Game 4.0 on it, and shut it down without paying for idle time.
Commands marked **(laptop)** run on your computer; **(instance)** run on the GPU machine over SSH.

## The rules that cost money

1. **Billing is per minute, from boot until you terminate.** An idle instance costs the same as a busy one.
2. **Terminate erases the instance's disk.** Only data on an attached *persistent filesystem* (`/lambda/nfs/<name>`) survives.
3. **A filesystem can only be attached at launch,** and it must be in the same region as the instance.
4. **A filesystem is billed for as long as it exists,** even when no instance is attached.

Rough on-demand prices for one GPU in late 2026 (they changed several times this year; `lambda.sh types` shows live prices):
One A100 40 GB (`gpu_1x_a100_sxm4`) about $2/h, H100 about $4–5/h, B200 about $7/h. A two-hour session on the A100 costs about $4.

## One-time setup (≈10 minutes)

### 1. Account and API key
1. Sign up at Lambda Cloud and add a payment method.
2. Create an **API key** in the dashboard and copy it; it's shown once.
3. Store it in your shell (laptop):

   ```bash
   export LAMBDA_API_KEY=<your key>
   ```

   Put that line in a file only you can read (e.g. `~/.lambda_env`, `chmod 600`) and `source` it. Don't commit it.

### 2. SSH key
Lambda logs you in as `ubuntu` using an SSH key you register. If you don't already have a key (laptop):

```bash
ssh-keygen -t ed25519 -f ~/.ssh/id_ed25519
```

Register it, either in the dashboard's SSH keys page or with the helper (laptop, from this folder):

```bash
bash lambda.sh add-key laptop ~/.ssh/id_ed25519.pub
```

### 3. Persistent filesystem (recommended)
Without one, every new instance re-downloads about 25 GB and rebuilds everything (15–30 min of paid time).
1. Run `bash lambda.sh types` and note a region that has capacity for `gpu_1x_a100_sxm4` and is close to you (`us-east-1` if unsure).
2. In the dashboard, create a filesystem in **that region**, for example named `mg4fs`, then `export LAMBDA_FS=mg4fs` next to your API key.
3. Check it exists:

   ```bash
   bash lambda.sh filesystems
   ```

Regions only matter because of the filesystem: an instance can use it only if it launches in the same region. If that region later has no A100s free, you'll either wait or create another filesystem elsewhere.

## Every session

### 1. Launch (laptop)

```bash
bash lambda.sh launch
```

With no arguments it launches a **1x A100 40 GB** (`gpu_1x_a100_sxm4`; `bash lambda.sh types` shows each type's GPU memory) and uses your only registered SSH key. It picks the region automatically:
- **With a filesystem** (`bash lambda.sh launch gpu_1x_a100_sxm4 auto "" mg4fs`, or `export LAMBDA_FS=mg4fs` once), it uses the filesystem's region, since the two must match.
- **Without one**, it uses the first region with capacity from `LAMBDA_REGIONS`. The default order is `us-east-1` (Virginia), `us-east-2`, `us-midwest-1`, the Texas regions, then the western ones. Put the regions nearest you first for a more responsive browser demo, e.g. `export LAMBDA_REGIONS="us-west-1 us-west-2 us-west-3"` on the West Coast.

Override anything positionally: `bash lambda.sh launch <type> <region|auto> <key> <filesystem|none> [name]`. `bash lambda.sh types` shows what has capacity right now.

Then wait for it to come up:

```bash
bash lambda.sh wait <instance-id>
```

`wait` checks every 10 s until the instance is `active` (usually a few minutes), then prints its IP.
You can also do all of this from the dashboard's Launch button.

> "No capacity" is common for popular GPUs. The script tells you where the GPU *is* available. Retry later, try another type such as `gpu_1x_h100_sxm5`, or launch without your filesystem (`none`).

**Choosing your filesystem's region:** create it where A100s usually have capacity *and* that's near you. `us-east-1` is a reasonable default if you're in the eastern or central US; on the West Coast, prefer a `us-west-*` region that `lambda.sh types` shows with capacity.

### 2. Connect (laptop)

```bash
bash lambda.sh ssh <instance-id>
```

Or connect directly with `ssh ubuntu@<ip>`. The VS Code / Cursor "Remote-SSH" extension also works with `ubuntu@<ip>` if you prefer an editor.

### 3. Run setup (instance)

```bash
export WORK=/lambda/nfs/mg4fs/mg4
```

Run that `export` line in **every** new instance shell, because `~/.bashrc` is erased on terminate.

**First time on this filesystem:** clone the repo onto the filesystem and run setup (15–30 min):

```bash
git clone https://github.com/avsingh/videogen-experiments-2026 /lambda/nfs/mg4fs/videogen-experiments-2026
```

```bash
cd /lambda/nfs/mg4fs/videogen-experiments-2026/matrix-game-4/inference && git pull && SCENE=ancient-egypt bash setup.sh
```

**Every later instance:** run the same `cd ... && git pull && ... setup.sh` line again. It's much faster the second time (a few minutes), mostly reinstalling system packages (which live on the erased local disk) and re-checking the weights' checksums. Downloads, the Python environment and the game build are reused from the filesystem.

### 4. Run the demo (instance)

```bash
bash run_demo.sh --scene ancient-egypt --reference-only
```

That checks the game and streaming without loading the model. Then the real thing:

```bash
bash run_demo.sh --scene ancient-egypt
```

Everything runs inside `tmux`, so it keeps going if your SSH connection drops:
- `tmux attach -t mg4` to look at it,
- `Ctrl-b n` for the next window (mediamtx / model / GPU monitor),
- `Ctrl-b d` to detach,
- `tmux kill-session -t mg4` to stop it.

### 5. Open the browser view (laptop, second terminal)

```bash
bash lambda.sh ssh <instance-id> --tunnel
```

Browse to http://127.0.0.1:8025/, press Play, and click the video to capture the mouse.
The tunnel carries everything over SSH (port 22), so no firewall changes are needed.

### 6. Move files (laptop)

```bash
rsync -avP <take-dir> ubuntu@<ip>:~/takes/
```

```bash
rsync -avP ubuntu@<ip>:/lambda/nfs/mg4fs/out/ ./out/
```

The first uploads a recording; the second downloads rendered videos. Write outputs you want to keep to the filesystem, or copy them off before terminating.

### 7. Terminate (laptop) — don't skip this

```bash
bash lambda.sh list
```

```bash
bash lambda.sh terminate <instance-id>
```

`list` shows what's running and what it costs per hour. `terminate` asks you to type `yes` and prints what will be erased. Billing stops at termination. Run `lambda.sh list` once more to confirm nothing is left running.

## Monitoring on the instance

| Command | Shows |
| --- | --- |
| `nvidia-smi` (or the `gpu` tmux window) | GPU use, memory, which process holds it |
| `tail -f $WORK/serve.log` | Model server progress: warm-up, sessions, errors |
| `df -h ~ /lambda/nfs/mg4fs` | Free disk on the local disk and the filesystem |
| `htop` | CPU and RAM (the game and video encoder run on CPU) |

## Troubleshooting

- **`Permission denied (publickey)`:** the instance was launched with a different SSH key. Pass `-i ~/.ssh/<key>` to ssh, or relaunch with the right key name.
- **Filesystem missing at `/lambda/nfs/...`:** it wasn't selected at launch, or it's in another region. Terminate and relaunch with it.
- **Tunnel says `Address already in use`:** an old tunnel is still running on your laptop. Close it, or find it with `lsof -i :8025`.
- **Setup or demo errors:** see the Troubleshooting section in [README.md](README.md), and send me the `setup.sh` output plus `$WORK/serve.log`.

## About `lambda.sh`

It's a thin wrapper over Lambda's public Cloud API (`/instance-types`, `/instances`, `/instance-operations/launch|terminate`, `/ssh-keys`, `/file-systems`). It needs `curl` and `jq`, and authenticates with your API key as the HTTP basic-auth user.
- It was tested against a local mock of the API, not the live service. If Lambda's responses differ, the first real `bash lambda.sh types` will show it.
- The base URL defaults to `https://cloud.lambdalabs.com/api/v1`. Override it with `LAMBDA_API=...` if Lambda moves it.
