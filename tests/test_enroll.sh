#!/usr/bin/env bash
# Station-side enrollment (mgt-station/ops/enroll.sh = iotctl enroll): approve a queued
# first-boot request with fake AWS, collisions, rings, retries, host-key pinning.
source "$(dirname "$0")/lib.sh"
E="$REPO/mgt-station/ops/enroll.sh"
THING=edge-rpi-0000abcd
RINGS=(--base Base-Canary --service APRS-Canary); CSV=Base-Canary,APRS-Canary
PI_OS='{"id": "ubuntu", "version_id": "24.04", "arch": "aarch64", "platform": "rpi4"}'
ARN="arn:aws:iot:us-east-1:111122223333:cert/$(printf 'a%.0s' {1..64})"

# Queue a first-boot request exactly as the Pi would send it (via enrollsvc).
queue_request() {  # queue_request <cn> [thing-claimed] [os json]
  local cn="$1" claimed="${2:-$1}" os="${3:-$PI_OS}" d="$T/id"
  mkdir -p "$d"
  openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$d/key.pem" \
    -subj "/CN=$cn" -out "$d/device.csr" 2>/dev/null
  [ -f "$T/hostkey.pub" ] || ssh-keygen -q -t ed25519 -N '' -C '' -f "$T/hostkey"
  [ -f "$T/ca.key" ] || openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$T/ca.key" \
    -subj "/CN=Test CA" -days 2 -out "$T/ca.pem" 2>/dev/null
  openssl x509 -req -in "$d/device.csr" -CA "$T/ca.pem" -CAkey "$T/ca.key" -CAcreateserial -days 2 -out "$d/cert.pem" 2>/dev/null
  TOKEN="$(python3 -I "$REPO/mgt-station/lib/enrollsvc.py" token-create --note bench 2>/dev/null | cut -d. -f1)"
  python3 -I - "$REPO/mgt-station/lib" "$TOKEN" "$claimed" "$d/device.csr" "$T/hostkey.pub" "$os" <<'PY' 2>/dev/null
import json, sys
sys.path.insert(0, sys.argv[1])
import enrollsvc
tid, thing, csr, hk, os = sys.argv[2:7]
print(enrollsvc.handle_message(tid, json.dumps({"v": 1, "thing": thing, "csr": open(csr).read(),
      "ssh_host_key": open(hk).read().strip(), "os": json.loads(os)}).encode()), file=sys.stderr)
PY

}

approve_rules() {  # approve_rules [extra rules prepended]
  rules <<EOF
[ ${1:-}
 {"match": ["describe-thing", "--query thingName"], "unless": ["thing"], $NF},
 {"match": ["describe-thing", "--query thingName"], "when": ["thing"], "stdout": "$THING"},
 {"match": ["describe-thing", "attributes.enrollment"], "stdout": "pending"},
 {"match": ["describe-thing", "attributes.platform"], "stdout": "rpi4"},
 {"match": ["describe-thing", "attributes.arch"], "stdout": "aarch64"},
 {"match": ["describe-thing", "attributes.csrsha256"], "stdout": "$(sha256sum "$T/id/device.csr" | cut -d' ' -f1)"},
 {"match": ["create-thing"], "set": ["thing"], "stdout": ""},
 {"match": ["list-thing-groups-for-thing"], "when": ["group"], "stdout": "Base-Canary\\tAPRS-Canary"},
 {"match": ["list-thing-groups-for-thing"], "stdout": ""},
 {"match": ["add-thing-to-thing-group"], "set": ["group"], "stdout": ""},
 {"match": ["create-certificate-from-csr"], "set": ["cert"], "stdout": "$ARN"},
 {"match": ["describe-certificate", "certificatePem"], "stdout_file": "$T/id/cert.pem"},
 {"match": ["describe-certificate", "status"], "when": ["active"], "stdout": "ACTIVE"},
 {"match": ["describe-certificate", "status"], "stdout": "INACTIVE"},
 {"match": ["attach-policy"], "stdout": ""},
 {"match": ["list-thing-principals"], "when": ["attached"], "stdout": "$ARN"},
 {"match": ["list-thing-principals"], "stdout": "None"},
 {"match": ["attach-thing-principal", "EXCLUSIVE_THING"], "set": ["attached"], "stdout": ""},
 {"match": ["list-principal-things"], "stdout": "$THING"},
 {"match": ["update-certificate", "ACTIVE"], "set": ["active"], "stdout": ""},
 {"match": ["list-attached-policies"], "stdout": "IoTFleetCoreDevicePolicy"},
 {"match": ["get-core-device"], "stdout": "HEALTHY"},
 {"match": ["update-thing"], "stdout": ""}
]
EOF
}
entry_status() { python3 -I "$REPO/mgt-station/lib/enrollsvc.py" queue-show "$1" 2>/dev/null | python3 -c 'import json,sys;print(json.load(sys.stdin)["status"])'; }

