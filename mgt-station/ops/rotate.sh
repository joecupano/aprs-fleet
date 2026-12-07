#!/usr/bin/env bash
# Certificate expiry inventory and per-device certificate rotation.
#
#   (run through: iotctl rotate ...)
#   inventory [--days N]          read-only; flags certs expiring within N days (default 60)
#   start <thing> [--wait SECONDS] [--confirm <thing>:rotate]
#       Through AWS IoT Jobs (iot-jobs-agent on the device): the device
#       generates the new key + CSR (the key never leaves it) and returns the
#       CSR; the station issues + attaches + activates the certificate and sends
#       it back in a second job; the device switches to it, restoring the
#       previous pair by itself if Greengrass does not reconnect. The old
#       certificate stays ACTIVE. If the device is offline, re-run start later:
#       it resumes the same jobs.
#   issue <thing> <csr> [--confirm <thing>:rotate]   (manual variant of the AWS half)
#   verify <thing>
#       Reconnect (HEALTHY since rotation start), latest deployment SUCCEEDED,
#       and a fresh authorized upload. Run after start, and again after finalize.
#   finalize <thing> [--confirm <thing>:finalize]
#       Deactivate the previous certificate (INACTIVE, reversible) and destroy
#       the previous key on the device (job).
#   rollback <thing> [--confirm <thing>:rollback]
#       Reactivate the previous certificate, deactivate the new one, and put the
#       previous pair back on the device (job).
#   revoke <thing> <certificate-id> [--confirm <thing>:revoke]
#       Suspected compromise: REVOKE a certificate immediately (irreversible).
#
# State: rotations/<thing>/{old.arn,new.arn,state,started_at,<step>.job}. Every
# step can be re-run; at most two certificates are ACTIVE at any time (old + new).
set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(cd "$(dirname "$0")/.." && pwd)/lib/common.sh"
# shellcheck source=../lib/iot.sh
source "$FLEET_ROOT/lib/iot.sh"
# shellcheck source=../lib/jobs.sh
source "$FLEET_ROOT/lib/jobs.sh"
usage() { sed -n '2,30s/^# \{0,1\}//p' "$0"; exit 2; }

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
  local now ring t p row status na left flag rings; now="$(date -u +%s)"
  printf '%-18s %-9s %-32s %-12s %-9s %-26s %s\n' THING PLATFORM RINGS CERT STATUS NOT_AFTER DAYS_LEFT
  for ring in "$BASE_CANARY_RING" "$BASE_PROD_RING"; do       # every device is in exactly one base ring
    for t in $(none_to_empty "$(aws iot list-things-in-thing-group --thing-group-name "$ring" --query things --output text)"); do
      rings="$(thing_groups "$t" | tr '\t ' ',,')"
      for p in $(thing_principals "$t"); do
        row="$(aws iot describe-certificate --certificate-id "$(cert_id "$p")" \
               --query 'certificateDescription.[status,validity.notAfter]' --output text)"
        status="${row%%[[:space:]]*}"; na="${row##*[[:space:]]}"
        left=$(( ($(to_epoch "$na") - now) / 86400 )); flag=""
        [ "$status" = ACTIVE ] && [ "$left" -lt "$days" ] && flag="  <-- rotate"
        printf '%-18s %-9s %-32s %-12s %-9s %-26s %s%s\n' "$t" "$(thing_attr "$t" platform)" "${rings:-$ring}" "$(cert_id "$p" | cut -c1-10)…" "$status" "$na" "$left" "$flag"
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
  [ "$(cert_pubkey_sha "$dir/old.pem.crt")" != "$(csr_pubkey_sha "$csr")" ] || die "CSR reuses the current key; generate a new key on the device"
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

# rot_job <dir> <step> <action> <thing> <wait> [doc]: run one device step as a job,
# or resume the job recorded for that step. Returns like job_wait.
rot_job() {
  local dir="$1" step="$2" action="$3" thing="$4" wait="$5" doc="${6:-}" id="" res rc=0
  if [ -s "$dir/$step.job" ]; then
    id="$(cat "$dir/$step.job")"; need_job_id "$id"
    res="$(job_status "$id" "$thing")" || exit 1
    case "$res" in
      SUCCEEDED) ROT_JOB="$id"; return 0 ;;
      QUEUED|IN_PROGRESS) log "Resuming: waiting for $id" ;;
      *) id="" ;;                                   # failed earlier: a new job
    esac
  fi
  if [ -z "$id" ]; then id="$(job_create "$action" "$thing" "$doc")"; echo "$id" > "$dir/$step.job"; fi
  ROT_JOB="$id"
  res="$(job_wait "$id" "$thing" "$wait")" || rc=$?
  case "$rc" in
    0) log "$id: SUCCEEDED" ;;
    1) warn "$id: $res $(job_detail "$id" "$thing" reason)"; rm -f "$dir/$step.job" ;;
    *) warn "$id is still $res; $thing runs it when it is online. Resume with: iotctl rotate start $thing" ;;
  esac
  return "$rc"
}

