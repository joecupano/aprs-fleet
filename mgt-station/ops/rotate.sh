#!/usr/bin/env bash
# Certificate expiry inventory and per-device certificate rotation.
#
#   (run through: iotctl rotate ...)
#   inventory [--days N]          read-only; flags certs expiring within N days (default 60)
#   start <thing> [--confirm <thing>:rotate]
#       Over a secure tunnel: the Pi generates the new key + CSR (key stays on
#       the Pi), the station issues + attaches + activates the certificate, and
#       the Pi switches to it, restoring the previous pair by itself if
#       Greengrass does not reconnect. The old certificate stays ACTIVE.
#   issue <thing> <csr> [--confirm <thing>:rotate]   (manual variant of the AWS half)
#   verify <thing>
#       Reconnect (HEALTHY since rotation start), latest deployment SUCCEEDED,
#       and a fresh authorized upload. Run after start, and again after finalize.
#   finalize <thing> [--confirm <thing>:finalize]
#       Deactivate the previous certificate (INACTIVE, reversible) and destroy
#       the previous key on the Pi.
#   rollback <thing> [--confirm <thing>:rollback]
#       Reactivate the previous certificate, deactivate the new one, and put the
#       previous pair back on the Pi.
#   revoke <thing> <certificate-id> [--confirm <thing>:revoke]
#       Suspected compromise: REVOKE a certificate immediately (irreversible).
#
# State: rotations/<thing>/{old.arn,new.arn,state,started_at}. Every step can be
# re-run; at most two certificates are ACTIVE at any time (old + new).
set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(cd "$(dirname "$0")/.." && pwd)/lib/common.sh"
# shellcheck source=../lib/iot.sh
source "$FLEET_ROOT/lib/iot.sh"
# shellcheck source=../lib/tunnel.sh
source "$FLEET_ROOT/lib/tunnel.sh"
usage() { sed -n '2,27s/^# \{0,1\}//p' "$0"; exit 2; }

rot_dir() { local d; d="$(state_dir rotations)/$1"; mkdir -p "$d"; chmod 700 "$d"; printf '%s' "$d"; }
get_state() { cat "$1/state" 2>/dev/null || echo none; }
set_state() { echo "$2" > "$1/state"; log "rotation state: $2"; }

active_certs() {
  local p out=()
  for p in $(thing_principals "$1"); do [ "$(cert_status "$p")" = ACTIVE ] && out+=("$p"); done
  echo "${out[@]:-}"
}

to_epoch() { case "$1" in ''|None) echo 0 ;; *[!0-9.]*) iso_to_epoch "$1" ;; *) printf '%.0f' "$1" ;; esac; }

cmd_inventory() {
  local days=60; [ "${1:-}" = "--days" ] && days="$2"
  load_env
  local now ring t p row status na left flag; now="$(date -u +%s)"
  printf '%-18s %-11s %-12s %-9s %-26s %s\n' THING RING CERT STATUS NOT_AFTER DAYS_LEFT
  for ring in "$BASE_CANARY_RING" "$BASE_PROD_RING"; do
    for t in $(none_to_empty "$(aws iot list-things-in-thing-group --thing-group-name "$ring" --query things --output text)"); do
      for p in $(thing_principals "$t"); do
        row="$(aws iot describe-certificate --certificate-id "$(cert_id "$p")" \
               --query 'certificateDescription.[status,validity.notAfter]' --output text)"
        status="${row%%[[:space:]]*}"; na="${row##*[[:space:]]}"
        left=$(( ($(to_epoch "$na") - now) / 86400 )); flag=""
        [ "$status" = ACTIVE ] && [ "$left" -lt "$days" ] && flag="  <-- rotate"
        printf '%-18s %-11s %-12s %-9s %-26s %s%s\n' "$t" "$ring" "$(cert_id "$p" | cut -c1-10)…" "$status" "$na" "$left" "$flag"
      done
    done
  done
}

