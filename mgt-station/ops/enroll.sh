#!/usr/bin/env bash
# Individually approved device enrollment.
#
#   (run through: iotctl enroll ...)
#   queue                                 open first-boot requests (thing, token,
#                                         SSH host key fingerprint, OS, last seen)
#   show <thing|token>                    one request in full
#   approve <thing|token> <ring> [--approve-production] [--confirm <thing>:<ring>]
#       Issues the device certificate in AWS IoT from the CSR the Pi generated
#       (its private key never leaves the Pi), attaches the device policy,
#       associates the certificate exclusively with the thing, adds it to the
#       ring, activates it, pins the Pi's SSH host key, and releases the
#       certificate to the Pi through the enrollment service.
#   reject <thing|token> --reason TEXT    refuse; the token is revoked
#   verify <thing>                        certificate, association, policy, ring,
#                                         Greengrass HEALTHY; records success
#   status <thing>
#
# Nothing touches AWS until approve. Enrolling directly into Base-Prod
# (production) also requires --approve-production.
set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(cd "$(dirname "$0")/.." && pwd)/lib/common.sh"
# shellcheck source=../lib/iot.sh
source "$FLEET_ROOT/lib/iot.sh"
# shellcheck source=../lib/tunnel.sh
source "$FLEET_ROOT/lib/tunnel.sh"

usage() { sed -n '2,24s/^# \{0,1\}//p' "$0"; exit 2; }

enroll_dir() { local d; d="$(state_dir enrollments)/$1"; mkdir -p "$d"; chmod 700 "$d"; printf '%s' "$d"; }

need_ring_authorized() {
  local ring="$1" prod_ok="$2"
  need_ring "$ring"
  is_base_ring "$ring" || die "$ring is not a base ring: enroll into $BASE_CANARY_RING or $BASE_PROD_RING"
  if [ "$ring" = "$BASE_PROD_RING" ] && [ "$prod_ok" != 1 ]; then
    die "enrolling directly into $BASE_PROD_RING is not authorized without --approve-production (new devices normally start in $BASE_CANARY_RING)"
  fi
}

