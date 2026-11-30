# Shareable Matrix-Game 4.0 demo

Let other people play the demo from a link: no SSH, keys or Lambda account on their side.
They open `https://<ip>.sslip.io`, enter a passcode, wait in line, and play for a fixed turn.

```
visitor ──HTTPS──► Caddy :443 ──► gateway 127.0.0.1:8080 ──► demo server 127.0.0.1:8025 (game + model)
        ◄─WebRTC video── MediaMTX :8189/udp, :8190/tcp   (video signalling also goes through the gateway)
```

| File | Runs on | What it does |
| --- | --- | --- |
| `host.sh` | Your computer | `up` / `status` / `passcode` / `down`: one command to launch, configure and share |
| `start.sh` | Instance | Installs Caddy (HTTPS), writes a public MediaMTX config, starts everything in `tmux` |
| `gateway.py` | Instance | Passcode login, queue, turn timer, and the only path to the demo server |

## Host it (from your computer)

Same prerequisites as [`../inference/LAMBDA.md`](../inference/LAMBDA.md): `LAMBDA_API_KEY`, `LAMBDA_SSH_KEY`, optionally `LAMBDA_FS`; plus `jq`.

```bash
cd matrix-game-4/hosted
```

```bash
bash host.sh up --auto-terminate 30
```

It does everything:
1. Launches an A100 named `mg4-host`, or reuses one that's already running.
2. Checks Lambda's firewall and offers to add the ports the demo needs. It asks before changing anything; that firewall applies to all your instances.
3. Uploads the passcode, runs `setup.sh` (quick when your filesystem already has the downloads), and starts the demo.
4. Prints the link and passcode to share.

Options:
- `--scene castle|ancient-egypt|racing`
- `--slot 10`: turn length in minutes.
- `--auto-terminate 30`: the instance terminates itself after 30 minutes with nobody playing or waiting, so a forgotten demo can't run up a bill. This copies your Lambda API key to the instance; see Security.

```bash
bash host.sh status
```

```bash
bash host.sh down
```

`status` shows the link and who's playing or waiting. `down` terminates the instance, which stops billing.

The passcode is kept in `~/.mg4-host-passcode` and stays the same across launches. `bash host.sh passcode --new` makes a new one, which takes effect on the next `up`.

**Already have an instance running** (e.g. from `lambda.sh launch`)? `host.sh` only reuses instances named `mg4-host`. Point it at yours with `MG4_HOST_NAME=<instance name>` (see `bash ../inference/lambda.sh list`).

## What visitors see

1. A passcode page. After 10 wrong tries an IP is blocked for 15 minutes.
2. A waiting page with their place in line. It moves them into the game automatically when their turn starts.
3. The normal demo page with a small bar showing the time left and a **Finish turn** button. When the time is up, the session ends and they can rejoin the line.

One GPU serves one player at a time. Leaving a page (or closing the tab) gives the turn to the next person after about 20 seconds.

## Ports and costs

| Port | Why |
| --- | --- |
| TCP 80, 443 | HTTPS (Caddy gets a free Let's Encrypt certificate for `<ip>.sslip.io`) |
| UDP 8189, TCP 8190 | WebRTC video. UDP is preferred; TCP is the fallback for strict networks |
| TCP 22 | SSH (kept as is) |

Billing is per minute while the instance runs (about $2/h for `gpu_1x_a100_sxm4`), whether or not anyone is playing.

## Security

The upstream demo is written for one trusted user (see its `SECURITY.md`). This layer adds HTTPS, a login, one player at a time, time limits, CSRF/origin checks, and a strict allowlist of the upstream URLs a player can reach. It has not had an independent security review. Keep the audience to people you'd give the passcode to, and don't post the link publicly.

- **Passcode:** shared by everyone. Rotate it with `host.sh passcode --new` + `up` if it leaks.
- **Who reaches the demo server:** only the active player, and only through the gateway. Its own ports stay on localhost.
- **`--auto-terminate`:** stores your Lambda API key at `~/.mg4/lambda_api_key` on the instance (mode 600, local disk, erased on terminate). Anyone who gained shell access to the instance could use that key on your whole Lambda account. Leave it off if that matters more than the cost protection.

## Status

Tested here against stand-ins for the demo server, MediaMTX and the Lambda API:
- 33 gateway checks: login, queue, turn expiry, dropping silent players, WebSocket and video-signalling proxying, cross-site and forged-cookie rejection, rate limiting.
- HTTPS through Caddy (with a local certificate).
- `host.sh` launch, reuse, firewall merge and teardown.

**Not yet run on a real Lambda instance.** Things the first real run will tell us:
- Let's Encrypt issuance for `sslip.io`.
- Lambda's firewall API accepting the rule update.
- WebRTC video reaching browsers through the public ports.
- How it performs with the CPU-rendered game until the NVIDIA EGL driver issue is fixed.
