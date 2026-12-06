#!/usr/bin/env bash
# workstation/setup-org.sh: permission sets, the fleet SCP, the organization trail and
# management-account alerts, against the fake AWS CLI. Fleet account
# 111122223333 (fixture env.sh), management account 444455556666.
source "$(dirname "$0")/lib.sh"
ORG="$REPO/workstation/setup-org.sh"
EMAIL=alerts@example.com
MGMT=444455556666
TOPIC=arn:aws:sns:us-east-1:$MGMT:aprs-access-alerts

# $1: rules for the parts that differ; common answers follow
org_rules() {
  local extra="$1"
  rules <<EOF
[ $extra
  {"match": ["--profile aprs-org", "sts get-caller-identity"], "stdout": "$MGMT"},
  {"match": ["organizations describe-organization"], "stdout": "o-abcdefghij\t$MGMT"},
  {"match": ["organizations describe-account", "111122223333"], "stdout": "ACTIVE"},
  {"match": ["sso-admin list-instances"], "stdout": "arn:aws:sso:::instance/ssoins-1\td-1234567890"},
  {"match": ["get-group-id", "APRSFleetAdmins"], "stdout": "g-admins"},
  {"match": ["get-group-id", "APRSFleetOperators"], "stdout": "g-ops"},
  {"match": ["get-group-id", "APRSFleetApprovers"], "stdout": "g-appr"},
  {"match": ["list-permission-sets"], "when": ["ro", "bg"], "stdout": "arn:ps-admin\tarn:ps-ro\tarn:ps-bg"},
  {"match": ["list-permission-sets"], "when": ["ro"], "stdout": "arn:ps-admin\tarn:ps-ro"},
  {"match": ["list-permission-sets"], "stdout": "arn:ps-admin"},
  {"match": ["describe-permission-set ", "arn:ps-admin"], "stdout": "AdministratorAccess"},
  {"match": ["describe-permission-set ", "arn:ps-ro"], "stdout": "APRSFleetReadOnly"},
  {"match": ["describe-permission-set ", "arn:ps-bg"], "stdout": "APRSFleetBreakGlass"},
  {"match": ["create-permission-set", "APRSFleetReadOnly"], "stdout": "arn:ps-ro", "set": ["ro"]},
  {"match": ["create-permission-set", "APRSFleetBreakGlass"], "stdout": "arn:ps-bg", "set": ["bg"]},
  {"match": ["update-permission-set"], "stdout": "{}"},
  {"match": ["put-inline-policy-to-permission-set"], "stdout": "{}"},
  {"match": ["create-account-assignment"], "stdout": "req-a"},
  {"match": ["describe-account-assignment-creation-status"], "stdout": "SUCCEEDED"},
  {"match": ["describe-permission-set-provisioning-status"], "stdout": "SUCCEEDED"},
  {"match": ["provision-permission-set"], "stdout": "req-p"},
  {"match": ["organizations enable-policy-type"], "stdout": "{}"},
  {"match": ["organizations create-policy"], "stdout": "p-scp1"},
  {"match": ["organizations update-policy"], "stdout": "{}"},
  {"match": ["organizations attach-policy"], "stdout": ""},
  {"match": ["organizations enable-aws-service-access"], "stdout": ""},
  {"match": ["s3api head-bucket"], "exit": 254, "stderr": "Not Found"},
  {"match": ["s3api "], "stdout": ""},
  {"match": ["cloudtrail describe-trails", "--trail-name-list"], "stdout": "None"},
  {"match": ["cloudtrail create-trail"], "stdout": "{}"},
  {"match": ["cloudtrail start-logging"], "stdout": ""},
  {"match": ["sns create-topic"], "stdout": "$TOPIC"},
  {"match": ["sns set-topic-attributes"], "stdout": ""},
  {"match": ["sns subscribe"], "stdout": "pending confirmation"},
  {"match": ["events put-rule"], "stdout": "{}"},
  {"match": ["events put-targets"], "stdout": "{}"}
]
EOF
}
first_run_rules() {
  org_rules '
  {"match": ["get-group-id", "APRSFleetBreakGlass"], "stdout": "g-bg"},
  {"match": ["list-account-assignments", "arn:ps-admin", "111122223333"], "stdout": "GROUP\tg-admins"},
  {"match": ["list-account-assignments"], "stdout": ""},
  {"match": ["organizations list-roots"], "stdout": "r-root\tNone"},
  {"match": ["organizations list-policies"], "stdout": ""},
  {"match": ["organizations list-targets-for-policy"], "stdout": ""},
  {"match": ["cloudtrail describe-trails"], "stdout": ""},
  {"match": ["sns list-subscriptions-by-topic"], "stdout": ""},
  {"match": ["list-delegated-administrators"], "stdout": ""},'
}
run_org() { IDC_REGION=us-east-1 "$ORG" "$@"; }

