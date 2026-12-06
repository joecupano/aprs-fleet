#!/usr/bin/env bash
#
# Organization-level access controls (one-time, management account)
#
#   workstation/setup-org.sh --alert-email <address> [--profile fleet-org] [--fleet-account <id>]
#
# Run on the administrator workstation after step 3 and before step 4, signed
# in to BOTH profiles: fleet (the fleet member account; env.sh) and fleet-org
# (the Organization's management account; workstation/2_configure_credentials.sh --org).
# After Part 4 you may hold no fleet-account access: pass --fleet-account <id>
# instead, and the fleet profile isn't used.
# Every change below is made in the management account:
#
#   Permission sets (IAM Identity Center), assigned to their GROUP on the fleet
#   account:
#     IoTFleetReadOnly   -> IoTFleetOperators   look at the fleet (8 h sessions)
#     IoTFleetBreakGlass -> IoTFleetBreakGlass  only STOP things while the station
#                                                 is down (1 h sessions)
#     Inline policies: build/policies/access-{readonly,breakglass}.json.
#   Service control policy IoTFleetGuardrails, attached to the fleet account:
#     only IoTFleetStationRole may deploy, publish components, issue
#     certificates, attach IoT policies, change rings, create jobs or open
#     tunnels; only AdministratorAccess may change the fleet's alerts and trail;
#     the account can't leave the Organization. Stop actions stay allowed.
#   CloudTrail: organization trail iot-fleet-org-trail (bucket
#     iot-fleet-org-cloudtrail-<management account>), unless one already logs.
#   Alerts: SNS topic iot-fleet-access-alerts (email) and EventBridge rules for
#     Identity Center changes, Organizations policy and delegated-administrator
#     changes, IoTFleetOrgAdministrator sessions and root user activity in the
#     management account. Created in us-east-1, the Identity Center region and
#     AWS_REGION.
#
# Needs, from the console first (docs/FIRST-TIME-SETUP.md, Step 2 prerequisites):
# the fleet member account and the groups IoTFleetAdmins, IoTFleetOperators,
# IoTFleetBreakGlass and IoTFleetApprovers. TEAM is deployed later (Part 4).
# Safe to re-run: existing objects are kept and policies re-applied. A re-run
# itself raises Identity Center and Organizations alerts.
set -euo pipefail
cd "$(dirname "$0")" || exit 1
source lib/common.sh
source lib/access.sh
usage() { sed -n '3,5s/^# \{0,1\}//p' "$0"; exit 2; }

email="" ORG_PROFILE="${ORG_PROFILE:-fleet-org}"
while [ $# -gt 0 ]; do
  case "$1" in
    --alert-email) email="${2:-}"; shift 2 ;;
    --profile) ORG_PROFILE="${2:-}"; shift 2 ;;
    --fleet-account)
      [[ "${2:-}" =~ ^[0-9]{12}$ ]] || die "--fleet-account needs a 12-digit account id"
      export ACCOUNT_ID="$2"; shift 2 ;;   # env.sh keeps a preset ACCOUNT_ID
    *) usage ;;
  esac