cmd_approve() {
  local key="${1:-}" ring="${2:-}" prod_ok=0 confirm=""; shift 2 || usage
  while [ $# -gt 0 ]; do
    case "$1" in
      --approve-production) prod_ok=1; shift ;; --confirm) confirm="$2"; shift 2 ;;
      *) die "unknown option $1" ;;
    esac
  done
  [[ "$key" =~ ^(edge-(rpi|nuc)-[0-9a-f]{8}|[0-9a-f]{16})$ ]] || die "approve <thing|token> <ring>"
  # ---- local validation: nothing below touches AWS until these pass
  need_ring_authorized "$ring" "$prod_ok"
  local q; q="$(mktemp -d)"; trap 'rm -rf "$q"' RETURN
  local facts; facts="$(enrollpy queue-export "$key" --dir "$q")"
  local thing token status
  thing="$(sed -n 's/^THING=//p' <<<"$facts")"; token="$(sed -n 's/^TOKEN=//p' <<<"$facts")"
  status="$(sed -n 's/^STATUS=//p' <<<"$facts")"
  need_thing "$thing"
  [ "$status" = pending ] || die "request for $thing is '$status', not pending (conflicts must be rejected first)"
  local csr="$q/device.csr" hostkey="$q/ssh_host_ed25519_key.pub"
  need_csr_for_thing "$csr" "$thing"
  read_host_key "$hostkey" >/dev/null
  local cur; cur="$(pinned_host_key "$thing")"
  [ -z "$cur" ] || [ "$cur" = "$(read_host_key "$hostkey")" ] || die "a different SSH host key is already pinned for $thing; refusing to replace an existing identity"
  local csrsha; csrsha="$(sha256_file "$csr")"
  load_env; require_vars DEVICE_POLICY IOT_DATA_EP IOT_CRED_EP TES_ALIAS
  local dir; dir="$(enroll_dir "$thing")"
  [ -f "$dir/enrolled.json" ] && die "$thing is already enrolled ($dir/enrolled.json). Use iotctl rotate to replace its certificate."
  local journal="$dir/cert.arn" resuming=0

  # ---- read-only collision checks
  if thing_exists "$thing"; then
    local e r s
    e="$(thing_attr "$thing" enrollment)"; r="$(thing_attr "$thing" ring)"; s="$(thing_attr "$thing" csrsha256)"
    if [ "$e" = pending ] && [ "$r" = "$ring" ] && [ "$s" = "$csrsha" ]; then
      resuming=1; log "Resuming interrupted enrollment of $thing"
    else
      die "thing $thing already exists (enrollment='${e:-none}' ring='${r:-none}'). Refusing to replace an existing identity; retire it first or use ops/rotate.sh."
    fi
    local g
    for g in $(thing_groups "$thing"); do
      [ "$g" = "$ring" ] || die "$thing is already in group $g; refusing to change its group association"
    done
    local p
    for p in $(thing_principals "$thing"); do
      [ -s "$journal" ] && [ "$p" = "$(cat "$journal")" ] || die "$thing has an unexpected principal attached: $p"
    done
  fi

  # ---- operator approval
  enrollpy queue-show "$token" | python3 -I -c 'import json,sys; e=json.load(sys.stdin); print("Enrollment request\n  thing:        %s\n  token:        %s (created by %s%s)\n  SSH host key: %s\n  OS:           %s\n  requests:     %s, first %s, last %s" % (e["thing"], e["token_id"], e["token_created_by"], (", note: " + e["token_note"]) if e.get("token_note") else "", e["ssh_host_key_fp"], " ".join(e["os"].get(k, "") for k in ("id", "version_id", "arch")), e["requests"], e["first_seen"], e["last_seen"]))'
  echo "Approve: thing=$thing ring=$ring csr-sha256=$csrsha"
  require_confirmation "$thing:$ring" "$confirm"
  if [ ! -f "$dir/approval.env" ]; then
    cat > "$dir/approval.env" <<EOF
THING=$thing
RING=$ring
CSR_SHA256=$csrsha
CSR_PUBKEY_SHA256=$(csr_pubkey_sha "$csr")
SSH_HOST_KEY_FP=$(ssh-keygen -lf "$hostkey" | awk '{print $2}')
TOKEN=$token
APPROVED_AT=$(now_iso)
APPROVED_BY=$FLEET_ACTOR
EOF
  else
    grep -qx "CSR_SHA256=$csrsha" "$dir/approval.env" && grep -qx "RING=$ring" "$dir/approval.env" \
      || die "$dir/approval.env records a different CSR or ring; refusing to continue"
  fi
  cp "$csr" "$dir/device.csr"

  # ---- mutations (each step is safe to repeat)
  if [ "$resuming" = 0 ]; then
    aws iot create-thing --thing-name "$thing" --attribute-payload \
      "{\"attributes\":{\"role\":\"aprs-rx\",\"ring\":\"$ring\",\"enrollment\":\"pending\",\"csrsha256\":\"$csrsha\",\"approvedBy\":\"$FLEET_ACTOR\"}}" \
      >/dev/null || die "create-thing failed"
  fi
  aws iot add-thing-to-thing-group --thing-group-name "$ring" --thing-name "$thing" >/dev/null \
    || die "add-thing-to-thing-group failed"
  local arn; arn="$(issue_cert "$thing" "$dir/device.csr" "$journal" "$dir/device.pem.crt")"
  chmod 644 "$dir/device.pem.crt"
  pin_host_key "$thing" "$hostkey"
  enrollpy queue-approve "$token" --cert "$dir/device.pem.crt" --ring "$ring"
  log "Approved $thing into $ring with certificate $(cert_id "$arn")."
  log "The Pi receives it on its next check-in (within ~10 minutes) and starts Greengrass."
  log "Then: iotctl enroll verify $thing"
}