test_first_run_sets_access_scp_trail_and_alerts() {
  first_run_rules
  run_ok run_org --alert-email "$EMAIL"
  assert_contains "$OUT" "management account $MGMT, fleet account 111122223333"
  assert_contains "$OUT" "AdministratorAccess on the fleet account is assigned to APRSFleetAdmins"
  assert_not_contains "$OUT" "assigned on the management account"
  assert_contains "$OUT" "TEAM is deployed in Part 4"
  # every call goes to the management account profile
  ! grep -v -- '--profile aprs-org' "$FAKE_AWS_LOG" | grep -q . || fail "a call without --profile aprs-org"
  # permission sets: assigned to their groups on the FLEET account, never to users or AdministratorAccess
  aws_calls | grep -q -- "--name APRSFleetReadOnly .*--session-duration PT8H" || fail "read-only session length"
  aws_calls | grep -q -- "--name APRSFleetBreakGlass .*--session-duration PT1H" || fail "break-glass session length"
  aws_calls | grep -q -- "create-account-assignment .*--target-id 111122223333 .*--permission-set-arn arn:ps-ro --principal-type GROUP --principal-id g-ops" || fail "ro assignment"
  aws_calls | grep -q -- "create-account-assignment .*--target-id 111122223333 .*--permission-set-arn arn:ps-bg --principal-type GROUP --principal-id g-bg" || fail "bg assignment"
  ! aws_calls | grep -q -- "create-account-assignment .*arn:ps-admin" || fail "touched AdministratorAccess"
  ! aws_calls | grep -q -- "create-account-assignment .*$MGMT" || fail "assigned on the management account"
  local cap; cap="$(grep -m1 'put-inline-policy-to-permission-set.*arn:ps-ro' "$FAKE_AWS_STATE/captures.idx" | cut -f1)"
  run_ok python3 -I "$REPO/mgt-station/lib/fleetlib.py" json-equal "$FAKE_AWS_STATE/$cap" "$APRS_STATE_DIR/build/policies/access-readonly.json"
  # SCP: policy type enabled, created from the rendered file, attached to the fleet account only
  assert_aws_count "organizations enable-policy-type --root-id r-root --policy-type SERVICE_CONTROL_POLICY" 1
  assert_aws_count "organizations create-policy --type SERVICE_CONTROL_POLICY --name APRSFleetGuardrails" 1
  assert_aws_count "organizations attach-policy --policy-id p-scp1 --target-id 111122223333" 1
  assert_aws_count "organizations attach-policy" 1
  cap="$(grep -m1 'organizations create-policy' "$FAKE_AWS_STATE/captures.idx" | cut -f1)"
  run_ok python3 -I "$REPO/mgt-station/lib/fleetlib.py" json-equal "$FAKE_AWS_STATE/$cap" "$APRS_STATE_DIR/build/policies/fleet-scp.json"
  # organization trail in the management account
  assert_aws_count "cloudtrail create-trail --name aprs-org-trail --s3-bucket-name aprs-org-cloudtrail-$MGMT --is-multi-region-trail --include-global-service-events --enable-log-file-validation --is-organization-trail" 1
  grep -q "AWSLogs/o-abcdefghij/\*" "$APRS_STATE_DIR/build/policies/org-trail-bucket.json" || fail "org trail bucket policy"
  grep -q "trail/aprs-org-trail" "$APRS_STATE_DIR/build/policies/org-trail-bucket.json" || fail "org trail source"
  grep -q ":$MGMT:trail" "$APRS_STATE_DIR/build/policies/org-trail-bucket.json" || fail "org trail account"
  # alerts in the management account; the topic policy names that account
  assert_aws_count "events put-rule" 4
  local r; for r in identity-center organization elevated-session root; do assert_aws_count "put-rule --name aprs-access-$r " 1; done
  grep -q "arn:aws:events:us-east-1:$MGMT:rule/aprs-access-\*" "$APRS_STATE_DIR/build/policies/alert-topic-us-east-1.json" \
    || fail "topic policy account"
  ! aws_calls | grep -q ' iam ' || fail "IAM changed"
}

