#!/usr/bin/env bash
# Ring membership of enrolled devices (mgt-station/ops/rings.sh = iotctl rings):
# one base ring always, at most one ring per service, production needs approval.
source "$(dirname "$0")/lib.sh"
R="$REPO/mgt-station/ops/rings.sh"
THING=edge-nuc-0000abcd

rings_rules() {  # rings_rules <groups, tab separated> [enrollment]
  rules <<EOF
[
 {"match": ["describe-thing", "--query thingName"], "stdout": "$THING"},
 {"match": ["describe-thing", "attributes.enrollment"], "stdout": "${2:-active}"},
 {"match": ["describe-thing", "attributes.platform"], "stdout": "nuc"},
 {"match": ["describe-thing", "attributes.arch"], "stdout": "x86_64"},
 {"match": ["list-thing-groups-for-thing"], "stdout": "$1"},
 {"match": ["add-thing-to-thing-group"], "stdout": ""},
 {"match": ["remove-thing-from-thing-group"], "stdout": ""}
]
EOF
}
audit() { cat "$FLEET_STATE_DIR/enrollments/$THING/rings.tsv"; }

test_show_lists_base_and_services_read_only() {
  rings_rules 'Base-Canary\tAPRS-Prod'
  run_ok "$R" show "$THING"
  assert_contains "$OUT" "thing:    $THING (nuc, x86_64)"
  assert_contains "$OUT" "base:     Base-Canary"
  assert_contains "$OUT" "service:  APRS in APRS-Prod"
  rings_rules 'Base-Prod'
  run_ok "$R" show "$THING"
  assert_contains "$OUT" "services: none"
  assert_no_mutation
}

test_add_service_ring_is_audited() {
  rings_rules 'Base-Canary'
  run_fail "$R" add "$THING" APRS-Canary </dev/null
  assert_contains "$OUT" "approval required: re-run with --confirm $THING:add:APRS-Canary"
  assert_no_mutation
  run_ok "$R" add "$THING" APRS-Canary --confirm "$THING:add:APRS-Canary"
  assert_aws_count "add-thing-to-thing-group --thing-group-name APRS-Canary --thing-name $THING" 1
  assert_aws_count remove-thing-from-thing-group 0
  assert_contains "$(audit)" $'\tadd\tAPRS-Canary\t-\ttester'
}

test_promote_moves_within_the_service_add_first() {
  rings_rules 'Base-Canary\tAPRS-Canary'
  run_fail "$R" add "$THING" APRS-Prod --confirm "$THING:add:APRS-Prod"
  assert_contains "$OUT" "needs --approve-production"
  assert_no_aws
  run_ok "$R" add "$THING" APRS-Prod --approve-production --confirm "$THING:add:APRS-Prod"
  assert_contains "$OUT" "leaving APRS-Canary"
  local add rm
  add="$(grep -n 'add-thing-to-thing-group --thing-group-name APRS-Prod' "$FAKE_AWS_LOG" | cut -d: -f1)"
  rm="$(grep -n 'remove-thing-from-thing-group --thing-group-name APRS-Canary' "$FAKE_AWS_LOG" | cut -d: -f1)"
  [ -n "$add" ] && [ -n "$rm" ] && [ "$add" -lt "$rm" ] || fail "expected add before remove: $(cat "$FAKE_AWS_LOG")"
  assert_contains "$(audit)" $'\tadd\tAPRS-Prod\tAPRS-Canary\ttester'
}

test_base_ring_moves_but_is_never_removed() {
  rings_rules 'Base-Canary\tAPRS-Canary'
  run_ok "$R" add "$THING" Base-Prod --approve-production --confirm "$THING:add:Base-Prod"
  assert_aws_count "add-thing-to-thing-group --thing-group-name Base-Prod" 1
  assert_aws_count "remove-thing-from-thing-group --thing-group-name Base-Canary" 1
  : > "$FAKE_AWS_LOG"
  run_fail "$R" remove "$THING" Base-Canary --confirm "$THING:remove:Base-Canary"
  assert_contains "$OUT" "a base ring cannot be removed"
  assert_no_aws
}

test_remove_service_ring() {
  rings_rules 'Base-Canary\tAPRS-Canary'
  run_fail "$R" remove "$THING" APRS-Prod --confirm "$THING:remove:APRS-Prod"
  assert_contains "$OUT" "$THING is not in APRS-Prod"
  run_fail "$R" remove "$THING" APRS-Canary --confirm "$THING:remove:APRS-Prod"
  assert_contains "$OUT" "does not match"
  assert_no_mutation
  run_ok "$R" remove "$THING" APRS-Canary --confirm "$THING:remove:APRS-Canary"
  assert_contains "$OUT" "stops running APRS"
  assert_aws_count "remove-thing-from-thing-group --thing-group-name APRS-Canary" 1
  assert_aws_count add-thing-to-thing-group 0
  assert_contains "$(audit)" $'\tremove\tAPRS-Canary\t-\ttester'
}

test_refusals() {
  rings_rules 'Base-Canary\tAPRS-Canary'
  run_fail "$R" add "$THING" APRS-Canary --confirm "$THING:add:APRS-Canary"
  assert_contains "$OUT" "already in APRS-Canary"
  run_fail "$R" add "$THING" ADSB-Canary --confirm x
  assert_contains "$OUT" "invalid ring"
  run_fail "$R" add edge-rpi-XYZ APRS-Canary --confirm x
  assert_contains "$OUT" "invalid thing name"
  assert_no_mutation
  # not yet enrolled: membership is set by iotctl enroll approve
  rings_rules 'Base-Canary' pending
  run_fail "$R" add "$THING" APRS-Canary --confirm "$THING:add:APRS-Canary"
  assert_contains "$OUT" "has not completed enrollment"
  # a device in a group outside the fleet rings is not touched
  rings_rules 'Base-Canary\tLegacyGroup'
  run_fail "$R" add "$THING" APRS-Canary --confirm "$THING:add:APRS-Canary"
  assert_contains "$OUT" "which is not a fleet ring"
  assert_no_mutation
  assert_no_file "$FLEET_STATE_DIR/enrollments/$THING/rings.tsv"
}

test_iotctl_dispatches_rings() {
  grep -qE '^\s*rings\)\s+run ops rings' "$REPO/mgt-station/iotctl" || fail "iotctl does not dispatch 'rings'"
  grep -q 'iotctl rings show' "$REPO/mgt-station/iotctl" || fail "iotctl usage lacks rings"
}

run_tests
