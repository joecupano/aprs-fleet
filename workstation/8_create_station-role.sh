#!/usr/bin/env bash
#
# 4.6 Management-station role (one-time, by the AWS account administrator)
#
# The station's iot-fleet service account is the only identity that operates
# the fleet; people never receive AWS credentials. This creates the role it
# uses, with the least-privilege policy build/policies/station.json, and lets
# the station obtain SHORT-LIVED credentials for it:
#
#   workstation/8_create_station-role.sh ec2
#       EC2 instance profile APRSFleetStationProfile; attach it to the station instance.
#   workstation/8_create_station-role.sh rolesanywhere <rolesanywhere-ca.pem>
#       On-premises VM: IAM Roles Anywhere trust anchor (the CA that
#       mgt-station/install.sh created, /etc/iot-fleet/rolesanywhere-ca.pem) and a
#       profile. Put the printed ARNs into station.env (RA_*).
#
# No access keys are created. Safe to re-run (updates the policy).
set -euo pipefail
# The CA file is relative to where you ran this, so resolve it before the cd.
if [ "${1:-}" = rolesanywhere ] && [ -f "${2:-}" ]; then set -- "$1" "$(cd "$(dirname "$2")" && pwd)/$(basename "$2")"; fi
cd "$(dirname "$0")" || exit 1
source lib/common.sh
bootstrap_env
require_vars AWS_REGION ACCOUNT_ID DATA_BUCKET ART_BUCKET DEVICE_POLICY
ROLE=APRSFleetStationRole
mode="${1:-}"
export AWS_REGION ACCOUNT_ID DATA_BUCKET ART_BUCKET DEVICE_POLICY
mkdir -p build/policies
fleetpy render-policy station --out build/policies/station.json

# SHA-256 fingerprint of a certificate given as PEM or as bare base64 on stdin
cert_fp() {
  local body; body="$(sed 's/-----[A-Z ]*-----//g' | tr -d ' \r\n')"
  [ -n "$body" ] || return 0
  printf -- '-----BEGIN CERTIFICATE-----\n%s\n-----END CERTIFICATE-----\n' "$(fold -w64 <<<"$body")" \
    | openssl x509 -noout -fingerprint -sha256 2>/dev/null | sed 's/.*=//'
}

case "$mode" in
  ec2)
    fleetpy render-policy station-trust-ec2 --out build/policies/station-trust.json ;;
  rolesanywhere)
    ca="${2:?usage: $0 rolesanywhere <rolesanywhere-ca.pem>}"
    [ -f "$ca" ] || die "$ca not found. Copy the management station's /etc/iot-fleet/rolesanywhere-ca.pem to this machine first (docs/FIRST-TIME-SETUP.md, step S6)"
    openssl x509 -in "$ca" -noout -ext basicConstraints 2>/dev/null | grep -q 'CA:TRUE' || die "$ca is not a CA certificate"
    cert_data="$(sed '/-----/d' "$ca" | tr -d '\n')"
    anchor="$(aws rolesanywhere list-trust-anchors --query "trustAnchors[?name=='aprs-fleet-station'].trustAnchorArn | [0]" --output text)"
    if [ -z "$anchor" ] || [ "$anchor" = None ]; then
      anchor="$(aws rolesanywhere create-trust-anchor --name aprs-fleet-station --enabled \
        --source "sourceType=CERTIFICATE_BUNDLE,sourceData={x509CertificateData=$cert_data}" \
        --query trustAnchor.trustAnchorArn --output text)"
    else
      # Re-running with a different CA (for example after rebuilding the management station)
      # must replace the trusted certificate, or the new station's credentials are refused.
      aws rolesanywhere update-trust-anchor --trust-anchor-id "${anchor##*/}" \
        --source "sourceType=CERTIFICATE_BUNDLE,sourceData={x509CertificateData=$cert_data}" >/dev/null
    fi
    # Verify: the anchor must now hold exactly this CA, and be enabled. A stale ca.pem
    # (for example from a previous management station) is the usual cause of
    # "AccessDeniedException: Untrusted signing certificate" on the station.
    # AWS may return the certificate as PEM (headers, other line wrapping), so compare
    # certificate fingerprints rather than text.
    want="$(cert_fp < "$ca")"
    have="$(aws rolesanywhere get-trust-anchor --trust-anchor-id "${anchor##*/}" \
      --query 'trustAnchor.source.sourceData.x509CertificateData' --output text | cert_fp)"
    [ -n "$want" ] && [ "$have" = "$want" ] \
      || die "trust anchor $anchor holds CA ${have:-<unreadable>}, expected $want (from $ca)"
    if [ "$(aws rolesanywhere get-trust-anchor --trust-anchor-id "${anchor##*/}" --query trustAnchor.enabled --output text)" != True ]; then
      aws rolesanywhere enable-trust-anchor --trust-anchor-id "${anchor##*/}" >/dev/null
      log "enabled trust anchor $anchor"
    fi
    log "trust anchor $anchor holds CA $want"
    log "compare with the fingerprint install.sh printed on the management station"
    fleetpy render-policy station-trust-rolesanywhere --trust-anchor-arn "$anchor" --out build/policies/station-trust.json ;;
  *) die "usage: $0 ec2 | rolesanywhere <rolesanywhere-ca.pem>" ;;
esac

if aws iam get-role --role-name "$ROLE" >/dev/null 2>&1; then
  aws iam update-assume-role-policy --role-name "$ROLE" --policy-document file://build/policies/station-trust.json
else
  aws iam create-role --role-name "$ROLE" --max-session-duration 3600 \
    --assume-role-policy-document file://build/policies/station-trust.json >/dev/null
fi
aws iam put-role-policy --role-name "$ROLE" --policy-name APRSFleetStation --policy-document file://build/policies/station.json

if [ "$mode" = ec2 ]; then
  aws iam get-instance-profile --instance-profile-name APRSFleetStationProfile >/dev/null 2>&1 \
    || aws iam create-instance-profile --instance-profile-name APRSFleetStationProfile >/dev/null
  aws iam add-role-to-instance-profile --instance-profile-name APRSFleetStationProfile --role-name "$ROLE" 2>/dev/null || true
  echo "Attach instance profile APRSFleetStationProfile to the station instance (IMDSv2 required)."
else
  profile="$(aws rolesanywhere list-profiles --query "profiles[?name=='aprs-fleet-station'].profileArn | [0]" --output text)"
  if [ -z "$profile" ] || [ "$profile" = None ]; then
    profile="$(aws rolesanywhere create-profile --name aprs-fleet-station --enabled --duration-seconds 3600 \
      --role-arns "arn:aws:iam::${ACCOUNT_ID}:role/${ROLE}" --query profile.profileArn --output text)"
  fi
  printf 'Add to station.env:\nRA_TRUST_ANCHOR_ARN=%s\nRA_PROFILE_ARN=%s\nRA_ROLE_ARN=arn:aws:iam::%s:role/%s\n' "$anchor" "$profile" "$ACCOUNT_ID" "$ROLE"
fi
