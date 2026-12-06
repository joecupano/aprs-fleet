#!/usr/bin/env bash
# SSH to one device through an AWS IoT secure tunnel.
#
#   iotctl tunnel ssh <thing> [--minutes N]
#       Interactive session as iot-admin on the Pi (the only account), using
#       the station's key on your behalf; your account name is recorded. The device host key
#       must match the key pinned at enrollment. The tunnel closes on exit.
#   iotctl tunnel list [<thing>]          open tunnels
#   iotctl tunnel close <tunnel-id>       close a tunnel left open
#
# Requires the aws.greengrass.SecureTunneling component on the device (part of
# every release) and `localproxy` on the management station.
set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(cd "$(dirname "$0")/.." && pwd)/lib/common.sh"
# shellcheck source=../lib/tunnel.sh
source "$FLEET_ROOT/lib/tunnel.sh"
usage() { sed -n '2,13s/^# \{0,1\}//p' "$0"; exit 2; }

case "${1:-}" in
  ssh)
    shift; thing="${1:-}"; shift || usage
    minutes="$TUNNEL_MINUTES"
    while [ $# -gt 0 ]; do
      case "$1" in --minutes) minutes="$2"; shift 2 ;; *) die "unknown option $1" ;; esac
    done
    load_env
    tunnel_open "$thing" "$minutes"
    tunnel_shell ;;
  list)
    load_env
    if [ -n "${2:-}" ]; then need_thing "$2"; set -- --thing-name "$2"; else set --; fi
    aws iotsecuretunneling list-tunnels "$@" \
      --query 'tunnelSummaries[].[tunnelId,status,description,createdAt]' --output table ;;
  close)
    [[ "${2:-}" =~ ^[0-9a-f-]{36}$ ]] || die "usage: close <tunnel-id>"
    load_env
    aws iotsecuretunneling close-tunnel --tunnel-id "$2" --delete ;;
  *) usage ;;
esac
