#!/usr/bin/env bash
# Ring membership of an enrolled device (run through: iotctl rings ...).
# Every device is in exactly one base ring and exactly one service ring: a
# device runs one service.
#
#   show <thing>                                     its base ring and its service ring
#   add <thing> <ring> [--approve-production] [--switch-service] [--confirm <thing>:<action>:<ring>]
#       Base ring: moves between Base-Canary and Base-Prod (action "add").
#       Service ring of the same service: moves canary <-> production (action "add").
#       Service ring of another service: the device stops running its current
#       service and runs the new one; needs --switch-service (action "switch").
#       Any production ring needs --approve-production.
#
# There is no "remove": a device always needs its base ring (secure tunnel,
# host updates) and its one service. Retire the device instead.
# Membership only: the device's identity (certificate, host key) never changes
# here. Greengrass applies the change on the device's next deployment check.
set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(cd "$(dirname "$0")/.." && pwd)/lib/common.sh"
# shellcheck source=../lib/iot.sh
source "$FLEET_ROOT/lib/iot.sh"
usage() { sed -n '2,17s/^# \{0,1\}//p' "$0"; exit 2; }

record() {   # record <thing> <action> <ring> [<replaced ring>]
  local d; d="$(state_dir enrollments)/$1"; mkdir -p "$d"
  printf '%s\t%s\t%s\t%s\t%s\n' "$(now_iso)" "$2" "$3" "${4:--}" "$FLEET_ACTOR" >> "$d/rings.tsv"
}

cmd_show() {
  local thing="${1:-}"; need_enrolled "$thing"
  resolve_rings "$thing"
  echo "thing:    $thing ($(thing_attr "$thing" platform), $(thing_attr "$thing" arch))"
  echo "base:     $BASE_RING"
  echo "service:  $(fleetpy ring-info "$SERVICE_RING" | sed -n 's/^SERVICE=//p') in $SERVICE_RING"
}

cmd_add() {
  local thing="${1:-}" ring="${2:-}" prod_ok=0 switch=0 confirm=""; shift 2 || usage
  while [ $# -gt 0 ]; do
    case "$1" in
      --approve-production) prod_ok=1; shift ;; --switch-service) switch=1; shift ;;
      --confirm) confirm="${2:-}"; shift 2 ;;
      *) die "unknown option $1" ;;
    esac
  done
  need_ring "$ring"
  [ "$(ring_stage "$ring")" != Prod ] || [ "$prod_ok" = 1 ] || die "adding $thing to $ring (production) needs --approve-production"
  need_enrolled "$thing"
  resolve_rings "$thing"
  local replaced action=add what
  if is_base_ring "$ring"; then
    [ "$BASE_RING" != "$ring" ] || die "$thing is already in $ring"
    replaced="$BASE_RING"; what="leaving $replaced"
  else
    [ "$SERVICE_RING" != "$ring" ] || die "$thing is already in $ring"
    replaced="$SERVICE_RING"; what="leaving $replaced"
    if [ "$(ring_service "$ring")" != "$SERVICE" ]; then
      [ "$switch" = 1 ] || die "$thing runs service $(service_fact "$SERVICE" SERVICE) ($SERVICE_RING); $ring belongs to another service. A device runs one service: re-run with --switch-service to replace it"
      action=switch
      what="leaving $replaced: it stops running $(service_fact "$SERVICE" SERVICE) and runs $(service_fact "$(ring_service "$ring")" SERVICE)"
    fi
  fi
  echo "Add $thing to $ring ($what)"
  require_confirmation "$thing:$action:$ring" "$confirm"
  # Add first, then leave the old ring: the device is never without a base ring.
  aws iot add-thing-to-thing-group --thing-group-name "$ring" --thing-name "$thing" >/dev/null \
    || die "add-thing-to-thing-group $ring failed"
  aws iot remove-thing-from-thing-group --thing-group-name "$replaced" --thing-name "$thing" >/dev/null \
    || die "remove-thing-from-thing-group $replaced failed; $thing is now in both. Remove it from $replaced in the AWS console or retry this command"
  record "$thing" "$action" "$ring" "$replaced"
  log "$thing is in $ring (left $replaced). Check it with: iotctl status $thing"
}

cmd="${1:-}"; shift || usage
case "$cmd" in
  show) cmd_show "$@" ;;
  add) cmd_add "$@" ;;
  *) usage ;;
esac