# Automated rotation: both device steps are AWS IoT Jobs.
cmd_start() {
  local thing="${1:-}" confirm="" wait=600; shift || usage
  while [ $# -gt 0 ]; do
    case "$1" in
      --confirm) confirm="${2:-}"; shift 2 ;;
      --wait) wait="${2:-}"; shift 2; [[ "$wait" =~ ^[0-9]{1,5}$ ]] || die "--wait needs seconds" ;;
      *) die "unknown option $1" ;;
    esac
  done
  need_enrolled "$thing"
  require_confirmation "$thing:rotate" "$confirm"
  local dir st; dir="$(rot_dir "$thing")"; st="$(get_state "$dir")"
  case "$st" in
    finalized|rolled-back) mv "$dir" "$dir.$(date -u +%Y%m%dT%H%M%SZ)"; dir="$(rot_dir "$thing")"; st=none ;;
    verified) die "rotation already verified; finalize or roll back first" ;;
  esac
  if [ "$st" != issued ]; then
    rot_job "$dir" csr rotate-csr "$thing" "$wait" || exit 1
    job_detail "$ROT_JOB" "$thing" csr > "$dir/device-new.csr"
    cmd_issue "$thing" "$dir/device-new.csr" --confirm "$thing:rotate"
  fi
  [ ! -f "$dir/activated" ] || { log "$thing already switched. Next: iotctl rotate verify $thing"; return 0; }
  local doc="$dir/activate.json"
  python3 -I -c 'import json,sys; print(json.dumps({"action": "rotate-activate", "certificate": open(sys.argv[1]).read()}))' \
    "$dir/device.pem.crt" > "$doc"
  if ! rot_job "$dir" activate rotate-activate "$thing" "$wait" "$doc"; then
    die "$thing did not switch to the new certificate (it keeps or restores the previous pair). Retry: iotctl rotate start $thing, or undo: iotctl rotate rollback $thing"
  fi
  touch "$dir/activated"
  log "$thing switched to the new certificate. Next: iotctl rotate verify $thing"
}

# device_step <thing> <step> <action>: best-effort device job for finalize/rollback
device_step() {
  [ "${FLEET_ROTATE_DEVICE_STEPS:-1}" = 1 ] || return 0
  rot_job "$(rot_dir "$1")" "$2" "$3" "$1" "${FLEET_ROTATE_WAIT:-300}"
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
  # An upload since the switch proves the new certificate obtains AWS credentials.
  resolve_rings "$thing"
  check_fresh_uploads "$thing" "$since" "$SERVICE_RING" || fails=1
  [ "$fails" = 0 ] || die "rotation not verified. Before finalize you can roll back: ops/rotate.sh rollback $thing"
  if [ "$st" = issued ]; then set_state "$dir" verified
  else log "post-finalize check passed: $thing works without its previous certificate"; fi
}

cmd_finalize() {
  local thing="${1:-}" confirm=""; shift || usage
  [ "${1:-}" = "--confirm" ] && confirm="$2"
  need_thing "$thing"; load_env
  local dir st; dir="$(rot_dir "$thing")"; st="$(get_state "$dir")"
  case "$st" in verified|finalized) ;; *) die "finalize requires a verified rotation (state $st)" ;; esac
  local old; old="$(cat "$dir/old.arn")"
  require_confirmation "$thing:finalize" "$confirm"
  [ "$(cert_status "$old")" = INACTIVE ] || aws iot update-certificate --certificate-id "$(cert_id "$old")" --new-status INACTIVE
  set_state "$dir" finalized
  local enr="$FLEET_STATE_DIR/enrollments/$thing"
  [ -d "$enr" ] && cp "$dir/new.arn" "$enr/cert.arn"
  device_step "$thing" finalize rotate-finalize \
    || warn "the previous key is not destroyed on $thing yet; re-run: iotctl rotate finalize $thing (the certificate is already INACTIVE)"
  log "Previous certificate $(cert_id "$old") is INACTIVE; the device destroys its old key."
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
  device_step "$thing" rollback rotate-rollback \
    || warn "$thing has not restored its previous pair yet; it does so by itself if the new one fails"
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
