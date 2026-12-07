#!/usr/bin/env bash
# Individually approved device enrollment.
#
#   (run through: iotctl enroll ...)
#   queue                                 open first-boot requests (thing, token,
#                                         SSH host key fingerprint, OS, last seen)
#   show <thing|token>                    one request in full
#   approve <thing|token> --base <Base-Canary|Base-Prod> --service <Svc-Canary|Svc-Prod>
#           [--approve-production] [--confirm <thing>:<rings, comma separated>]
#       Issues the device certificate in AWS IoT from the CSR the device
#       generated (its private key never leaves it), attaches the device policy,
#       associates the certificate exclusively with the thing, records its
#       platform and architecture, adds it to its rings (exactly one base ring
#       and exactly one service ring: a device runs one service), activates it, pins the device's SSH host
#       key, and releases the certificate to it through the enrollment service.
#       The device then receives the deployments of its rings: it needs no
#       prior knowledge of the services it will run.
#   reject <thing|token> --reason TEXT    refuse; the token is revoked
#   verify <thing>                        certificate, association, policy, rings,
#                                         platform/arch, Greengrass HEALTHY; records success
#   status <thing>
#
# Nothing touches AWS until approve. Enrolling directly into any production
# ring also requires --approve-production. Change rings later with iotctl rings.
set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(cd "$(dirname "$0")/.." && pwd)/lib/common.sh"
# shellcheck source=../lib/iot.sh
source "$FLEET_ROOT/lib/iot.sh"
# shellcheck source=../lib/tunnel.sh
source "$FLEET_ROOT/lib/tunnel.sh"

usage() { sed -n '2,29s/^# \{0,1\}//p' "$0"; exit 2; }

enroll_dir() { local d; d="$(state_dir enrollments)/$1"; mkdir -p "$d"; chmod 700 "$d"; printf '%s' "$d"; }

# check_rings <prod_ok> <base> [service rings...]: sets RINGS (array) and RINGS_CSV.
# A device runs exactly one service: exactly one service ring is required.
check_rings() {
  local prod_ok="$1" base="$2" r; shift 2
  [ -n "$base" ] || die "--base $BASE_CANARY_RING|$BASE_PROD_RING is required (every device is in exactly one base ring)"
  need_ring "$base"; is_base_ring "$base" || die "--base must be $BASE_CANARY_RING or $BASE_PROD_RING, not $base"
  [ "$#" -ge 1 ] || die "--service <Svc-Canary|Svc-Prod> is required: every device runs exactly one service"
  [ "$#" -eq 1 ] || die "only one --service is allowed: a device runs exactly one service"
  r="$1"
  need_ring "$r"; ! is_base_ring "$r" || die "$r is a base ring: give it with --base"
  RINGS=("$base" "$r")
  for r in "${RINGS[@]}"; do
    [ "$(ring_stage "$r")" != Prod ] || [ "$prod_ok" = 1 ] \
      || die "enrolling directly into $r (production) is not authorized without --approve-production (new devices normally start in canary rings)"
  done
  RINGS_CSV="$(IFS=,; echo "${RINGS[*]}")"
}

# check_platform <thing> <os id> <version> <arch> <reported platform>: sets PLATFORM, ARCH
check_platform() {
  local thing="$1" key="$2:$3:$4" kind
  grep -qw -- "$key" <<<"$FLEET_OS_TARGETS" || die "$thing runs an unsupported OS '$key' (supported: $FLEET_OS_TARGETS)"
  kind="${thing#edge-}"; kind="${kind%%-*}"
  case "$kind:$4" in rpi:aarch64|nuc:x86_64) ;; *) die "$thing reports architecture '$4', which does not match its device type ($kind)" ;; esac
  PLATFORM="${5:-$kind}"; ARCH="$4"
  [[ "$PLATFORM" =~ ^(rpi|rpi4|rpi5|nuc)$ ]] && [[ "$PLATFORM" == "$kind"* ]] || die "$thing reports an unexpected platform '$PLATFORM'"
}

