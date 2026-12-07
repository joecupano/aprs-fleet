#!/usr/bin/env bash
# One-off device actions through AWS IoT Jobs (mgt-station/ops/device.sh =
# iotctl device; lib/jobs.sh): job naming, documents, waiting, confirmation,
# production approval for ring-wide reboots. Fake AWS only.
source "$(dirname "$0")/lib.sh"
D="$REPO/mgt-station/ops/device.sh"
THING=edge-rpi-0000abcd

device_rules() {   # device_rules <final status> [extra rules, JSON, with trailing comma]
  rules <<EOF
[
 ${2:-}
 {"match": ["describe-thing", "--query thingName"], "stdout": "$THING"},
 {"match": ["describe-thing", "attributes.enrollment"], "stdout": "active"},
 {"match": ["create-job"], "stdout": "{}"},
 {"match": ["describe-job-execution", "detailsMap"], "stdout": "{\"drift\": \"none\", \"reboot_required\": \"no\", \"boot_id\": \"b2\", \"previous_boot_id\": \"b1\", \"reason\": \"agent said no\"}"},
 {"match": ["describe-job-execution", "execution.status"], "stdout": "QUEUED", "times": 2},
 {"match": ["describe-job-execution", "execution.status"], "stdout": "$1"},
 {"match": ["cancel-job"], "stdout": "{}"},
 {"match": ["list-job-executions-for-thing"], "stdout": "iotfleet-check-$THING-20261206T120000Z\tSUCCEEDED\t1.0\n6c9d8b8e-0000\tSUCCEEDED\t1.0"},
 {"match": ["describe-job", "--job-id"], "stdout": "IN_PROGRESS\tarn:aws:iot:us-east-1:111122223333:thinggroup/APRS-Canary\t3\t0\t1\t1"}
]
EOF
}
job_doc() { grep -F create-job "$FAKE_AWS_STATE/captures.idx" | tail -1 | cut -f1 | xargs -I{} cat "$FAKE_AWS_STATE/{}"; }

test_check_waits_and_prints_the_report() {
  device_rules SUCCEEDED
  run_ok "$D" check "$THING"
  assert_contains "$OUT" "drift:                 none"
  assert_contains "$OUT" "reboot_required:       no"
  assert_aws_count "create-job --job-id iotfleet-check-$THING-" 1
  assert_aws_count "--targets arn:aws:iot:us-east-1:111122223333:thing/$THING" 1
  assert_aws_count "--target-selection SNAPSHOT" 1
  assert_eq "$(job_doc)" '{"action": "check"}'
  assert_aws_count "describe-job-execution --job-id iotfleet-check-" 4     # 3 polls + details
  grep -qP "\tiotfleet-check-$THING-[0-9]{8}T[0-9]{6}Z\tcheck\t$THING\ttester$" "$FLEET_STATE_DIR/jobs/jobs.tsv" || fail "job not recorded"
}

test_failed_or_rejected_job_fails_with_the_reason() {
  device_rules REJECTED
  run_fail "$D" check "$THING"
  assert_contains "$OUT" "REJECTED agent said no"
}

test_offline_device_times_out_without_cancelling() {
  device_rules QUEUED
  run_fail "$D" check "$THING" --wait 0
  assert_contains "$OUT" "still QUEUED on $THING"
  assert_aws_count cancel-job 0
}

test_reboot_needs_confirmation_and_reports_new_boot() {
  device_rules SUCCEEDED
  run_fail "$D" reboot "$THING" </dev/null
  assert_contains "$OUT" "approval required: re-run with --confirm $THING:reboot"
  assert_aws_count create-job 0
  run_ok "$D" reboot "$THING" --confirm "$THING:reboot"
  assert_contains "$OUT" "$THING rebooted (b1 -> b2)"
  assert_eq "$(job_doc)" '{"action": "reboot"}'
}

test_ring_reboot_rolls_out_and_production_needs_approval() {
  device_rules SUCCEEDED
  run_fail "$D" reboot --ring APRS-Prod --confirm APRS-Prod:reboot
  assert_contains "$OUT" "needs --approve-production"
  assert_aws_count create-job 0
  run_ok "$D" reboot --ring APRS-Prod --approve-production --confirm APRS-Prod:reboot
  assert_aws_count "--targets arn:aws:iot:us-east-1:111122223333:thinggroup/APRS-Prod" 1
  assert_aws_count '"maximumPerMinute": 10' 1
  assert_aws_count '"thresholdPercentage": 20' 1
  assert_aws_count describe-job-execution 0           # does not wait
  run_fail "$D" reboot --ring NotARing --confirm NotARing:reboot
  assert_contains "$OUT" "invalid ring"
}

test_jobs_lists_only_fleet_jobs_and_job_shows_counts() {
  device_rules SUCCEEDED
  run_ok "$D" jobs "$THING"
  assert_contains "$OUT" "iotfleet-check-$THING-20261206T120000Z"
  assert_not_contains "$OUT" "6c9d8b8e"
  run_ok "$D" job "iotfleet-reboot-APRS-Canary-20261206T120000Z"
  assert_contains "$OUT" "succeeded: 3  failed: 0  queued: 1  in progress: 1"
}

test_cancel_and_input_validation() {
  device_rules SUCCEEDED
  local id="iotfleet-reboot-APRS-Canary-20261206T120000Z"
  run_fail "$D" cancel "$id" </dev/null
  assert_contains "$OUT" "--confirm $id:cancel"
  run_ok "$D" cancel "$id" --confirm "$id:cancel"
  assert_aws_count "cancel-job --job-id $id" 1
  : > "$FAKE_AWS_LOG"
  run_fail "$D" cancel '6c9d8b8e-greengrass;rm' --confirm x
  assert_contains "$OUT" "invalid job id"
  run_fail "$D" check 'edge-rpi-XYZ;id'
  assert_contains "$OUT" "invalid thing name"
  assert_no_aws
}

test_not_enrolled_device_is_refused() {
  device_rules SUCCEEDED '{"match": ["describe-thing", "attributes.enrollment"], "stdout": "pending"},'
  run_fail "$D" check "$THING"
  assert_contains "$OUT" "has not completed enrollment"
  assert_aws_count create-job 0
}

test_iotctl_dispatches_device() {
  grep -qE '^\s*device\)\s+run ops device' "$REPO/mgt-station/iotctl" || fail "iotctl does not dispatch 'device'"
}

run_tests
