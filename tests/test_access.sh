#!/usr/bin/env bash
# Step 3.10 (workstation/9_create_access-controls.sh): CloudTrail and access alerts in the
# fleet member account, against the fake AWS CLI.
source "$(dirname "$0")/lib.sh"
S9="$REPO/workstation/9_create_access-controls.sh"
EMAIL=alerts@example.com
TOPIC=arn:aws:sns:us-east-1:111122223333:iot-fleet-access-alerts

# $1: rules for the parts that differ; common S3 / CloudTrail / SNS answers follow
access_rules() {
  local extra="$1"
  rules <<EOF
[ $extra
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
MEMBER='{"match": ["organizations describe-organization"], "stdout": "999988887777"},'

test_first_run_creates_trail_and_alerts() {
  access_rules "$MEMBER"'
  {"match": ["cloudtrail describe-trails"], "stdout": ""},
  {"match": ["sns list-subscriptions-by-topic"], "stdout": ""},'
  run_ok "$S9" --alert-email "$EMAIL"
  assert_contains "$OUT" "confirm the subscription email"
  assert_aws_count "cloudtrail create-trail --name iot-fleet-account-trail --s3-bucket-name iot-fleet-cloudtrail-111122223333 --is-multi-region-trail" 1
  assert_aws_count "--is-organization-trail" 0
  assert_aws_count "cloudtrail start-logging" 1
  # one region: us-east-1 is also AWS_REGION
  assert_aws_count "sns create-topic" 1
  assert_aws_count "sns subscribe --topic-arn $TOPIC --protocol email --notification-endpoint $EMAIL" 1
  assert_aws_count "events put-rule" 2
  local r; for r in elevated-session root; do assert_aws_count "put-rule --name iot-fleet-access-$r " 1; done
  # people's access is set in the management account (workstation/setup-org.sh), not here
  ! aws_calls | grep -qE '^(iam|sso-admin|identitystore|organizations (create|attach|update))' || fail "changed access here"
  local cap; cap="$(grep -m1 'put-rule --name iot-fleet-access-elevated-session' "$FAKE_AWS_STATE/captures.idx" | cut -f1)"
  grep -q 'arn:aws:iam::111122223333:role/aws-reserved/sso.amazonaws.com/\*AWSReservedSSO_AdministratorAccess_\*' \
    "$FAKE_AWS_STATE/$cap" || fail "elevated-session pattern not for the fleet account"
}

test_uses_the_organization_trail_and_keeps_subscriptions() {
  access_rules "$MEMBER"'
  {"match": ["cloudtrail describe-trails"], "stdout": "arn:aws:cloudtrail:us-east-1:999988887777:trail/iot-fleet-org-trail\tTrue"},
  {"match": ["sns list-subscriptions-by-topic"], "stdout": "alerts@example.com"},'
  run_ok "$S9" --alert-email "$EMAIL"
  assert_contains "$OUT" "using the organization trail iot-fleet-org-trail"
  assert_aws_count "cloudtrail create-trail" 0
  assert_aws_count "cloudtrail get-trail-status" 0
  assert_aws_count "s3api create-bucket" 0
  assert_aws_count "sns subscribe" 0
}

test_uses_another_logging_trail() {
  access_rules "$MEMBER"'
  {"match": ["cloudtrail describe-trails"], "stdout": "arn:aws:cloudtrail:us-east-1:111122223333:trail/other\tFalse"},
  {"match": ["cloudtrail get-trail-status"], "stdout": "True"},
  {"match": ["sns list-subscriptions-by-topic"], "stdout": ""},'
  run_ok "$S9" --alert-email "$EMAIL"
  assert_contains "$OUT" "using the existing multi-region trail other"
  assert_aws_count "cloudtrail create-trail" 0
}

test_refuses_the_management_account() {
  access_rules '{"match": ["organizations describe-organization"], "stdout": "111122223333"},'
  run_fail "$S9" --alert-email "$EMAIL"
  assert_contains "$OUT" "is the Organization's management account"
  assert_no_mutation
}

test_refuses_an_account_outside_an_organization() {
  access_rules '{"match": ["organizations describe-organization"], "exit": 254, "stderr": "AWSOrganizationsNotInUseException"},'
  run_fail "$S9" --alert-email "$EMAIL"
  assert_contains "$OUT" "is not in an AWS Organization"
  assert_no_mutation
}

test_requires_email() {
  run_fail "$S9"; assert_contains "$OUT" "--alert-email"
  run_fail "$S9" --alert-email not-an-address; assert_contains "$OUT" "--alert-email"
  assert_no_aws
}

run_tests