cmd_approve() {
  local key="${1:-}" base="" prod_ok=0 confirm="" svcs=(); shift || usage
  while [ $# -gt 0 ]; do
    case "$1" in
      --base) base="${2:-}"; shift 2 ;; --service) svcs+=("${2:-}"); shift 2 ;;
      --approve-production) prod_ok=1; shift ;; --confirm) confirm="$2"; shift 2 ;;
      *) die "unknown option $1" ;;
    esac
  done
  [[ "$key" =~ ^(edge-(rpi|nuc)-[0-9a-f]{8}|[0-9a-f]{16})$ ]] || die "approve <thing|token> --base <ring> --service <ring>"
  # ---- local validation: nothing below touches AWS until these pass
  check_rings "$prod_ok" "$base" "${svcs[@]}"
  local q; q="$(mktemp -d)"; trap 'rm -rf "$q"' RETURN
  local facts; facts="$(enrollpy queue-export "$key" --dir "$q")"
  local thing token status
  thing="$(sed -n 's/^THING=//p' <<<"$facts")"; token="$(sed -n 's/^TOKEN=//p' <<<"$facts")"
  status="$(sed -n 's/^STATUS=//p' <<<"$facts")"
  need_thing "$thing"
  check_platform "$thing" "$(sed -n 's/^OS_ID=//p' <<<"$facts")" "$(sed -n 's/^OS_VERSION_ID=//p' <<<"$facts")" \
    "$(sed -n 's/^OS_ARCH=//p' <<<"$facts")" "$(sed -n 's/^OS_PLATFORM=//p' <<<"$facts")"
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
    local e s
    e="$(thing_attr "$thing" enrollment)"; s="$(thing_attr "$thing" csrsha256)"
    if [ "$e" = pending ] && [ "$s" = "$csrsha" ] && [ -f "$dir/approval.env" ] && grep -qx "RINGS=$RINGS_CSV" "$dir/approval.env"; then
      resuming=1; log "Resuming interrupted enrollment of $thing"
    else
      die "thing $thing already exists (enrollment='${e:-none}'). Refusing to replace an existing identity; retire it first or use ops/rotate.sh."
    fi
    local g
    for g in $(thing_groups "$thing"); do
      grep -qx -- "$g" < <(printf '%s\n' "${RINGS[@]}") || die "$thing is already in group $g, which is not one of the approved rings"
    done
    local p
    for p in $(thing_principals "$thing"); do
      [ -s "$journal" ] && [ "$p" = "$(cat "$journal")" ] || die "$thing has an unexpected principal attached: $p"
    done
  fi

  # ---- operator approval
  enrollpy queue-show "$token" | python3 -I -c 'import json,sys; e=json.load(sys.stdin); print("Enrollment request\n  thing:        %s\n  token:        %s (created by %s%s)\n  SSH host key: %s\n  OS:           %s\n  requests:     %s, first %s, last %s" % (e["thing"], e["token_id"], e["token_created_by"], (", note: " + e["token_note"]) if e.get("token_note") else "", e["ssh_host_key_fp"], " ".join(e["os"].get(k, "") for k in ("id", "version_id", "arch")), e["requests"], e["first_seen"], e["last_seen"]))'
  echo "Approve: thing=$thing platform=$PLATFORM arch=$ARCH rings=$RINGS_CSV csr-sha256=$csrsha"
  require_confirmation "$thing:$RINGS_CSV" "$confirm"
  if [ ! -f "$dir/approval.env" ]; then
    cat > "$dir/approval.env" <<EOF