done
[[ "$email" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] \
  || die "--alert-email <address> is required: where security alerts are sent"
[ -n "$ORG_PROFILE" ] || usage
[ "${AWS_PROFILE:-fleet}" != "$ORG_PROFILE" ] \
  || die "AWS_PROFILE is $ORG_PROFILE: unset it (env.sh must resolve the fleet account through the fleet profile)"

bootstrap_env   # fleet values: ACCOUNT_ID is the fleet account
require_vars AWS_REGION ACCOUNT_ID DATA_BUCKET DEVICE_POLICY
FLEET="$ACCOUNT_ID"

GROUP_ADMINS=IoTFleetAdmins GROUP_OPS=IoTFleetOperators GROUP_BG=IoTFleetBreakGlass GROUP_APPROVERS=IoTFleetApprovers
SET_RO=IoTFleetReadOnly SET_BG=IoTFleetBreakGlass SCP_NAME=IoTFleetGuardrails
TRAIL=iot-fleet-org-trail
P="$FLEET_STATE_DIR/build/policies" A="$FLEET_STATE_DIR/build/org-alerts"
KINDS=(identity-center organization elevated-session root)

# ---- render the fleet-account documents first (no AWS)
export AWS_REGION ACCOUNT_ID DATA_BUCKET DEVICE_POLICY
mkdir -p "$P" "$A"
fleetpy render-policy access-readonly --out "$P/access-readonly.json"
fleetpy render-policy access-breakglass --out "$P/access-breakglass.json"
fleetpy render-policy fleet-scp --out "$P/fleet-scp.json"

AWSC=(aws --profile "$ORG_PROFILE")
org() { "${AWSC[@]}" "$@"; }

# ---- which accounts: the profile must be the management account, the fleet a member
MGMT="$(org sts get-caller-identity --query Account --output text)" \
  || die "cannot use the $ORG_PROFILE profile: run workstation/2_configure_credentials.sh --org (or aws sso login --profile $ORG_PROFILE)"
read -r ORG_ID MASTER <<<"$(org organizations describe-organization --query 'Organization.[Id,MasterAccountId]' --output text)"
[ "$MGMT" = "$MASTER" ] || die "the $ORG_PROFILE profile is signed in to $MGMT, not the management account $MASTER"
[ "$FLEET" != "$MGMT" ] || die "the fleet profile resolves to the management account; it must be the fleet member account"
[ "$(org organizations describe-account --account-id "$FLEET" --query Account.Status --output text 2>/dev/null)" = ACTIVE ] \
  || die "the fleet account $FLEET is not an active member of organization $ORG_ID"
log "organization $ORG_ID: management account $MGMT, fleet account $FLEET"

# management-account documents
TRAIL_BUCKET="iot-fleet-org-cloudtrail-${MGMT}"
ACCOUNT_ID="$MGMT" fleetpy render-policy trail-bucket --bucket "$TRAIL_BUCKET" --trail "$TRAIL" --org-id "$ORG_ID" \
  --out "$P/org-trail-bucket.json"
for k in "${KINDS[@]}"; do ACCOUNT_ID="$MGMT" fleetpy render-alert "$k" --out "$A/$k.json"; done

IDC="$(idc_region_of "$ORG_PROFILE")"
[[ "$IDC" =~ ^[a-z]{2}(-gov)?-[a-z]+-[0-9]$ ]] \
  || die "cannot tell the IAM Identity Center region from the $ORG_PROFILE profile; run with IDC_REGION=<region>"
sso() { org --region "$IDC" "$@"; }

# ---- Identity Center: check the console prerequisites before changing anything
read -r INSTANCE STORE <<<"$(sso sso-admin list-instances --query 'Instances[0].[InstanceArn,IdentityStoreId]' --output text)"
[[ "$INSTANCE" == arn:* && -n "${STORE:-}" ]] || die "no IAM Identity Center instance in $IDC"
group_id() {
  sso identitystore get-group-id --identity-store-id "$STORE" \
    --alternate-identifier "{\"UniqueAttribute\":{\"AttributePath\":\"displayName\",\"AttributeValue\":\"$1\"}}" \
    --query GroupId --output text 2>/dev/null || true
}
G_ADMINS="$(group_id "$GROUP_ADMINS")" G_OPS="$(group_id "$GROUP_OPS")" G_BG="$(group_id "$GROUP_BG")"
G_APPROVERS="$(group_id "$GROUP_APPROVERS")"
missing=""
for g in "$GROUP_ADMINS:$G_ADMINS" "$GROUP_OPS:$G_OPS" "$GROUP_BG:$G_BG" "$GROUP_APPROVERS:$G_APPROVERS"; do
  [ -n "${g#*:}" ] || missing+=" ${g%%:*}"
done
[ -z "$missing" ] || die "Identity Center group(s) missing:$missing. Create them in the IAM Identity Center console first (docs/FIRST-TIME-SETUP.md, Step 2 prerequisites)"

pset_arn() {   # pset_arn <name>: ARN of the permission set with that name, or nothing
  local a
  for a in $(sso sso-admin list-permission-sets --instance-arn "$INSTANCE" --query PermissionSets --output text); do
    [ "$a" != None ] || continue
    if [ "$(sso sso-admin describe-permission-set --instance-arn "$INSTANCE" --permission-set-arn "$a" \
            --query PermissionSet.Name --output text)" = "$1" ]; then echo "$a"; return; fi
  done
}
wait_status() {   # wait_status <describe-subcommand> <id-option> <request-id> <query>
  local i st
  for i in $(seq 1 60); do
    st="$(sso sso-admin "$1" --instance-arn "$INSTANCE" "$2" "$3" --query "$4" --output text)"
    case "$st" in SUCCEEDED) return 0 ;; FAILED) die "$1 $3 failed" ;; esac
    sleep "$FLEET_POLL_SLEEP"
  done
  die "$1 $3 still $st"
}
ensure_set() {   # ensure_set <name> <ISO duration> <description> <policy file> <group id>
  local name="$1" dur="$2" desc="$3" pol="$4" gid="$5" arn rid
  arn="$(pset_arn "$name")"
  if [ -z "$arn" ]; then
    arn="$(sso sso-admin create-permission-set --instance-arn "$INSTANCE" --name "$name" --description "$desc" \
            --session-duration "$dur" --query PermissionSet.PermissionSetArn --output text)"
    log "created permission set $name"
  else
    sso sso-admin update-permission-set --instance-arn "$INSTANCE" --permission-set-arn "$arn" \
      --description "$desc" --session-duration "$dur" >/dev/null
    log "permission set $name exists; settings re-applied"
  fi
  sso sso-admin put-inline-policy-to-permission-set --instance-arn "$INSTANCE" --permission-set-arn "$arn" \
    --inline-policy "file://$pol" >/dev/null
  if sso sso-admin list-account-assignments --instance-arn "$INSTANCE" --account-id "$FLEET" \
       --permission-set-arn "$arn" --query "AccountAssignments[?PrincipalType=='GROUP'].PrincipalId" --output text \
       | tr '\t' '\n' | grep -qxF "$gid"; then
    rid="$(sso sso-admin provision-permission-set --instance-arn "$INSTANCE" --permission-set-arn "$arn" \
            --target-type AWS_ACCOUNT --target-id "$FLEET" --query PermissionSetProvisioningStatus.RequestId --output text)"
    wait_status describe-permission-set-provisioning-status --provision-permission-set-request-id "$rid" PermissionSetProvisioningStatus.Status
    log "$name already assigned; updated policy provisioned"
  else
    rid="$(sso sso-admin create-account-assignment --instance-arn "$INSTANCE" --target-id "$FLEET" \
            --target-type AWS_ACCOUNT --permission-set-arn "$arn" --principal-type GROUP --principal-id "$gid" \
            --query AccountAssignmentCreationStatus.RequestId --output text)"
    wait_status describe-account-assignment-creation-status --account-assignment-creation-request-id "$rid" AccountAssignmentCreationStatus.Status
    log "assigned $name to its group on the fleet account"
  fi
}
ensure_set "$SET_RO" PT8H "IoT fleet: read-only views (IoT, Greengrass, fleet logs, APRS data, CloudTrail)" \
  "$P/access-readonly.json" "$G_OPS"
