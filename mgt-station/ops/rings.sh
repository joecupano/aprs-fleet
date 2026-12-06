#!/usr/bin/env bash
# Ring membership of an enrolled device (run through: iotctl rings ...).
#
#   show <thing>                                     its base ring and service rings
#   add <thing> <ring> [--approve-production] [--confirm <thing>:add:<ring>]
#       Service ring: the device starts running that service (its ring's
#       deployment). If it is in the other ring of the same service, it moves
#       (canary <-> production). Base ring: moves between Base-Canary and Base-Prod.
#       Any production ring needs --approve-production.
#   remove <thing> <service-ring> [--confirm <thing>:remove:<ring>]
#       The device stops running that service. A base ring cannot be removed:
#       every device needs one for its secure tunnel (retire the device instead).
#
# Membership only: the device's identity (certificate, host key) never changes
# here. Greengrass applies the change on the device's next deployment check.
set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(cd "$(dirname "$0")/.." && pwd)/lib/common.sh"
# shellcheck source=../lib/iot.sh
source "$FLEET_ROOT/lib/iot.sh"
usage() { sed -n '2,15s/^# \{0,1\}//p' "$0"; exit 2; }

# Enrolled things only: approved and verified through iotctl enroll.
need_enrolled() {
  local thing="$1"
  need_thing "$thing"; load_env
  thing_exists "$thing" || die "$thing is not a registered thing"
  [ "$(thing_attr "$thing" enrollment)" = active ] || die "$thing has not completed enrollment (iotctl enroll verify $thing)"
}

record() {   # record <thing> <action> <ring> [<replaced ring>]
  local d; d="$(state_dir enrollments)/$1"; mkdir -p "$d"
  printf '%s\t%s\t%s\t%s\t%s\n' "$(now_iso)" "$2" "$3" "${4:--}" "$FLEET_ACTOR" >> "$d/rings.tsv"
}

cmd_show() {
  local thing="${1:-}"; need_enrolled "$thing"
  resolve_rings "$thing"
  echo "thing:    $thing ($(thing_attr "$thing" platform), $(thing_attr "$thing" arch))"
  echo "base:     $BASE_RING"
  local r
  if [ "${#SERVICE_RINGS[@]}" -eq 0 ]; then echo "services: none"
  else for r in "${SERVICE_RINGS[@]}"; do echo "service:  $(fleetpy ring-info "$r" | sed -n 's/^SERVICE=//p') in $r"; done; fi
}

cmd_add() {
  local thing="${1:-}" ring="${2:-}" prod_ok=0 confirm=""; shift 2 || usage
  while [ $# -gt 0 ]; do
    case "$1" in
      --approve-production) prod_ok=1; shift ;; --confirm) confirm="${2:-}"; shift 2 ;;
      *) die "unknown option $1" ;;
    esac
  done
  need_ring "$ring"
  [ "$(ring_stage "$ring")" != Prod ] || [ "$prod_ok" = 1 ] || die "adding $thing to $ring (production) needs --approve-production"
  need_enrolled "$thing"
  resolve_rings "$thing"
  local replaced="" r svc
  if is_base_ring "$ring"; then
    [ "$BASE_RING" != "$ring" ] || die "$thing is already in $ring"
    replaced="$BASE_RING"
  else
    svc="$(ring_service "$ring")"
    for r in "${SERVICE_RINGS[@]}"; do
      [ "$r" != "$ring" ] || die "$thing is already in $ring"
      [ "$(ring_service "$r")" != "$svc" ] || replaced="$r"
    done
  fi
  echo "Add $thing to $ring${replaced:+ (leaving $replaced)}"
  require_confirmation "$thing:add:$ring" "$confirm"
  # Add first, then leave the old ring: the device is never without a base ring.
  aws iot add-thing-to-thing-group --thing-group-name "$ring" --thing-name "$thing" >/dev/null \
    || die "add-thing-to-thing-group $ring failed"
  if [ -n "$replaced" ]; then
    aws iot remove-thing-from-thing-group --thing-group-name "$replaced" --thing-name "$thing" >/dev/null \
      || die "remove-thing-from-thing-group $replaced failed; $thing is now in both. Re-run: iotctl rings remove $thing $replaced"
  fi
  record "$thing" add "$ring" "$replaced"
  log "$thing is in $ring${replaced:+ (left $replaced)}. Check it with: iotctl status $thing"
}

cmd_remove() {
  local thing="${1:-}" ring="${2:-}" confirm=""; shift 2 || usage
  [ "${1:-}" = "--confirm" ] && confirm="${2:-}"
  need_ring "$ring"
  ! is_base_ring "$ring" || die "a base ring cannot be removed: every device needs one (move it with: iotctl rings add $thing <other base ring>, or retire it)"
  need_enrolled "$thing"
  resolve_rings "$thing"
  local r found=0; for r in "${SERVICE_RINGS[@]}"; do [ "$r" = "$ring" ] && found=1; done
  [ "$found" = 1 ] || die "$thing is not in $ring"
  echo "Remove $thing from $ring: it stops running $(fleetpy ring-info "$ring" | sed -n 's/^SERVICE=//p')"
  require_confirmation "$thing:remove:$ring" "$confirm"
  aws iot remove-thing-from-thing-group --thing-group-name "$ring" --thing-name "$thing" >/dev/null \
    || die "remove-thing-from-thing-group $ring failed"
  record "$thing" remove "$ring"
  log "$thing left $ring"
}

cmd="${1:-}"; shift || usage
case "$cmd" in
  show) cmd_show "$@" ;;
  add) cmd_add "$@" ;;
  remove) cmd_remove "$@" ;;
  *) usage ;;
esac