THING=$thing
RINGS=$RINGS_CSV
PLATFORM=$PLATFORM
ARCH=$ARCH
CSR_SHA256=$csrsha
CSR_PUBKEY_SHA256=$(csr_pubkey_sha "$csr")
SSH_HOST_KEY_FP=$(ssh-keygen -lf "$hostkey" | awk '{print $2}')
TOKEN=$token
APPROVED_AT=$(now_iso)
APPROVED_BY=$FLEET_ACTOR
EOF
  else
    grep -qx "CSR_SHA256=$csrsha" "$dir/approval.env" && grep -qx "RINGS=$RINGS_CSV" "$dir/approval.env" \
      || die "$dir/approval.env records a different CSR or rings; refusing to continue"
  fi
  cp "$csr" "$dir/device.csr"

  # ---- mutations (each step is safe to repeat)
  if [ "$resuming" = 0 ]; then
    aws iot create-thing --thing-name "$thing" --attribute-payload \
      "{\"attributes\":{\"platform\":\"$PLATFORM\",\"arch\":\"$ARCH\",\"enrollment\":\"pending\",\"csrsha256\":\"$csrsha\",\"approvedBy\":\"$FLEET_ACTOR\"}}" \
      >/dev/null || die "create-thing failed"
  fi
  local r
  for r in "${RINGS[@]}"; do
    aws iot add-thing-to-thing-group --thing-group-name "$r" --thing-name "$thing" >/dev/null \
      || die "add-thing-to-thing-group $r failed"
  done
  local arn; arn="$(issue_cert "$thing" "$dir/device.csr" "$journal" "$dir/device.pem.crt")"
  chmod 644 "$dir/device.pem.crt"
  pin_host_key "$thing" "$hostkey"
  enrollpy queue-approve "$token" --cert "$dir/device.pem.crt" --rings "$RINGS_CSV"
  log "Approved $thing ($PLATFORM, $ARCH) into $RINGS_CSV with certificate $(cert_id "$arn")."
  log "The device receives it on its next check-in (within ~10 minutes), starts Greengrass and receives its rings' deployments."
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
  local rings arn fails=0
  rings="$(sed -n 's/^RINGS=//p' "$dir/approval.env" | tr ',' '\n' | sort)"; arn="$(cat "$dir/cert.arn")"
  local want_platform want_arch
  want_platform="$(sed -n 's/^PLATFORM=//p' "$dir/approval.env")"; want_arch="$(sed -n 's/^ARCH=//p' "$dir/approval.env")"
  check() { if eval "$2"; then log "ok: $1"; else warn "FAILED: $1"; fails=1; fi; }
  local principals things status pols groups core platform arch
  principals="$(thing_principals "$thing")"; things="$(principal_things "$arn")"
  status="$(cert_status "$arn")"; pols="$(cert_policies "$arn")"
  groups="$(thing_groups "$thing" | tr '\t ' '\n\n' | sed '/^$/d' | sort)"; core="$(core_device_status "$thing")"
  platform="$(thing_attr "$thing" platform)"; arch="$(thing_attr "$thing" arch)"
  local hk; hk="$(pinned_host_key "$thing")"
  check "exactly the approved certificate is attached to $thing" 'only_word "$principals" "$arn"'
  check "certificate is attached only to $thing (not shared)"     'only_word "$things" "$thing"'
  check "certificate is ACTIVE"                                   '[ "$status" = ACTIVE ]'
  check "device policy $DEVICE_POLICY is attached"                'grep -qw -- "$DEVICE_POLICY" <<<"$pols"'
  check "$thing is in exactly its approved rings: $(echo $rings)" '[ "$groups" = "$rings" ]'
  check "platform/arch attributes are $want_platform/$want_arch"  '[ "$platform" = "$want_platform" ] && [ "$arch" = "$want_arch" ]'
  check "Greengrass core device is HEALTHY (got $core)"           '[ "$core" = HEALTHY ]'
  check "SSH host key is pinned for shell access"          '[ -n "$hk" ]'
  [ "$fails" = 0 ] || die "enrollment of $thing not verified; nothing recorded. Fix and re-run verify."
  aws iot update-thing --thing-name "$thing" --attribute-payload \
    '{"attributes":{"enrollment":"active"},"merge":true}' >/dev/null
  cat > "$dir/enrolled.json" <<EOF
{"thing":"$thing","rings":"$(echo $rings | tr ' ' ',')","platform":"$platform","arch":"$arch","certificateId":"$(cert_id "$arn")","verifiedAt":"$(now_iso)","verifiedBy":"$FLEET_ACTOR"}
EOF
  log "SUCCESS: $thing enrolled into $(echo $rings | tr ' ' ',') (verified by $FLEET_ACTOR)"
}

cmd_status() {
  local thing="${1:-}"; need_thing "$thing"; load_env
  local dir="$FLEET_STATE_DIR/enrollments/$thing"
  echo "local record: $( [ -f "$dir/enrolled.json" ] && cat "$dir/enrolled.json" || echo "${dir} (not verified)")"
  if thing_exists "$thing"; then
    echo "enrollment: $(thing_attr "$thing" enrollment)  platform: $(thing_attr "$thing" platform)  arch: $(thing_attr "$thing" arch)"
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