ensure_set "$SET_BG" PT1H "IoT fleet: emergency stop only (certificates, deployments, tunnels, station access)" \
  "$P/access-breakglass.json" "$G_BG"

# Report how AdministratorAccess is assigned. On the fleet account Part 4
# replaces the standing assignment with TEAM. It must not be provisioned to the
# management account: TEAM, as delegated administrator, can't manage a
# permission set that is (the management account uses IoTFleetOrgAdministrator).
admin="$(pset_arn AdministratorAccess)"
if [ -n "$admin" ]; then
  rows="$(sso sso-admin list-account-assignments --instance-arn "$INSTANCE" --account-id "$FLEET" \
           --permission-set-arn "$admin" --query 'AccountAssignments[].[PrincipalType,PrincipalId]' --output text)"
  if grep -q '^USER' <<<"$rows"; then
    warn "AdministratorAccess on the fleet account is assigned directly to a user. Assign it to the group $GROUP_ADMINS instead, so Part 4 can remove it in one step"
  fi
  if awk -v g="$G_ADMINS" '$1=="GROUP" && $2==g {f=1} END {exit !f}' <<<"$rows"; then
    log "AdministratorAccess on the fleet account is assigned to $GROUP_ADMINS (a standing assignment; Part 4 replaces it with TEAM)"
  fi
  if [ -n "$(sso sso-admin list-account-assignments --instance-arn "$INSTANCE" --account-id "$MGMT" \
               --permission-set-arn "$admin" --query 'AccountAssignments[].PrincipalId' --output text | grep -v '^None$')" ]; then
    warn "AdministratorAccess is assigned on the management account. TEAM can't manage a permission set provisioned there: use a separate IoTFleetOrgAdministrator set for the management account and remove this assignment (docs/FIRST-TIME-SETUP.md, Step 2 prerequisites)"
  fi
