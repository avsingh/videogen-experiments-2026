#!/usr/bin/env bash
# Host the Matrix-Game 4.0 demo for other people with one command from your computer.
# Needs: LAMBDA_API_KEY (and optionally LAMBDA_FS, LAMBDA_SSH_KEY) as for ../inference/lambda.sh; curl, jq, ssh.
#
#   bash host.sh up [--scene ancient-egypt|castle|racing] [--slot 10] [--auto-terminate 30]
#                                   launch (or reuse) the host instance, open the firewall, set up, start;
#                                   prints the link + passcode to share
#   bash host.sh status             instance, link, who's playing / waiting
#   bash host.sh passcode [--new]   show the passcode (or make a new one; takes effect on next `up`)
#   bash host.sh down               terminate the host instance (stops billing)
#
# --auto-terminate N copies your Lambda API key to the instance so it can terminate itself after
# N minutes without visitors. Convenient, but anyone with root on the instance could read the key.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAMBDA="$HERE/../inference/lambda.sh"
API="${LAMBDA_API:-https://cloud.lambdalabs.com/api/v1}"
NAME="${MG4_HOST_NAME:-mg4-host}"
PASSFILE="${MG4_PASSCODE_FILE:-$HOME/.mg4-host-passcode}"
REPO_URL="$(git -C "$HERE" remote get-url origin 2>/dev/null || echo https://github.com/avsingh/videogen-experiments-2026)"
REPO_URL="$(sed -E 's#^(ssh://)?git@github\.com[:/]#https://github.com/#' <<<"$REPO_URL")"   # the instance has no GitHub SSH key
SSH_OPTS=(-o ServerAliveInterval=30 -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new)
: "${LAMBDA_API_KEY:?Set LAMBDA_API_KEY first (see ../inference/LAMBDA.md)}"
command -v jq >/dev/null || { echo "Install jq first (brew install jq)" >&2; exit 1; }

say()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }
api()  { # api METHOD PATH [JSON]
  local out
  out="$(curl -sS -u "$LAMBDA_API_KEY:" -X "$1" "$API$2" -H 'Content-Type: application/json' ${3:+-d "$3"})"
  if jq -e '.error' >/dev/null 2>&1 <<<"$out"; then
    jq -r '"Lambda API error: \(.error.code // "") \(.error.message // .error)"' <<<"$out" >&2; return 1
  fi
  printf '%s' "$out"
}
host_instance() {  # prints "id ip status" of the active/booting host instance, if any
  api GET /instances | jq -r --arg n "$NAME" \
    '[.data[] | select(.name == $n and (.status == "active" or .status == "booting"))][0] // empty | "\(.id) \(.ip // "-") \(.status)"'
}
passcode() {
  if [ ! -s "$PASSFILE" ]; then
    (umask 077; LC_ALL=C tr -dc 'a-z0-9' </dev/urandom | head -c 12 > "$PASSFILE")
  fi
  cat "$PASSFILE"
}

ensure_firewall() {  # open 80/443 (HTTPS), 8190/tcp + 8189/udp (WebRTC media); keep every existing rule
  local rules missing merged
  if ! rules="$(api GET /firewall-rules)"; then
    echo "Could not read firewall rules. In the Lambda dashboard (Firewall), allow from 0.0.0.0/0:" >&2
    echo "  TCP 22, TCP 80, TCP 443, TCP 8190, UDP 8189" >&2
    read -r -p "Press Enter once done (or Ctrl-C to stop)... " _
    return 0
  fi
  missing="$(jq -c '
    def covers($p; $port): .source_network == "0.0.0.0/0" and (.protocol == $p or .protocol == "all")
                           and (.port_range != null) and .port_range[0] <= $port and $port <= .port_range[1];
    [ {protocol:"tcp",port:22}, {protocol:"tcp",port:80}, {protocol:"tcp",port:443},
      {protocol:"tcp",port:8190}, {protocol:"udp",port:8189} ] as $need
    | .data as $have
    | [ $need[] | select(. as $n | [$have[] | covers($n.protocol; $n.port)] | any | not)
        | {protocol, port_range:[.port,.port], source_network:"0.0.0.0/0", description:"mg4 hosted demo"} ]' <<<"$rules")"
  if [ "$missing" = "[]" ]; then echo "Firewall already allows the demo ports."; return 0; fi
  echo "Lambda firewall needs these inbound rules (applies to all your instances in supported regions):"
  jq -r '.[] | "  \(.protocol) \(.port_range[0]) from \(.source_network)"' <<<"$missing"
  read -r -p "Add them? [y/N] " ok; [ "$ok" = y ] || [ "$ok" = Y ] || die "Firewall not changed; the demo can't be reached without it."
  merged="$(jq -c --argjson add "$missing" \
    '{data: ([.data[] | {protocol, source_network, description: (.description // "")} + (if .port_range then {port_range} else {} end)] + $add)}' <<<"$rules")"
  api PUT /firewall-rules "$merged" >/dev/null
  echo "Firewall updated."
}

