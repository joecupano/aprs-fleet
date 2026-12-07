# shellcheck shell=bash
# AWS IoT identity helpers shared by enroll, rotate and retire. Source, don't
# execute. Requires lib/common.sh and load_env.
#
# Certificates are always created INACTIVE from a device-generated CSR, recorded
# in a local journal file immediately, and activated only after the policy and
# exclusive thing association are in place. A rerun reuses the journalled
# certificate, so an interrupted run never leaves a second ACTIVE identity.

# Public-key fingerprints (sha256 of DER SubjectPublicKeyInfo)
csr_pubkey_sha()  { openssl req  -in "$1" -noout -pubkey | openssl pkey -pubin -outform DER | sha256sum | awk '{print $1}'; }
cert_pubkey_sha() { openssl x509 -in "$1" -noout -pubkey | openssl pkey -pubin -outform DER | sha256sum | awk '{print $1}'; }
csr_cn()          { openssl req -in "$1" -noout -subject -nameopt multiline | sed -n 's/^ *commonName *= *//p'; }
csr_valid()       { openssl req -in "$1" -noout -verify >/dev/null 2>&1; }

# Validate a CSR file for <thing>: well-formed, self-signature valid, CN = thing.
need_csr_for_thing() {
  local csr="$1" thing="$2" cn
  [ -f "$csr" ] || die "CSR $csr not found"
  csr_valid "$csr" || die "$csr is not a valid, self-signed CSR"
  cn="$(csr_cn "$csr")"
  [ "$cn" = "$thing" ] || die "CSR common name is '$cn', expected '$thing'"
}

none_to_empty() { local v="${1:-}"; [ "$v" = None ] && v=""; printf '%s' "$v"; }

thing_exists() { aws_maybe iot describe-thing --thing-name "$1" --query thingName --output text >/dev/null; }
thing_attr()   { none_to_empty "$(aws iot describe-thing --thing-name "$1" --query "attributes.$2" --output text)"; }
thing_groups() { none_to_empty "$(aws iot list-thing-groups-for-thing --thing-name "$1" --query 'thingGroups[].groupName' --output text)"; }
thing_principals() { none_to_empty "$(aws iot list-thing-principals --thing-name "$1" --query principals --output text)"; }
principal_things() { none_to_empty "$(aws iot list-principal-things --principal "$1" --query things --output text)"; }
cert_id()      { printf '%s' "${1##*/}"; }
cert_status()  { aws iot describe-certificate --certificate-id "$(cert_id "$1")" --query certificateDescription.status --output text; }
cert_pem()     { aws iot describe-certificate --certificate-id "$(cert_id "$1")" --query certificateDescription.certificatePem --output text > "$2"; }
cert_policies() { none_to_empty "$(aws iot list-attached-policies --target "$1" --query 'policies[].policyName' --output text)"; }
core_device_status() {
  local s rc
  s="$(aws_maybe greengrassv2 get-core-device --core-device-thing-name "$1" --query status --output text)" && rc=0 || rc=$?
  case "$rc" in 0) printf '%s' "$s" ;; 3) printf 'NOT_REGISTERED' ;; *) exit 1 ;; esac
}

# words_equal "<space/tab separated list>" "<expected single word>"
only_word() { [ "$(wc -w <<<"$1")" -eq 1 ] && [ "$(tr -d '[:space:]' <<<"$1")" = "$2" ]; }