fi

# ---- service control policy on the fleet account
read -r ROOT_ID SCP_STATUS <<<"$(org organizations list-roots \
  --query 'Roots[0].[Id,PolicyTypes[?Type==`SERVICE_CONTROL_POLICY`].Status|[0]]' --output text)"
if [ "$SCP_STATUS" != ENABLED ]; then
  org organizations enable-policy-type --root-id "$ROOT_ID" --policy-type SERVICE_CONTROL_POLICY >/dev/null
  log "enabled service control policies in the Organization"
fi
SCP_ID="$(org organizations list-policies --filter SERVICE_CONTROL_POLICY \
  --query "Policies[?Name=='$SCP_NAME'].Id" --output text | grep -v '^None$' || true)"
if [ -z "$SCP_ID" ]; then
  SCP_ID="$(org organizations create-policy --type SERVICE_CONTROL_POLICY --name "$SCP_NAME" \
    --description "IoT fleet: only the station role starts things on Pis; audit stays on" \
    --content "file://$P/fleet-scp.json" --query Policy.PolicySummary.Id --output text)"
  log "created service control policy $SCP_NAME"
else
  org organizations update-policy --policy-id "$SCP_ID" --content "file://$P/fleet-scp.json" >/dev/null
  log "service control policy $SCP_NAME exists; content re-applied"
fi
if org organizations list-targets-for-policy --policy-id "$SCP_ID" --query 'Targets[].TargetId' --output text \
     | tr '\t' '\n' | grep -qxF "$FLEET"; then
  log "$SCP_NAME is attached to the fleet account"
else
  org organizations attach-policy --policy-id "$SCP_ID" --target-id "$FLEET"
  log "attached $SCP_NAME to the fleet account"
fi

# ---- organization trail (records every account, including the fleet and TEAM accounts)
org organizations enable-aws-service-access --service-principal cloudtrail.amazonaws.com
ACCOUNT_ID="$MGMT" ensure_trail "$TRAIL" "$TRAIL_BUCKET" "$P/org-trail-bucket.json" org

# ---- alerts in the management account
ACCOUNT_ID="$MGMT" ensure_alerts "$email" "$A" "$P" "us-east-1 $IDC $AWS_REGION" "${KINDS[@]}"

# ---- TEAM status (deployed in Part 4)
delegated="$(org organizations list-delegated-administrators --service-principal sso.amazonaws.com \
  --query 'DelegatedAdministrators[].Id' --output text 2>/dev/null | grep -v '^None$' || true)"
if [ -n "$delegated" ]; then
  log "IAM Identity Center delegated administrator (TEAM account): $delegated"
else
  log "no IAM Identity Center delegated administrator yet: TEAM is deployed in Part 4"
fi

log "Done. Confirm the subscription emails, then continue with step 4 (fleet profile)."