test_queue_lists_pending_requests_without_aws() {
  queue_request "$THING"
  run_ok "$E" queue
  assert_contains "$OUT" "$THING"
  assert_contains "$OUT" "pending"
  assert_contains "$OUT" "SHA256:"
  run_ok "$E" show "$THING"
  assert_contains "$OUT" "\"token_created_by\": \"tester\""
  assert_no_aws
}

test_approved_request_issues_certificate_and_releases_it() {
  queue_request "$THING"; approve_rules
  run_ok "$E" approve "$THING" "${RINGS[@]}" --confirm "$THING:$CSV"
  assert_contains "$OUT" "token:        $TOKEN (created by tester, note: bench)"
  assert_aws_count create-certificate-from-csr 1
  assert_aws_count "attach-thing-principal" 1
  grep -F 'create-thing' "$FAKE_AWS_LOG" | grep -qF '\"approvedBy\":\"tester\"' || grep -F 'create-thing' "$FAKE_AWS_LOG" | grep -qF '"approvedBy":"tester"' || fail "approvedBy not recorded"
  local last; last="$(grep -nE 'add-thing-to-thing-group|attach-policy|attach-thing-principal|update-certificate' "$FAKE_AWS_LOG" | tail -1)"
  assert_contains "$last" "update-certificate"                 # activation is last
  grep -q "^$THING ssh-ed25519 " "$FLEET_STATE_DIR/ssh/known_hosts" || fail "host key not pinned"
  grep -qx 'APPROVED_BY=tester' "$FLEET_STATE_DIR/enrollments/$THING/approval.env"
  assert_eq "$(entry_status "$THING")" approved                 # the Pi can now fetch it
  ! grep -rq "PRIVATE KEY" "$FLEET_STATE_DIR" || fail "private key material on the station"
  run_ok "$E" verify "$THING"
  assert_contains "$OUT" "SUCCESS: $THING enrolled into APRS-Canary,Base-Canary (verified by tester)"
}

test_verify_does_not_record_success_when_unhealthy() {
  queue_request "$THING"; approve_rules
  run_ok "$E" approve "$THING" "${RINGS[@]}" --confirm "$THING:$CSV"
  sed -i 's/"stdout": "HEALTHY"/"stdout": "UNHEALTHY"/' "$FAKE_AWS_RULES"
  run_fail "$E" verify "$THING"
  assert_no_file "$FLEET_STATE_DIR/enrollments/$THING/enrolled.json"
  assert_aws_count update-thing 0
}

test_duplicate_identity_is_refused() {
  queue_request "$THING"
  rules <<EOF
[
 {"match": ["describe-thing", "--query thingName"], "stdout": "$THING"},
 {"match": ["describe-thing", "attributes.enrollment"], "stdout": "active"},
 {"match": ["describe-thing", "attributes.csrsha256"], "stdout": "None"}
]
EOF
  run_fail "$E" approve "$THING" "${RINGS[@]}" --confirm "$THING:$CSV"
  assert_contains "$OUT" "Refusing to replace an existing identity"
  assert_no_mutation
  assert_eq "$(entry_status "$THING")" pending
}

