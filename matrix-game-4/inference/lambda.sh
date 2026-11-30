#!/usr/bin/env bash
# Operate Lambda Cloud instances from your own computer (macOS/Linux; needs curl + jq).
#
#   export LAMBDA_API_KEY=...        # from the Lambda Cloud dashboard (API keys page)
#   bash lambda.sh types              # GPU types, description (GPU memory), prices, regions with capacity
#   bash lambda.sh keys               # SSH keys registered with Lambda
#   bash lambda.sh add-key mykey ~/.ssh/id_ed25519.pub
#   bash lambda.sh filesystems        # persistent filesystems
#   bash lambda.sh launch [type] [region|auto] [ssh-key] [filesystem|none] [name]
#                                     # defaults: gpu_1x_a100_sxm4, auto, your only key, $LAMBDA_FS
#                                     # auto = the filesystem's region, else first in LAMBDA_REGIONS with capacity
#   bash lambda.sh list               # your instances: id, status, IP, cost/hour
#   bash lambda.sh wait <id>          # poll until active, then print ssh + tunnel commands
#   bash lambda.sh ssh <id> [--tunnel]
#   bash lambda.sh terminate <id>     # stops billing; local disk is erased
set -euo pipefail
API="${LAMBDA_API:-https://cloud.lambdalabs.com/api/v1}"
# Order tried by `launch` when the region is "auto" (and no filesystem pins it). Put the regions
# closest to you first: lower latency for the browser demo. Any other region with capacity comes after.
PREFERRED_REGIONS="${LAMBDA_REGIONS:-us-east-1 us-east-2 us-midwest-1 us-south-1 us-south-2 us-south-3 us-west-3 us-west-2 us-west-1}"
: "${LAMBDA_API_KEY:?Set LAMBDA_API_KEY (create one in the Lambda Cloud dashboard)}"
command -v jq >/dev/null || { echo "Install jq first (brew install jq / sudo apt install jq)" >&2; exit 1; }

call() {  # call METHOD PATH [JSON]
  local out
  out="$(curl -sS -u "$LAMBDA_API_KEY:" -X "$1" "$API$2" -H 'Content-Type: application/json' ${3:+-d "$3"})"
  if jq -e '.error' >/dev/null 2>&1 <<<"$out"; then
    jq -r '"Lambda API error: \(.error.code // "") \(.error.message // .error)\n\(.error.suggestion // "")"' <<<"$out" >&2
    exit 1
  fi
  printf '%s' "$out"
}
table() { if command -v column >/dev/null; then column -t -s $'\t'; else cat; fi; }
ip_of() { call GET "/instances/$1" | jq -r '.data.ip // empty'; }