# issue_cert <thing> <csr> <journal-file> <pem-out>
# Prints the certificate ARN. Leaves the certificate ACTIVE, with the device
# policy attached and an exclusive association to <thing>.
issue_cert() {
  local thing="$1" csr="$2" journal="$3" pem="$4" arn
  if [ -s "$journal" ]; then
    arn="$(cat "$journal")"
    log "Resuming with journalled certificate $(cert_id "$arn")"
  else
    arn="$(aws iot create-certificate-from-csr --certificate-signing-request "file://$csr" \
            --query certificateArn --output text)" || die "create-certificate-from-csr failed"
    [[ "$arn" =~ ^arn:aws[a-z-]*:iot:[a-z0-9-]+:[0-9]{12}:cert/[0-9a-f]{64}$ ]] || die "unexpected certificate ARN '$arn'"
    echo "$arn" > "$journal"
    log "Created INACTIVE certificate $(cert_id "$arn")"
  fi
  cert_pem "$arn" "$pem" || die "cannot fetch certificate PEM"
  [ "$(cert_pubkey_sha "$pem")" = "$(csr_pubkey_sha "$csr")" ] \
    || die "certificate $(cert_id "$arn") does not match the CSR public key"
  aws iot attach-policy --policy-name "$DEVICE_POLICY" --target "$arn" >/dev/null || die "attach-policy failed"
  if ! grep -qF "$arn" <<<"$(thing_principals "$thing")"; then
    aws iot attach-thing-principal --thing-name "$thing" --principal "$arn" \
      --thing-principal-type EXCLUSIVE_THING >/dev/null || die "attach-thing-principal failed"
  fi
  only_word "$(principal_things "$arn")" "$thing" || die "certificate $(cert_id "$arn") is attached to other things"
  if [ "$(cert_status "$arn")" != ACTIVE ]; then
    aws iot update-certificate --certificate-id "$(cert_id "$arn")" --new-status ACTIVE >/dev/null || die "activation failed"
    log "Activated certificate $(cert_id "$arn")"
  fi
  printf '%s' "$arn"
}

# ------------------------------------------------------------------ rings and services
# Enrolled things only: approved and verified through iotctl enroll.
need_enrolled() {
  local thing="$1"
  need_thing "$thing"; load_env
  thing_exists "$thing" || die "$thing is not a registered thing"
  [ "$(thing_attr "$thing" enrollment)" = active ] || die "$thing has not completed enrollment (iotctl enroll verify $thing)"
}

# resolve_rings <thing>: check the thing's ring membership and set BASE_RING,
# SERVICE_RING and SERVICE (its service folder). Every device is in exactly one
# base ring and exactly one service ring (a device runs one service); any other
# group membership is refused.
resolve_rings() {
  local thing="$1" g base="" svc=""
  for g in $(thing_groups "$thing"); do
    valid_ring "$g" || die "$thing is in group '$g', which is not a fleet ring"
    if is_base_ring "$g"; then
      [ -z "$base" ] || die "$thing is in two base rings ($base, $g)"
      base="$g"
    else
      [ -z "$svc" ] || die "$thing is in two service rings ($svc, $g); a device runs exactly one service"
      svc="$g"
    fi
  done
  [ -n "$base" ] || die "$thing is in no base ring ($BASE_CANARY_RING or $BASE_PROD_RING)"
  [ -n "$svc" ] || die "$thing is in no service ring; every device runs exactly one service"
  BASE_RING="$base"; SERVICE_RING="$svc"; SERVICE="$(ring_service "$svc")"
}

# Every service DATA_PREFIX in the registry, one per line.
registry_data_prefixes() { fleetpy services | awk -F'\t' '$3 != "-" {print $3}'; }

# latest_upload <thing> <prefix> [<day>]: newest object time under <prefix>/thing=<thing>/[dt=<day>/], or empty
latest_upload() {
  local p="$2/thing=$1/"; [ -z "${3:-}" ] || p+="dt=$3/"
  none_to_empty "$(aws s3api list-objects-v2 --bucket "$DATA_BUCKET" --prefix "$p" \
    --query 'max_by(Contents, &LastModified).LastModified' --output text 2>/dev/null || true)"
}

# check_fresh_uploads <thing> <since-epoch> <ring>...: for each service ring whose
# service has a DATA_PREFIX, require an upload today newer than <since-epoch>.
# Logs each result; returns 1 if any is missing. Needs DATA_BUCKET.
check_fresh_uploads() {
  local thing="$1" since="$2" r svc data last fails=0 any=0; shift 2
  for r in "$@"; do
    svc="$(ring_service "$r")"; data="$(service_fact "$svc" DATA_PREFIX)"
    [ -n "$data" ] || continue
    any=1; last="$(latest_upload "$thing" "$data" "$(date -u +%F)")"
    if [ -n "$last" ] && [ "$(iso_to_epoch "$last")" -gt "$since" ]; then log "fresh $data upload at $last"
    else warn "no $data upload from $thing since $(date -u -d "@$since" +%FT%TZ) (latest today: ${last:-none})"; fails=1; fi
  done
  [ "$any" = 1 ] || log "no service on $thing uploads data; upload check skipped"
  return "$fails"
}