test_existing_group_association_is_not_changed() {
  queue_request "$THING"
  approve_rules '{"match": ["attach-thing-principal"], "times": 1, "stderr": "Connection reset", "exit": 255},'
  run_fail "$E" approve "$THING" "${RINGS[@]}" --confirm "$THING:$CSV"
  # someone put the half-enrolled thing into another ring meanwhile
  python3 -I - "$FAKE_AWS_RULES" <<'EOF'
import json, sys
r = json.load(open(sys.argv[1])); r.insert(0, {"match": ["list-thing-groups-for-thing"], "stdout": "Base-Prod"})
json.dump(r, open(sys.argv[1], "w"))
EOF
  : > "$FAKE_AWS_LOG"
  run_fail "$E" approve "$THING" "${RINGS[@]}" --confirm "$THING:$CSV"
  assert_contains "$OUT" "already in group Base-Prod, which is not one of the approved rings"
  assert_no_mutation
}

test_invalid_or_unauthorized_ring_is_refused() {
  queue_request "$THING"
  run_fail "$E" approve "$THING" --base Base-Canary --service APRS-Ring2 --confirm x
  assert_contains "$OUT" "invalid ring"
  run_fail "$E" approve "$THING" --base Base-Prod --confirm "$THING:Base-Prod"
  assert_contains "$OUT" "not authorized without --approve-production"
  run_fail "$E" approve "$THING" --base Base-Canary --service APRS-Prod --confirm x
  assert_contains "$OUT" "not authorized without --approve-production"
  run_fail "$E" approve 'edge-rpi-XYZ;id' --base Base-Canary --confirm x
  assert_no_aws
}

test_unknown_rejected_or_conflicting_requests_cannot_be_approved() {
  run_fail "$E" approve edge-rpi-ffff0000 --base Base-Canary --confirm edge-rpi-ffff0000:Base-Canary
  assert_contains "$OUT" "no enrollment request"
  queue_request "$THING"
  run_ok "$E" reject "$THING" --reason "not on the inventory"
  run_fail "$E" approve "$THING" "${RINGS[@]}" --confirm "$THING:$CSV"
  assert_contains "$OUT" "no enrollment request"            # rejected requests are closed
  assert_no_aws
}

test_approval_requires_matching_confirmation() {
  queue_request "$THING"; approve_rules
  run_fail "$E" approve "$THING" "${RINGS[@]}" --confirm "$THING:Base-Prod" </dev/null
  assert_contains "$OUT" "does not match"
  run_fail "$E" approve "$THING" "${RINGS[@]}" </dev/null
  assert_contains "$OUT" "approval required"
  assert_no_mutation
}

test_interrupted_enrollment_resumes_without_new_identity() {
  queue_request "$THING"
  approve_rules '{"match": ["attach-thing-principal"], "times": 1, "stderr": "Connection reset", "exit": 255},'
  run_fail "$E" approve "$THING" "${RINGS[@]}" --confirm "$THING:$CSV"
  assert_contains "$OUT" "attach-thing-principal failed"
  assert_aws_count "update-certificate" 0
  assert_eq "$(entry_status "$THING")" pending                  # nothing released to the Pi
  run_ok "$E" approve "$THING" "${RINGS[@]}" --confirm "$THING:$CSV"
  assert_contains "$OUT" "Resuming"
  assert_aws_count create-thing 1
  assert_aws_count create-certificate-from-csr 1
  assert_aws_count "update-certificate" 1
  assert_eq "$(entry_status "$THING")" approved
}