cmd="${1:-help}"; shift || true
case "$cmd" in
  types)
    call GET /instance-types | jq -r '
      .data | to_entries | sort_by(.value.instance_type.price_cents_per_hour)[]
      | [.key, (.value.instance_type.description // ""), "$" + ((.value.instance_type.price_cents_per_hour/100)|tostring) + "/h",
         ((.value.regions_with_capacity_available | map(.name) | join(",")) | if . == "" then "-- no capacity --" else . end)]
      | @tsv' | table
    ;;
  keys)
    call GET /ssh-keys | jq -r '.data[] | .name'
    ;;
  add-key)
    name="${1:?name}"; file="${2:?path to .pub file}"
    [ -s "$file" ] || { echo "Public key file not found or empty: $file" >&2; exit 1; }
    call POST /ssh-keys "$(jq -n --arg n "$name" --arg k "$(cat "$file")" '{name:$n, public_key:$k}')" | jq -r '"added key: \(.data.name)"'
    ;;
  filesystems)
    call GET /file-systems | jq -r '.data[] | [.name, .region.name, .mount_point, (if .is_in_use then "in use" else "free" end)] | @tsv' | table
    ;;
  launch)
    type="${1:-${LAMBDA_TYPE:-gpu_1x_a100_sxm4}}"; region="${2:-${LAMBDA_REGION:-auto}}"
    key="${3:-${LAMBDA_SSH_KEY:-}}"; fs="${4-${LAMBDA_FS:-}}"; name="${5:-mg4-$(date +%m%d-%H%M)}"
    [ "$fs" = none ] && fs=""
    if [ -z "$key" ]; then   # use the only registered key, if there is exactly one
      keys="$(call GET /ssh-keys | jq -r '.data[].name')"
      [ "$(grep -c . <<<"$keys")" = 1 ] || { echo "Pass an SSH key name (or set LAMBDA_SSH_KEY). Registered: $(echo "$keys" | xargs)" >&2; exit 1; }
      key="$keys"
    fi
    avail="$(call GET /instance-types | jq -r --arg t "$type" \
      'if .data[$t] then .data[$t].regions_with_capacity_available[].name else error("unknown type") end' 2>/dev/null)" \
      || { echo "Unknown instance type '$type'; see: bash $0 types" >&2; exit 1; }
    if [ -n "$fs" ]; then    # a filesystem pins the region
      fs_region="$(call GET /file-systems | jq -r --arg f "$fs" '.data[] | select(.name==$f) | .region.name')"
      [ -n "$fs_region" ] || { echo "No filesystem named '$fs'; see: bash $0 filesystems (or pass 'none')" >&2; exit 1; }
      if [ "$region" != auto ] && [ "$region" != "$fs_region" ]; then
        echo "Filesystem '$fs' is in $fs_region, not $region. Filesystems only attach in their own region." >&2; exit 1
      fi
      region="$fs_region"
    elif [ "$region" = auto ]; then
      region=""
      for r in $PREFERRED_REGIONS $avail; do grep -qx "$r" <<<"$avail" && { region="$r"; break; }; done
    fi
    if [ -z "$region" ] || ! grep -qx "$region" <<<"$avail"; then
      echo "No $type capacity in ${region:-any region} right now. Available in: $(echo "$avail" | xargs | grep . || echo nowhere)" >&2
      [ -n "$fs" ] && echo "Options: retry later, pick another GPU type, or launch without the filesystem ('none')." >&2
      exit 1
    fi
    body="$(jq -n --arg t "$type" --arg r "$region" --arg k "$key" --arg f "$fs" --arg n "$name" \
      '{instance_type_name:$t, region_name:$r, ssh_key_names:[$k], file_system_names:(if $f=="" then [] else [$f] end), quantity:1, name:$n}')"
    id="$(call POST /instance-operations/launch "$body" | jq -r '.data.instance_ids[0]')"
    echo "Launched $id ($type in $region). Billing starts once it passes health checks."
    echo "Next: bash $0 wait $id"
    ;;
  list)
    call GET /instances | jq -r '
      .data[] | [.id, .name, .status, (.ip // "-"), .instance_type.name, .region.name,
                 "$" + ((.instance_type.price_cents_per_hour/100)|tostring) + "/h"] | @tsv' | table
    ;;
  wait)
    id="${1:?instance id}"
    while :; do
      st="$(call GET "/instances/$id" | jq -r '.data.status')"
      printf '\r%s  status: %-12s' "$(date +%T)" "$st"
      [ "$st" = active ] && break
      case "$st" in terminated|terminating|unhealthy) echo; echo "Instance is $st." >&2; exit 1;; esac
      sleep "${LAMBDA_POLL_SECONDS:-10}"
    done
    ip="$(ip_of "$id")"
    echo; echo "Ready: $ip"
    echo "  ssh ubuntu@$ip"
    echo "  tunnel for the browser demo: bash $0 ssh $id --tunnel"
    ;;
  ssh)
    id="${1:?instance id}"; ip="$(ip_of "$id")"; [ -n "$ip" ] || { echo "No IP yet; run: bash $0 wait $id" >&2; exit 1; }
    if [ "${2:-}" = "--tunnel" ]; then
      echo "Tunnel open: browse to http://127.0.0.1:8025/  (Ctrl-C to close)"
      exec ssh -N -o ServerAliveInterval=30 -L 8025:127.0.0.1:8025 -L 8890:127.0.0.1:8890 -L 8190:127.0.0.1:8190 "ubuntu@$ip"
    fi
    exec ssh -o ServerAliveInterval=30 "ubuntu@$ip"
    ;;
  terminate)
    id="${1:?instance id}"
    call GET "/instances/$id" | jq -r '.data | "About to TERMINATE \(.id) \(.name) (\(.instance_type.name), \(.ip // "no ip")). Local disk will be erased; only /lambda/nfs/<filesystem> survives."'
    read -r -p "Type 'yes' to confirm: " ok; [ "$ok" = yes ] || { echo "Cancelled."; exit 1; }
    call POST /instance-operations/terminate "$(jq -n --arg i "$id" '{instance_ids:[$i]}')" \
      | jq -r '.data.terminated_instances[] | "terminated \(.id)"'
    ;;
  *)
    awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"
    ;;
esac
