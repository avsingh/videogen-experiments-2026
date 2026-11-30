#!/usr/bin/env bash
# Start the shareable demo on a Lambda instance that has already run inference/setup.sh.
# Normally launched by host.sh from your computer; can also be run by hand on the instance:
#   PUBLIC_IP=1.2.3.4 SCENE=ancient-egypt bash start.sh
#
# Layout:  browser --HTTPS--> Caddy :443 --> gateway 127.0.0.1:8080 --> demo server 127.0.0.1:8025
#          browser --WebRTC media--> MediaMTX ICE :8189/udp, :8190/tcp (signalling goes through the gateway)
# Needs the passcode in ~/.mg4/passcode (host.sh uploads it).
set -euo pipefail
WORK="${WORK:-$HOME/mg4}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFER="$HERE/../inference"
SCENE="${SCENE:-ancient-egypt}"
PUBLIC_IP="${PUBLIC_IP:?Set PUBLIC_IP to the public IPv4 address of this instance}"
SLOT_MINUTES="${SLOT_MINUTES:-10}"
IDLE_TERMINATE_MINUTES="${IDLE_TERMINATE_MINUTES:-0}"   # >0 also needs LAMBDA_INSTANCE_ID and ~/.mg4/lambda_api_key
LAMBDA_INSTANCE_ID="${LAMBDA_INSTANCE_ID:-}"
CONF="$HOME/.mg4"
CADDY_VERSION="2.11.9"
CADDY_SHA512="0e85544340290a16ce4bfb76fe7d65e9de1bf3a6e67f5ccfff30b30d27ea4c73e078077b7bf3e58ae60b6b12e44327705287059c775bca5782e8ee85ea7edd75"

log()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33mWARNING: %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

[ -f "$WORK/env.sh" ] || die "$WORK/env.sh not found: run inference/setup.sh first (and export WORK if you use a filesystem)."
# shellcheck disable=SC1091
source "$WORK/env.sh"
[[ "$PUBLIC_IP" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "PUBLIC_IP must be an IPv4 address, got '$PUBLIC_IP'"
[ -s "$CONF/passcode" ] || die "No passcode in $CONF/passcode (host.sh uploads one)."
HOSTNAME_PUBLIC="${PUBLIC_IP//./-}.sslip.io"     # free DNS name that resolves to the IP; gets a real HTTPS certificate
ORIGIN="https://$HOSTNAME_PUBLIC"

# ---- Caddy (HTTPS with an automatic Let's Encrypt certificate) ---------------
if ! /usr/local/bin/caddy version 2>/dev/null | grep -q "^v$CADDY_VERSION "; then
  log "Installing Caddy $CADDY_VERSION (checksum-verified)"
  tmp="$(mktemp -d)"; tarball="caddy_${CADDY_VERSION}_linux_amd64.tar.gz"
  curl -fsSL -o "$tmp/$tarball" "https://github.com/caddyserver/caddy/releases/download/v$CADDY_VERSION/$tarball"
  echo "$CADDY_SHA512  $tmp/$tarball" | sha512sum -c --quiet
  tar -xzf "$tmp/$tarball" -C "$tmp" caddy
  sudo install -m 0755 "$tmp/caddy" /usr/local/bin/caddy
  rm -rf "$tmp"
fi
# Bind :80/:443 without running Caddy as root.
sudo setcap cap_net_bind_service=+ep /usr/local/bin/caddy
cat > "$WORK/Caddyfile" <<EOF
{
	admin off
}
$HOSTNAME_PUBLIC {
	header Strict-Transport-Security "max-age=86400"
	reverse_proxy 127.0.0.1:8080
}
EOF

# ---- MediaMTX: same as upstream, but WebRTC media reachable from the internet ----
# Signalling (WHEP) stays on 127.0.0.1:8890 behind the gateway; only the ICE media ports are public.
sed -e 's#^webrtcLocalUDPAddress:.*#webrtcLocalUDPAddress: ":8189"#' \
    -e 's#^webrtcLocalTCPAddress:.*#webrtcLocalTCPAddress: ":8190"#' \
    -e "s#^webrtcAdditionalHosts:.*#webrtcAdditionalHosts: [$PUBLIC_IP]#" \
    "$MG4/configs/mediamtx.yml" > "$WORK/mediamtx-public.yml"
grep -q "webrtcAdditionalHosts: \[$PUBLIC_IP\]" "$WORK/mediamtx-public.yml" || die "Could not adapt the MediaMTX config"

# Host firewall (Lambda's cloud firewall is handled by host.sh; ufw is usually inactive).
if sudo ufw status 2>/dev/null | grep -q "^Status: active"; then
  for rule in 80/tcp 443/tcp 8190/tcp 8189/udp; do sudo ufw allow "$rule" >/dev/null; done
fi

# ---- demo server + MediaMTX (tmux session mg4), then gateway + Caddy -------------
EXTRA=()
if [ ! -f /usr/share/glvnd/egl_vendor.d/10_nvidia.json ]; then
  warn "No NVIDIA EGL on this instance: the game renders on the CPU (slower). See inference/README.md Troubleshooting."
  EXTRA+=(--allow-software-rendering)
  export FPS="${FPS:-24}"
fi
log "Starting the demo server ($SCENE)"
MEDIAMTX_CONFIG="$WORK/mediamtx-public.yml" bash "$INFER/run_demo.sh" --scene "$SCENE" "${EXTRA[@]}" >/dev/null

GATEWAY_ARGS=(--public-origin "$ORIGIN" --passcode-file "$CONF/passcode" --slot-minutes "$SLOT_MINUTES")
if [ "$IDLE_TERMINATE_MINUTES" != 0 ]; then
  [ -n "$LAMBDA_INSTANCE_ID" ] && [ -s "$CONF/lambda_api_key" ] || die "Auto-terminate needs LAMBDA_INSTANCE_ID and $CONF/lambda_api_key"
  GATEWAY_ARGS+=(--idle-terminate-minutes "$IDLE_TERMINATE_MINUTES" --lambda-instance-id "$LAMBDA_INSTANCE_ID"
                 --lambda-key-file "$CONF/lambda_api_key")
fi
tmux new-window -t mg4 -n gateway -c "$HERE" \
  "source '$WORK/env.sh'; PYTHONUNBUFFERED=1 python gateway.py ${GATEWAY_ARGS[*]@Q} 2>&1 | tee '$WORK/gateway.log'; read -r"
tmux new-window -t mg4 -n caddy \
  "caddy run --config '$WORK/Caddyfile' --adapter caddyfile 2>&1 | tee '$WORK/caddy.log'; read -r"

log "Waiting for the model to load and the HTTPS certificate (a few minutes)"
for _ in $(seq 1 90); do
  if curl -fsS --max-time 5 "$ORIGIN/gw/health" >/dev/null 2>&1 && curl -fsS --max-time 5 http://127.0.0.1:8025/api/status >/dev/null 2>&1; then
    printf '\n\033[1;32mReady: %s\033[0m\n' "$ORIGIN"
    echo "Share the link and the passcode. Logs: $WORK/{serve,gateway,caddy}.log   Stop: tmux kill-session -t mg4"
    exit 0
  fi
  sleep 10
done
warn "Not ready after 15 minutes. Check: tail $WORK/serve.log $WORK/gateway.log $WORK/caddy.log"
exit 1