cmd_issue() {
  local thing="${1:-}" csr="${2:-}" confirm=""; shift 2 || usage
  [ "${1:-}" = "--confirm" ] && confirm="$2"
  need_thing "$thing"; need_csr_for_thing "$csr" "$thing"
  load_env; require_vars DEVICE_POLICY
  local dir st; dir="$(rot_dir "$thing")"; st="$(get_state "$dir")"
  case "$st" in
    finalized|rolled-back) mv "$dir" "$dir.$(date -u +%Y%m%dT%H%M%SZ)"; dir="$(rot_dir "$thing")"; st=none ;;
    verified) die "rotation already verified; finalize or roll back first" ;;
  esac
  local active; active="$(active_certs "$thing")"
  if [ ! -s "$dir/old.arn" ]; then
    [ "$(wc -w <<<"$active")" -eq 1 ] || die "$thing has $(wc -w <<<"$active") ACTIVE certificates; expected exactly 1 before rotation"
    echo "$active" | tr -d ' ' > "$dir/old.arn"
  fi
  local old new=""; old="$(cat "$dir/old.arn")"
  [ -s "$dir/new.arn" ] && new="$(cat "$dir/new.arn")"
  local a; for a in $active; do
    [ "$a" = "$old" ] || [ "$a" = "$new" ] || die "unexpected ACTIVE certificate $(cert_id "$a") on $thing; refusing to add another"
  done
  cert_pem "$old" "$dir/old.pem.crt"
  [ "$(cert_pubkey_sha "$dir/old.pem.crt")" != "$(csr_pubkey_sha "$csr")" ] || die "CSR reuses the current key; generate a new key on the Pi"
  if [ -s "$dir/new.csr" ] && ! cmp -s "$csr" "$dir/new.csr"; then
    die "a different CSR is already in progress for $thing (rotations/$thing/new.csr)"
  fi
  require_confirmation "$thing:rotate" "$confirm"
  cp "$csr" "$dir/new.csr"
  [ -f "$dir/started_at" ] || now_iso > "$dir/started_at"
  new="$(issue_cert "$thing" "$dir/new.csr" "$dir/new.arn" "$dir/device.pem.crt")"
  chmod 644 "$dir/device.pem.crt"
  set_state "$dir" issued
  log "Issued $(cert_id "$new") for $thing."
}

# Automated rotation: device steps run over one secure tunnel.
cmd_start() {
  local thing="${1:-}" confirm=""; shift || usage
  [ "${1:-}" = "--confirm" ] && confirm="$2"
  need_thing "$thing"; load_env
  require_confirmation "$thing:rotate" "$confirm"
  local dir; dir="$(rot_dir "$thing")"
  tunnel_open "$thing"
  tunnel_exec iot-rotate-device csr > "$dir/device-new.csr"
  cmd_issue "$thing" "$dir/device-new.csr" --confirm "$thing:rotate"
  dir="$(rot_dir "$thing")"
  TUNNEL_INPUT="$dir/device.pem.crt" tunnel_exec iot-rotate-device activate >/dev/null
  log "Pi switched to the new certificate. Next: iotctl rotate verify $thing"
}

cmd_verify() {
  local thing="${1:-}"; need_thing "$thing"; load_env; require_vars DATA_BUCKET
  local dir st; dir="$(rot_dir "$thing")"; st="$(get_state "$dir")"
  case "$st" in issued|verified|finalized) ;; *) die "no rotation in progress for $thing (state $st)" ;; esac
  local since fails=0 new; since="$(iso_to_epoch "$(cat "$dir/started_at")")"; new="$(cat "$dir/new.arn")"
  [ "$(cert_status "$new")" = ACTIVE ] && log "new certificate ACTIVE" || { warn "new certificate not ACTIVE"; fails=1; }
  local row status seen
  row="$(aws greengrassv2 get-core-device --core-device-thing-name "$thing" --query '[status,lastStatusUpdateTimestamp]' --output text)"
  status="${row%%[[:space:]]*}"; seen="${row##*[[:space:]]}"
  if [ "$status" = HEALTHY ] && [ "$(to_epoch "$seen")" -gt "$since" ]; then log "Greengrass reconnected (HEALTHY at $seen)"
  else warn "core device $status, last update $seen (rotation started $(cat "$dir/started_at"))"; fails=1; fi
  local dep; dep="$(aws greengrassv2 list-effective-deployments --core-device-thing-name "$thing" \
      --query 'sort_by(effectiveDeployments, &modifiedTimestamp)[-1].coreDeviceExecutionStatus' --output text)"
  [ "$dep" = SUCCEEDED ] && log "latest deployment SUCCEEDED" || { warn "latest deployment status $dep"; fails=1; }
  local last; last="$(aws s3api list-objects-v2 --bucket "$DATA_BUCKET" --prefix "aprs/thing=$thing/dt=$(date -u +%F)/" \
      --query 'max_by(Contents, &LastModified).LastModified' --output text 2>/dev/null || true)"
  if [ -n "$last" ] && [ "$last" != None ] && [ "$(to_epoch "$last")" -gt "$since" ]; then log "authorized upload at $last"
  else warn "no upload since rotation started (latest: ${last:-none})"; fails=1; fi
  [ "$fails" = 0 ] || die "rotation not verified. Before finalize you can roll back: ops/rotate.sh rollback $thing"
  if [ "$st" = issued ]; then set_state "$dir" verified
  else log "post-finalize check passed: $thing works without its previous certificate"; fi
}