test_rerun_keeps_existing_objects() {
  touch "$FAKE_AWS_STATE/flag-ro" "$FAKE_AWS_STATE/flag-bg"
  org_rules '
  {"match": ["get-group-id", "APRSFleetBreakGlass"], "stdout": "g-bg"},
  {"match": ["list-account-assignments", "arn:ps-admin", "111122223333"], "stdout": "USER\tu-alice"},
  {"match": ["list-account-assignments", "arn:ps-admin"], "stdout": "u-bob"},
  {"match": ["list-account-assignments", "arn:ps-ro"], "stdout": "g-ops"},
  {"match": ["list-account-assignments", "arn:ps-bg"], "stdout": "g-bg"},
  {"match": ["organizations list-roots"], "stdout": "r-root\tENABLED"},
  {"match": ["organizations list-policies"], "stdout": "p-scp1"},
  {"match": ["organizations list-targets-for-policy"], "stdout": "111122223333"},
  {"match": ["cloudtrail describe-trails"], "stdout": "arn:aws:cloudtrail:us-east-1:444455556666:trail/aprs-org-trail\tTrue"},
  {"match": ["sns list-subscriptions-by-topic"], "stdout": "alerts@example.com"},
  {"match": ["list-delegated-administrators"], "stdout": "777788889999"},'
  run_ok run_org --alert-email "$EMAIL"
  assert_aws_count "create-permission-set" 0
  assert_aws_count "create-account-assignment" 0
  assert_aws_count "sso-admin provision-permission-set" 2
  assert_aws_count "organizations enable-policy-type" 0
  assert_aws_count "organizations create-policy" 0
  assert_aws_count "organizations update-policy --policy-id p-scp1" 1
  assert_aws_count "organizations attach-policy" 0
  assert_aws_count "sns subscribe" 0
  assert_contains "$OUT" "assigned directly to a user"
  assert_contains "$OUT" "AdministratorAccess is assigned on the management account"
  assert_contains "$OUT" "delegated administrator (TEAM account): 777788889999"
}

test_refuses_when_the_org_profile_is_not_the_management_account() {
  first_run_rules
  sed -i "s/\"stdout\": \"$MGMT\"}/\"stdout\": \"555566667777\"}/" "$FAKE_AWS_RULES"
  run_fail run_org --alert-email "$EMAIL"
  assert_contains "$OUT" "not the management account $MGMT"
  assert_no_mutation
}

test_refuses_when_the_fleet_is_the_management_account() {
  first_run_rules
  sed "s/^export ACCOUNT_ID=.*/export ACCOUNT_ID=$MGMT/" "$APRS_ENV_FILE" > "$T/env.sh"
  run_fail env APRS_ENV_FILE="$T/env.sh" IDC_REGION=us-east-1 "$ORG" --alert-email "$EMAIL"
  assert_contains "$OUT" "must be the fleet member account"
  assert_no_mutation
}

test_refuses_a_fleet_account_outside_the_organization() {
  first_run_rules
  sed -i 's/"stdout": "ACTIVE"/"exit": 254, "stderr": "AccountNotFoundException"/' "$FAKE_AWS_RULES"
  run_fail run_org --alert-email "$EMAIL"
  assert_contains "$OUT" "is not an active member"
  assert_no_mutation
}

test_missing_groups_stop_before_any_change() {
  org_rules '
  {"match": ["get-group-id", "APRSFleetBreakGlass"], "exit": 254, "stderr": "ResourceNotFoundException"},'
  sed -i 's/{"match": \["get-group-id", "APRSFleetApprovers"\], "stdout": "g-appr"},//' "$FAKE_AWS_RULES"
  run_fail run_org --alert-email "$EMAIL"
  assert_contains "$OUT" "group(s) missing: APRSFleetBreakGlass APRSFleetApprovers"
  assert_no_mutation
}

test_fleet_account_option_avoids_the_aprs_profile() {
  first_run_rules
  # like the real env.sh: ACCOUNT_ID is looked up only when not already set
  sed 's/^export ACCOUNT_ID=.*/export ACCOUNT_ID=${ACCOUNT_ID:-$(aws sts get-caller-identity --query Account --output text)}/' \
    "$APRS_ENV_FILE" > "$T/env.sh"
  run_ok env APRS_ENV_FILE="$T/env.sh" IDC_REGION=us-east-1 "$ORG" --alert-email "$EMAIL" --fleet-account 111122223333
  assert_contains "$OUT" "fleet account 111122223333"
  ! grep -v -- '--profile aprs-org' "$FAKE_AWS_LOG" | grep -q . || fail "used the aprs profile"
  run_fail "$ORG" --alert-email "$EMAIL" --fleet-account 12345
  assert_contains "$OUT" "12-digit"
}

test_requires_email_and_a_separate_profile() {
  run_fail "$ORG"; assert_contains "$OUT" "--alert-email"
  run_fail env AWS_PROFILE=aprs-org "$ORG" --alert-email "$EMAIL"
  assert_contains "$OUT" "unset it"
  assert_no_aws
}

test_region_is_read_from_the_org_profile() {
  first_run_rules
  printf '[profile aprs-org]\nsso_session = aprs\n\n[sso-session aprs]\nsso_region = us-east-1\n' > "$T/config"
  run_ok env AWS_CONFIG_FILE="$T/config" "$ORG" --alert-email "$EMAIL"
  aws_calls | grep -q -- "--profile aprs-org --region us-east-1 sso-admin list-instances" || fail "Identity Center region not used"
}

run_tests