cmd_queue()  { enrollpy queue-list "$@"; }
cmd_show()   { enrollpy queue-show "${1:?show <thing|token>}"; }
cmd_reject() { local key="${1:?reject <thing|token> --reason TEXT}"; shift; [ "${1:-}" = "--reason" ] || die "--reason is required"; enrollpy queue-reject "$key" --reason "$2"; }

cmd_verify() {
  local thing="${1:-}"; need_thing "$thing"
  load_env; require_vars DEVICE_POLICY
  local dir; dir="$(enroll_dir "$thing")"
  [ -f "$dir/approval.env" ] || die "no approval record for $thing ($dir/approval.env)"
  [ -s "$dir/cert.arn" ] || die "no certificate journal for $thing"
  local ring arn fails=0
  ring="$(sed -n 's/^RING=//p' "$dir/approval.env")"; arn="$(cat "$dir/cert.arn")"
  check() { if eval "$2"; then log "ok: $1"; else warn "FAILED: $1"; fails=1; fi; }
  local principals things status pols groups core attr
  principals="$(thing_principals "$thing")"; things="$(principal_things "$arn")"
  status="$(cert_status "$arn")"; pols="$(cert_policies "$arn")"
  groups="$(thing_groups "$thing")"; core="$(core_device_status "$thing")"
  attr="$(thing_attr "$thing" ring)"
  local hk; hk="$(pinned_host_key "$thing")"
  check "exactly the approved certificate is attached to $thing" 'only_word "$principals" "$arn"'
  check "certificate is attached only to $thing (not shared)"     'only_word "$things" "$thing"'
  check "certificate is ACTIVE"                                   '[ "$status" = ACTIVE ]'
  check "device policy $DEVICE_POLICY is attached"                'grep -qw -- "$DEVICE_POLICY" <<<"$pols"'
  check "$thing is in exactly one ring: $ring"                    'only_word "$groups" "$ring"'
  check "thing ring attribute is $ring"                           '[ "$attr" = "$ring" ]'
  check "Greengrass core device is HEALTHY (got $core)"           '[ "$core" = HEALTHY ]'
  check "SSH host key is pinned for the patch transport"          '[ -n "$hk" ]'
  [ "$fails" = 0 ] || die "enrollment of $thing not verified; nothing recorded. Fix and re-run verify."
  aws iot update-thing --thing-name "$thing" --attribute-payload \
    '{"attributes":{"enrollment":"active"},"merge":true}' >/dev/null
  cat > "$dir/enrolled.json" <<EOF
{"thing":"$thing","ring":"$ring","certificateId":"$(cert_id "$arn")","verifiedAt":"$(now_iso)","verifiedBy":"$FLEET_ACTOR"}
EOF
  log "SUCCESS: $thing enrolled into $ring (verified by $FLEET_ACTOR)"
}

cmd_status() {
  local thing="${1:-}"; need_thing "$thing"; load_env
  local dir="$FLEET_STATE_DIR/enrollments/$thing"
  echo "local record: $( [ -f "$dir/enrolled.json" ] && cat "$dir/enrolled.json" || echo "${dir} (not verified)")"
  if thing_exists "$thing"; then
    echo "enrollment attr: $(thing_attr "$thing" enrollment)  ring attr: $(thing_attr "$thing" ring)"
    echo "groups: $(thing_groups "$thing")"
    local p; for p in $(thing_principals "$thing"); do echo "cert $(cert_id "$p"): $(cert_status "$p")"; done
    echo "core device: $(core_device_status "$thing")"
  else
    echo "thing $thing does not exist"
  fi
}

cmd="${1:-}"; shift || usage
case "$cmd" in
  queue) cmd_queue "$@" ;;
  show) cmd_show "$@" ;;
  approve) cmd_approve "$@" ;;
  reject) cmd_reject "$@" ;;
  verify) cmd_verify "$@" ;;
  status) cmd_status "$@" ;;
  *) usage ;;
esac
