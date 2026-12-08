#!/usr/bin/env bash
#
# Step 3.10: Audit and access alerts in the fleet account (one-time, by the administrator)
#
#   workstation/9_create_access-controls.sh --alert-email <address>
#
# Run with the fleet profile (the fleet member account), after workstation/setup-org.sh.
# Who may sign in, and with which permissions, is set in the management account
# by workstation/setup-org.sh (permission sets, service control policy, organization
# trail, Identity Center alerts). This step adds what the fleet account itself
# needs so that any elevated session in it is seen:
#
#   CloudTrail: the organization trail from workstation/setup-org.sh, or another
#     multi-region trail that is logging; else it creates iot-fleet-account-trail
#     (bucket iot-fleet-cloudtrail-<account>).
#   Alerts: SNS topic iot-fleet-access-alerts (email) and EventBridge rules for
#     AdministratorAccess or break-glass sessions in this account (whether
#     granted through TEAM or a standing assignment), and any root user
#     activity. Created in us-east-1 and AWS_REGION.
#
# The fleet's service control policy lets only an AdministratorAccess session
# change these rules, the topic and iot-fleet-account-trail.
# Safe to re-run: existing objects are kept and settings re-applied.
set -euo pipefail
cd "$(dirname "$0")" || exit 1
source lib/common.sh
source lib/access.sh
usage() { sed -n '3,5s/^# \{0,1\}//p' "$0"; exit 2; }
bootstrap_env
require_vars AWS_REGION ACCOUNT_ID

email=""
while [ $# -gt 0 ]; do
  case "$1" in --alert-email) email="${2:-}"; shift 2 ;; *) usage ;; esac
done
[[ "$email" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] \
  || die "--alert-email <address> is required: where security alerts are sent"

TRAIL=iot-fleet-account-trail TRAIL_BUCKET="iot-fleet-cloudtrail-${ACCOUNT_ID}"
P="$FLEET_STATE_DIR/build/policies" A="$FLEET_STATE_DIR/build/alerts"
KINDS=(elevated-session root)

# ---- render everything first (no AWS)
export AWS_REGION ACCOUNT_ID
mkdir -p "$P" "$A"
fleetpy render-policy trail-bucket --bucket "$TRAIL_BUCKET" --trail "$TRAIL" --out "$P/trail-bucket.json"
for k in "${KINDS[@]}"; do fleetpy render-alert "$k" --out "$A/$k.json"; done

AWSC=(aws)
require_member_account "$ACCOUNT_ID"
ensure_trail "$TRAIL" "$TRAIL_BUCKET" "$P/trail-bucket.json"
ensure_alerts "$email" "$A" "$P" "us-east-1 $AWS_REGION" "${KINDS[@]}"

log "Done. Confirm the subscription emails. After the management station works (Step 4.6), deploy TEAM and remove the standing AdministratorAccess assignment (docs/FIRST-TIME-SETUP.md, Part 5)."