test_conflicting_pinned_host_key_is_refused() {
  queue_request "$THING"; approve_rules
  ssh-keygen -q -t ed25519 -N '' -C '' -f "$T/other"
  mkdir -p "$FLEET_STATE_DIR/ssh"; echo "$THING $(cut -d' ' -f1,2 "$T/other.pub")" > "$FLEET_STATE_DIR/ssh/known_hosts"
  run_fail "$E" approve "$THING" "${RINGS[@]}" --confirm "$THING:$CSV"
  assert_contains "$OUT" "different SSH host key is already pinned"
  assert_no_aws
}

test_ring_set_rules_are_enforced_before_aws() {
  queue_request "$THING"
  run_fail "$E" approve "$THING" --service APRS-Canary --confirm x
  assert_contains "$OUT" "--base Base-Canary|Base-Prod is required"
  run_fail "$E" approve "$THING" --base APRS-Canary --confirm x
  assert_contains "$OUT" "--base must be Base-Canary or Base-Prod"
  run_fail "$E" approve "$THING" --base Base-Canary --service Base-Prod --confirm x
  assert_contains "$OUT" "is a base ring"
  run_fail "$E" approve "$THING" --base Base-Canary --service APRS-Canary --service APRS-Prod --approve-production --confirm x
  assert_contains "$OUT" "two rings of service aprs"
  assert_no_aws
}

test_base_ring_alone_is_enough() {
  queue_request "$THING"; approve_rules
  sed -i 's/Base-Canary\\tAPRS-Canary/Base-Canary/' "$FAKE_AWS_RULES"
  run_ok "$E" approve "$THING" --base Base-Canary --confirm "$THING:Base-Canary"
  assert_aws_count add-thing-to-thing-group 1
  grep -qx 'RINGS=Base-Canary' "$FLEET_STATE_DIR/enrollments/$THING/approval.env"
  run_ok "$E" verify "$THING"
  assert_contains "$OUT" "enrolled into Base-Canary"
}

test_platform_and_arch_are_recorded_and_checked() {
  queue_request "$THING"; approve_rules
  run_ok "$E" approve "$THING" "${RINGS[@]}" --confirm "$THING:$CSV"
  grep -F create-thing "$FAKE_AWS_LOG" | grep -qF '"platform":"rpi4","arch":"aarch64"' || fail "platform/arch not set on the thing"
  sed -i 's/"stdout": "aarch64"/"stdout": "x86_64"/' "$FAKE_AWS_RULES"
  run_fail "$E" verify "$THING"
  assert_contains "$OUT" "FAILED: platform/arch attributes are rpi4/aarch64"
}

test_os_and_platform_mismatches_are_refused() {
  queue_request "$THING" "$THING" '{"id": "debian", "version_id": "12", "arch": "armv7l"}'
  run_fail "$E" approve "$THING" "${RINGS[@]}" --confirm x
  assert_contains "$OUT" "unsupported OS 'debian:12:armv7l'"
  rm -rf "$FLEET_STATE_DIR/enroll"* "$T/id"
  local nuc=edge-nuc-0000abcd
  queue_request "$nuc" "$nuc" '{"id": "ubuntu", "version_id": "24.04", "arch": "aarch64", "platform": "nuc"}'
  run_fail "$E" approve "$nuc" "${RINGS[@]}" --confirm x
  assert_contains "$OUT" "does not match its device type (nuc)"
  assert_no_aws
}

test_nuc_on_ubuntu_is_accepted() {
  local nuc=edge-nuc-0000abcd
  queue_request "$nuc" "$nuc" '{"id": "ubuntu", "version_id": "24.04", "arch": "x86_64", "platform": "nuc"}'
  rules <<EOF
[{"match": ["describe-thing", "--query thingName"], $NF}]
EOF
  run_fail "$E" approve "$nuc" "${RINGS[@]}" </dev/null      # stops at the confirmation, after the platform check
  assert_contains "$OUT" "platform=nuc arch=x86_64 rings=$CSV"
}

run_tests