cmd="${1:-help}"; shift || true
case "$cmd" in
  up)
    SCENE=ancient-egypt; SLOT=10; AUTO=0
    while [ $# -gt 0 ]; do
      case "$1" in
        --scene) SCENE="$2"; shift 2;;
        --slot) SLOT="$2"; shift 2;;
        --auto-terminate) AUTO="$2"; shift 2;;
        *) die "Unknown option $1";;
      esac
    done
    case "$SCENE" in castle|ancient-egypt|racing) ;; *) die "--scene must be castle, ancient-egypt or racing";; esac
    [[ "$SLOT" =~ ^[0-9]+$ ]] && [ "$SLOT" -ge 1 ] || die "--slot must be whole minutes"
    [[ "$AUTO" =~ ^[0-9]+$ ]] || die "--auto-terminate must be whole minutes (0 = off)"

    say "Finding or launching the host instance ($NAME)"
    read -r ID IP STATUS <<<"$(host_instance)" || true
    if [ -z "${ID:-}" ]; then
      out="$(bash "$LAMBDA" launch "" "" "" "${LAMBDA_FS-}" "$NAME")"; echo "$out"
      ID="$(sed -n 's/^Launched \([0-9a-f]*\) .*/\1/p' <<<"$out")"; [ -n "$ID" ] || die "Launch failed"
    else
      echo "Reusing $ID ($STATUS)"
    fi
    bash "$LAMBDA" wait "$ID" | tail -n +2
    read -r ID IP STATUS <<<"$(host_instance)"
    [ -n "${IP:-}" ] && [ "$IP" != "-" ] || die "Instance has no IP"

    say "Checking the Lambda firewall"
    ensure_firewall

    say "Connecting to ubuntu@$IP"
    for _ in $(seq 1 30); do ssh -n "${SSH_OPTS[@]}" -o BatchMode=yes "ubuntu@$IP" true 2>/dev/null && break; sleep 10; done
    ssh "${SSH_OPTS[@]}" "ubuntu@$IP" 'umask 077; mkdir -p ~/.mg4; cat > ~/.mg4/passcode' <<<"$(passcode)"
    if [ "$AUTO" != 0 ]; then
      printf '%s' "$LAMBDA_API_KEY" | ssh "${SSH_OPTS[@]}" "ubuntu@$IP" 'umask 077; cat > ~/.mg4/lambda_api_key'
    fi

    if [ -n "${LAMBDA_FS-}" ]; then BASE="/lambda/nfs/$LAMBDA_FS"; else BASE="/home/ubuntu"; fi
    say "Setting up and starting on the instance (a few minutes; ~30 the very first time)"
    # shellcheck disable=SC2087  # values are validated and expanded locally on purpose; \$ escapes remote ones
    ssh "${SSH_OPTS[@]}" "ubuntu@$IP" bash -s <<EOF
set -euo pipefail
export WORK="$BASE/mg4"
REPO="$BASE/videogen-experiments-2026"
[ -d "\$REPO/.git" ] || git clone -q "$REPO_URL" "\$REPO"
git -C "\$REPO" pull -q --ff-only
cd "\$REPO/matrix-game-4/inference" && SCENE="$SCENE" bash setup.sh > "\$HOME/setup.log" 2>&1 || { tail -30 "\$HOME/setup.log"; exit 1; }
grep -a "WARNING" "\$HOME/setup.log" | sed 's/\x1b\[[0-9;]*m//g' || true
cd ../hosted && PUBLIC_IP="$IP" SCENE="$SCENE" SLOT_MINUTES="$SLOT" IDLE_TERMINATE_MINUTES="$AUTO" LAMBDA_INSTANCE_ID="$ID" bash start.sh
EOF
    URL="https://${IP//./-}.sslip.io"
    cat <<EOF

────────────────────────────────────────────────────────────
  Share this:   $URL
  Passcode:     $(passcode)
────────────────────────────────────────────────────────────
One player at a time, $SLOT-minute turns, others wait in line.
Billing: about \$2/h while the instance runs.$( [ "$AUTO" != 0 ] && echo " It terminates itself after $AUTO idle minutes." )
Stop:    bash host.sh down
EOF
    ;;
  status)
    read -r ID IP STATUS <<<"$(host_instance)" || true
    [ -n "${ID:-}" ] || { echo "No host instance running."; exit 0; }
    URL="https://${IP//./-}.sslip.io"
    echo "Instance $ID ($STATUS)  $URL"
    curl -fsS --max-time 5 "$URL/gw/health" | jq -r '"playing: \(.playing)   waiting: \(.waiting)"' 2>/dev/null || echo "Demo not reachable yet."
    ;;
  passcode)
    if [ "${1:-}" = "--new" ]; then rm -f "$PASSFILE"; echo "New passcode (applies on the next 'up'): $(passcode)"; else passcode; echo; fi
    ;;
  down)
    read -r ID IP STATUS <<<"$(host_instance)" || true
    [ -n "${ID:-}" ] || { echo "No host instance running."; exit 0; }
    bash "$LAMBDA" terminate "$ID"
    ;;
  *)
    awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"
    ;;
esac