cmd_finalize() {
  local thing="${1:-}" confirm=""; shift || usage
  [ "${1:-}" = "--confirm" ] && confirm="$2"
  need_thing "$thing"; load_env
  local dir; dir="$(rot_dir "$thing")"
  [ "$(get_state "$dir")" = verified ] || die "finalize requires a verified rotation (state $(get_state "$dir"))"
  local old; old="$(cat "$dir/old.arn")"
  require_confirmation "$thing:finalize" "$confirm"
  [ "$(cert_status "$old")" = INACTIVE ] || aws iot update-certificate --certificate-id "$(cert_id "$old")" --new-status INACTIVE
  set_state "$dir" finalized
  local enr="$FLEET_STATE_DIR/enrollments/$thing"
  [ -d "$enr" ] && cp "$dir/new.arn" "$enr/cert.arn"
  if [ "${FLEET_ROTATE_DEVICE_STEPS:-1}" = 1 ]; then
    tunnel_open "$thing"; tunnel_exec iot-rotate-device finalize >/dev/null
  fi
  log "Previous certificate $(cert_id "$old") is INACTIVE and the old key is destroyed on the Pi."
  log "Re-run 'iotctl rotate verify $thing' in ~10 minutes."
}

cmd_rollback() {
  local thing="${1:-}" confirm=""; shift || usage
  [ "${1:-}" = "--confirm" ] && confirm="$2"
  need_thing "$thing"; load_env
  local dir st; dir="$(rot_dir "$thing")"; st="$(get_state "$dir")"
  case "$st" in issued|verified|finalized) ;; *) die "nothing to roll back (state $st)" ;; esac
  local old new; old="$(cat "$dir/old.arn")"; new="$(cat "$dir/new.arn" 2>/dev/null || true)"
  [ "$(cert_status "$old")" != REVOKED ] || die "previous certificate is REVOKED; re-enroll instead"
  require_confirmation "$thing:rollback" "$confirm"
  [ "$(cert_status "$old")" = ACTIVE ] || aws iot update-certificate --certificate-id "$(cert_id "$old")" --new-status ACTIVE
  if [ -n "$new" ] && [ "$(cert_status "$new")" = ACTIVE ]; then
    aws iot update-certificate --certificate-id "$(cert_id "$new")" --new-status INACTIVE
  fi
  set_state "$dir" rolled-back
  local enr="$FLEET_STATE_DIR/enrollments/$thing"
  [ -d "$enr" ] && cp "$dir/old.arn" "$enr/cert.arn"
  if [ "${FLEET_ROTATE_DEVICE_STEPS:-1}" = 1 ]; then
    tunnel_open "$thing"; tunnel_exec iot-rotate-device rollback >/dev/null \
      || warn "could not reach $thing; it restores the previous pair itself if the new one fails"
  fi
}

cmd_revoke() {
  local thing="${1:-}" cid="${2:-}" confirm=""; shift 2 || usage
  [ "${1:-}" = "--confirm" ] && confirm="$2"
  need_thing "$thing"; [[ "$cid" =~ ^[0-9a-f]{64}$ ]] || die "certificate id must be 64 hex characters"
  load_env
  grep -q "cert/$cid" <<<"$(thing_principals "$thing")" || die "certificate $cid is not attached to $thing"
  require_confirmation "$thing:revoke" "$confirm"
  aws iot update-certificate --certificate-id "$cid" --new-status REVOKED
  log "Certificate $cid REVOKED. If it was the device's only certificate, re-enroll the device from a clean image."
}

case "${1:-}" in
  inventory) shift; cmd_inventory "$@" ;;
  start) shift; cmd_start "$@" ;;
  issue) shift; cmd_issue "$@" ;;
  verify) shift; cmd_verify "$@" ;;
  finalize) shift; cmd_finalize "$@" ;;
  rollback) shift; cmd_rollback "$@" ;;
  revoke) shift; cmd_revoke "$@" ;;
  *) usage ;;
esac
