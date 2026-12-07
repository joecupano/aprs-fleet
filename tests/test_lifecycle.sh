#!/usr/bin/env bash
# Certificate rotation (AWS IoT Jobs) and retirement against fake services.
source "$(dirname "$0")/lib.sh"
THING=edge-rpi-0000abcd
OLD="arn:aws:iot:us-east-1:111122223333:cert/$(printf '1%.0s' {1..64})"
NEW="arn:aws:iot:us-east-1:111122223333:cert/$(printf '2%.0s' {1..64})"

mk_ca() {
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$T/ca.key" \
    -subj "/CN=Test CA" -days 2 -out "$T/ca.pem" 2>/dev/null
}
mk_cert() {  # mk_cert <name> <cn>
  openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$T/$1.key" \
    -subj "/CN=$2" -out "$T/$1.csr" 2>/dev/null
  openssl x509 -req -in "$T/$1.csr" -CA "$T/ca.pem" -CAkey "$T/ca.key" -CAcreateserial -days 2 -out "$T/$1.pem" 2>/dev/null
}

# ================================================================ rotation
rotate_rules() {  # rotate_rules <core-last-seen> [prepend]
  rules <<EOF
[ ${2:-}
 {"match": ["list-thing-principals"], "unless": ["attached"], "stdout": "$OLD"},
 {"match": ["list-thing-principals"], "when": ["attached"], "stdout": "$OLD\t$NEW"},
 {"match": ["describe-certificate", "${OLD##*/}", "certificatePem"], "stdout_file": "$T/old.pem"},
 {"match": ["describe-certificate", "${NEW##*/}", "certificatePem"], "stdout_file": "$T/new.pem"},
 {"match": ["describe-certificate", "${OLD##*/}", "status"], "when": ["old-inactive"], "stdout": "INACTIVE"},
 {"match": ["describe-certificate", "${OLD##*/}", "status"], "stdout": "ACTIVE"},
 {"match": ["describe-certificate", "${NEW##*/}", "status"], "when": ["new-active"], "stdout": "ACTIVE"},
 {"match": ["describe-certificate", "${NEW##*/}", "status"], "stdout": "INACTIVE"},
 {"match": ["create-certificate-from-csr"], "stdout": "$NEW"},
 {"match": ["attach-policy"], "stdout": ""},
 {"match": ["attach-thing-principal"], "set": ["attached"], "stdout": ""},
 {"match": ["list-principal-things"], "stdout": "$THING"},
 {"match": ["update-certificate", "${NEW##*/}", "ACTIVE"], "set": ["new-active"], "stdout": ""},
 {"match": ["update-certificate", "${NEW##*/}", "INACTIVE"], "clear": ["new-active"], "stdout": ""},
 {"match": ["update-certificate", "${OLD##*/}", "INACTIVE"], "set": ["old-inactive"], "stdout": ""},
 {"match": ["update-certificate", "${OLD##*/}", "ACTIVE"], "clear": ["old-inactive"], "stdout": ""},
 {"match": ["list-thing-groups-for-thing"], "stdout": "Base-Canary\tAPRS-Canary"},
 {"match": ["get-core-device"], "stdout": "HEALTHY\t$1"},
 {"match": ["list-effective-deployments"], "stdout": "SUCCEEDED"},
 {"match": ["list-objects-v2"], "stdout": "2099-01-01T00:00:00+00:00"}
]
EOF
}

test_rotation_success_then_old_cert_deactivated() {
  mk_ca; mk_cert old "$THING"; mk_cert new "$THING"
  rotate_rules 2099-01-01T00:00:00+00:00
  local R="$REPO/mgt-station/ops/rotate.sh"
  run_ok "$R" issue "$THING" "$T/new.csr" --confirm "$THING:rotate"
  assert_aws_count create-certificate-from-csr 1
  run_fail "$R" finalize "$THING" --confirm "$THING:finalize"      # not verified yet
  assert_contains "$OUT" "requires a verified rotation"
  run_ok "$R" verify "$THING"
  run_ok "$R" finalize "$THING" --confirm "$THING:finalize"
  assert_aws_count "update-certificate --certificate-id ${OLD##*/} --new-status INACTIVE" 1
  run_ok "$R" verify "$THING"
  assert_contains "$OUT" "works without its previous certificate"
}

test_rotation_interrupted_issue_does_not_create_second_cert() {
  mk_ca; mk_cert old "$THING"; mk_cert new "$THING"
  rotate_rules 2099-01-01T00:00:00+00:00 '{"match": ["attach-thing-principal"], "times": 1, "exit": 255},'
  local R="$REPO/mgt-station/ops/rotate.sh"
  run_fail "$R" issue "$THING" "$T/new.csr" --confirm "$THING:rotate"
  run_ok "$R" issue "$THING" "$T/new.csr" --confirm "$THING:rotate"
  assert_aws_count create-certificate-from-csr 1
  assert_aws_count "update-certificate --certificate-id ${NEW##*/} --new-status ACTIVE" 1
}

test_rotation_failed_switch_blocks_finalize_and_rolls_back() {
  mk_ca; mk_cert old "$THING"; mk_cert new "$THING"
  rotate_rules 2000-01-01T00:00:00+00:00          # device never reported after rotation
  local R="$REPO/mgt-station/ops/rotate.sh"
  run_ok "$R" issue "$THING" "$T/new.csr" --confirm "$THING:rotate"
  run_fail "$R" verify "$THING"
  assert_contains "$OUT" "rotation not verified"
  run_fail "$R" finalize "$THING" --confirm "$THING:finalize"
  assert_aws_count "${OLD##*/} --new-status INACTIVE" 0             # previous cert untouched
  run_ok "$R" rollback "$THING" --confirm "$THING:rollback"
  assert_aws_count "update-certificate --certificate-id ${NEW##*/} --new-status INACTIVE" 1
}

test_rotation_refuses_reused_key_and_extra_active_certs() {
  mk_ca; mk_cert old "$THING"
  rotate_rules 2099-01-01T00:00:00+00:00
  run_fail "$REPO/mgt-station/ops/rotate.sh" issue "$THING" "$T/old.csr" --confirm "$THING:rotate"
  assert_contains "$OUT" "reuses the current key"
  assert_aws_count create-certificate-from-csr 0
  rm -rf "$FLEET_STATE_DIR/rotations"
  mk_cert new "$THING"
  touch "$FAKE_AWS_STATE/flag-attached" "$FAKE_AWS_STATE/flag-new-active"   # two ACTIVE certs already
  run_fail "$REPO/mgt-station/ops/rotate.sh" issue "$THING" "$T/new.csr" --confirm "$THING:rotate"
  assert_contains "$OUT" "expected exactly 1 before rotation"
  assert_aws_count create-certificate-from-csr 0
}

# Device side of rotation (iot-rotate-device, embedded in host-prep) with a fake Greengrass
pi_rot_env() {
  export FLEET_SKIP_SYSTEM=1 FLEET_GG_CONFIG="$T/gg/config.yaml" FLEET_ROT_DIR="$T/gg/rotation"
  mkdir -p "$T/gg"
  bash "$REPO/edge/host-prep.sh" show-file iot-rotate-device > "$T/rot"; chmod +x "$T/rot"
  mk_ca; mk_cert old "$THING"
  cp "$T/old.pem" "$T/gg/device.pem.crt"; cp "$T/old.key" "$T/gg/device.key"
  cat > "$T/gg/config.yaml" <<EOF
system:
  privateKeyPath: "$T/gg/device.key"
  certificateFilePath: "$T/gg/device.pem.crt"
  thingName: "$THING"
EOF
}

test_device_rotation_restores_previous_pair_on_failed_connect() {
  pi_rot_env
  run_ok "$T/rot" csr; printf '%s\n' "$OUT" > "$T/next.csr"
  openssl x509 -req -in "$T/next.csr" -CA "$T/ca.pem" -CAkey "$T/ca.key" -CAcreateserial -days 2 -out "$T/issued.pem" 2>/dev/null
  FLEET_CONNECT_CHECK=false run_fail "$T/rot" activate < "$T/issued.pem"
  assert_contains "$OUT" "previous pair restored"
  cmp -s "$T/gg/device.pem.crt" "$T/old.pem" || fail "old certificate not restored"
  cmp -s "$T/gg/device.key" "$T/old.key" || fail "old key not restored"
  FLEET_CONNECT_CHECK=true run_ok "$T/rot" activate < "$T/issued.pem"
  cmp -s "$T/gg/device.pem.crt" "$T/issued.pem" || fail "new certificate not installed"
  assert_eq "$(stat -c %a "$T/gg/device.key")" 600
  run_ok "$T/rot" rollback                                  # still possible before finalize
  cmp -s "$T/gg/device.pem.crt" "$T/old.pem" || fail "rollback did not restore"
  run_ok "$T/rot" finalize
  assert_no_file "$T/gg/rotation"
}

test_device_rotation_rejects_cert_for_other_key() {
  pi_rot_env
  run_ok "$T/rot" csr
  mk_cert other "$THING"
  FLEET_CONNECT_CHECK=true run_fail "$T/rot" activate < "$T/other.pem"
  assert_contains "$OUT" "does not match the pending key"
  cmp -s "$T/gg/device.pem.crt" "$T/old.pem" || fail "certificate changed"
}

# Automated rotation through AWS IoT Jobs: CSR from the device in one job,
# certificate back in another. <activate status> is the second job's outcome.
rotate_job_rules() {  # rotate_job_rules <activate status>
  rotate_rules 2099-01-01T00:00:00+00:00
  python3 - "$FAKE_AWS_RULES" "$T/new.csr" "$1" "$THING" <<'PY'
import json, sys
path, csr, act, thing = sys.argv[1:]
r = json.load(open(path))
r[:0] = [
    {"match": ["describe-thing", "--query thingName"], "stdout": thing},
    {"match": ["describe-thing", "attributes.enrollment"], "stdout": "active"},
    {"match": ["create-job"], "stdout": "{}"},
    # details first: their query also contains "execution.status"
    {"match": ["describe-job-execution", "iotfleet-rotate-csr-", "detailsMap"], "stdout": json.dumps({"csr": open(csr).read()})},
    {"match": ["describe-job-execution", "iotfleet-rotate-activate-", "detailsMap"], "stdout": json.dumps({"reason": "no connection with the new certificate; previous pair restored"})},
    {"match": ["describe-job-execution", "iotfleet-rotate-csr-"], "times": 1, "stdout": "QUEUED"},
    {"match": ["describe-job-execution", "iotfleet-rotate-csr-"], "stdout": "SUCCEEDED"},
    {"match": ["describe-job-execution", "iotfleet-rotate-activate-"], "stdout": act},
    {"match": ["describe-job-execution", "iotfleet-rotate-finalize-"], "stdout": "SUCCEEDED"},
]
json.dump(r, open(path, "w"))
PY
}
job_docs() { grep -F create-job "$FAKE_AWS_STATE/captures.idx" | cut -f1 | while read -r c; do cat "$FAKE_AWS_STATE/$c"; echo; done; }

test_rotate_start_runs_device_steps_as_jobs_and_resumes() {
  mk_ca; mk_cert old "$THING"; mk_cert new "$THING"
  rotate_job_rules SUCCEEDED
  local R="$REPO/mgt-station/ops/rotate.sh"
  # device offline: the CSR job stays queued; nothing is issued
  run_fail "$R" start "$THING" --wait 0 --confirm "$THING:rotate"
  assert_contains "$OUT" "Resume with: iotctl rotate start $THING"
  assert_aws_count create-certificate-from-csr 0
  assert_aws_count create-job 1
  # back online: the same job is resumed, the certificate issued and sent back
  run_ok "$R" start "$THING" --wait 0 --confirm "$THING:rotate"
  assert_aws_count "create-job --job-id iotfleet-rotate-csr-" 1
  assert_aws_count "create-job --job-id iotfleet-rotate-activate-$THING-" 1
  assert_aws_count create-certificate-from-csr 1
  cmp -s "$FLEET_STATE_DIR/rotations/$THING/device-new.csr" "$T/new.csr" || fail "CSR not taken from the job"
  job_docs | python3 -I -c '
import json, sys
docs = [json.loads(l) for l in sys.stdin if l.strip()]
assert docs[0] == {"action": "rotate-csr"}, docs[0]
assert docs[1]["action"] == "rotate-activate" and docs[1]["certificate"] == open(sys.argv[1]).read(), docs[1]
' "$FLEET_STATE_DIR/rotations/$THING/device.pem.crt" || fail "job documents"
  assert_file "$FLEET_STATE_DIR/rotations/$THING/activated"
  ! grep -rq "BEGIN EC PRIVATE KEY\|BEGIN PRIVATE KEY" "$FLEET_STATE_DIR" || fail "a private key reached the station"
  # re-running does nothing more
  run_ok "$R" start "$THING" --wait 0 --confirm "$THING:rotate"
  assert_contains "$OUT" "already switched"
  assert_aws_count create-job 2
  # verify, then finalize destroys the old key on the device through a job
  run_ok "$R" verify "$THING"
  FLEET_ROTATE_DEVICE_STEPS=1 run_ok "$R" finalize "$THING" --confirm "$THING:finalize"
  assert_aws_count "create-job --job-id iotfleet-rotate-finalize-$THING-" 1
  assert_not_contains "$OUT" "not destroyed"
}

test_rotate_start_failed_switch_points_to_rollback() {
  mk_ca; mk_cert old "$THING"; mk_cert new "$THING"
  rotate_job_rules FAILED
  run_fail "$REPO/mgt-station/ops/rotate.sh" start "$THING" --wait 0 --confirm "$THING:rotate"
  run_fail "$REPO/mgt-station/ops/rotate.sh" start "$THING" --wait 0 --confirm "$THING:rotate"
  assert_contains "$OUT" "previous pair restored"
  assert_contains "$OUT" "iotctl rotate rollback $THING"
  assert_no_file "$FLEET_STATE_DIR/rotations/$THING/activated"
  assert_no_file "$FLEET_STATE_DIR/rotations/$THING/activate.job"   # a retry creates a new job
}

# ================================================================ retirement
retire_rules() {  # retire_rules <prepend>
  mkdir -p "$FLEET_STATE_DIR/ssh"
  [ -f "$FLEET_STATE_DIR/ssh/known_hosts" ] || printf '%s ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakeFakeFakeFakeFakeFakeFakeFakeFakeFakeFake\n' "$THING" > "$FLEET_STATE_DIR/ssh/known_hosts"
  rules <<EOF
[ ${1:-}
 {"match": ["describe-thing", "--query thingName"], "unless": ["thing-deleted"], "stdout": "$THING"},
 {"match": ["describe-thing", "--query thingName"], $NF},
 {"match": ["list-thing-principals"], "when": ["detached"], "stdout": "None"},
 {"match": ["list-thing-principals"], "stdout": "$OLD"},
 {"match": ["list-thing-groups-for-thing"], "when": ["ungrouped"], "stdout": ""},
 {"match": ["list-thing-groups-for-thing"], "stdout": "Base-Canary"},
 {"match": ["list-principal-things"], "stdout": "$THING"},
 {"match": ["describe-certificate", "status"], "when": ["revoked"], "stdout": "REVOKED"},
 {"match": ["describe-certificate", "status"], "stdout": "ACTIVE"},
 {"match": ["list-attached-policies"], "when": ["pol-detached"], "stdout": ""},
 {"match": ["list-attached-policies"], "stdout": "IoTFleetCoreDevicePolicy"},
 {"match": ["get-core-device"], "when": ["core-deleted"], $NF},
 {"match": ["get-core-device"], "stdout": "HEALTHY"},
 {"match": ["list-tunnels"], "when": ["tunnel-closed"], "stdout": "None"},
 {"match": ["list-tunnels", "--thing-name $THING"], "stdout": "0b1c2d3e-0000-4000-8000-000000000009"},
 {"match": ["list-objects-v2"], "stdout": "$(date -u +%Y-%m-%dT%H:%M:%S+00:00)"},
 {"match": ["update-certificate", "REVOKED"], "set": ["revoked"], "stdout": ""},
 {"match": ["detach-policy"], "set": ["pol-detached"], "stdout": ""},
 {"match": ["detach-thing-principal"], "set": ["detached"], "stdout": ""},
 {"match": ["remove-thing-from-thing-group"], "set": ["ungrouped"], "stdout": ""},
 {"match": ["delete-core-device"], "set": ["core-deleted"], "stdout": ""},
 {"match": ["close-tunnel", "0b1c2d3e-0000-4000-8000-000000000009"], "set": ["tunnel-closed"], "stdout": ""},
 {"match": ["delete-thing"], "set": ["thing-deleted"], "stdout": ""}
]
EOF
}

test_retire_preview_is_read_only() {
  retire_rules
  run_ok "$REPO/mgt-station/ops/retire.sh" "$THING"
  assert_contains "$OUT" "Preview only"
  assert_contains "$OUT" "${OLD##*/} ACTIVE"
  assert_contains "$OUT" "tunnels:      0b1c2d3e-0000-4000-8000-000000000009"
  assert_contains "$OUT" "SSH host key: pinned"
  assert_contains "$OUT" "retained"
  assert_no_mutation
}

test_retire_apply_then_safe_rerun() {
  retire_rules
  run_fail "$REPO/mgt-station/ops/retire.sh" "$THING" --apply --confirm wrong </dev/null
  assert_no_mutation
  run_ok "$REPO/mgt-station/ops/retire.sh" "$THING" --apply --confirm "$THING"
  local i
  for i in "update-certificate --certificate-id ${OLD##*/} --new-status REVOKED" detach-policy detach-thing-principal \
           remove-thing-from-thing-group delete-core-device "close-tunnel --tunnel-id 0b1c2d3e-0000-4000-8000-000000000009" delete-thing; do
    assert_aws_count "$i" 1
  done
  # revoke happens before any cleanup
  [ "$(grep -n -m1 ' update-certificate' "$FAKE_AWS_LOG" | cut -d: -f1)" -lt "$(grep -n -m1 'delete-' "$FAKE_AWS_LOG" | cut -d: -f1)" ] || fail "revoke was not first"
  assert_file "$FLEET_STATE_DIR/retirements/$THING.json"
  ! grep -q "^$THING " "$FLEET_STATE_DIR/ssh/known_hosts" || fail "host key still pinned"
  assert_aws_count "s3api delete" 0
  : > "$FAKE_AWS_LOG"
  run_ok "$REPO/mgt-station/ops/retire.sh" "$THING" --apply --confirm "$THING"
  assert_contains "$OUT" "already retired"
  assert_no_mutation
}

test_retire_finishes_partial_state() {
  retire_rules
  # Earlier run revoked + detached the certificate and left the group, then failed
  touch "$FAKE_AWS_STATE"/flag-{revoked,pol-detached,detached,ungrouped}
  run_ok "$REPO/mgt-station/ops/retire.sh" "$THING" --apply --confirm "$THING" --skip-drain
  assert_aws_count update-certificate 0
  assert_aws_count detach- 0
  assert_aws_count remove-thing-from-thing-group 0
  assert_aws_count delete-core-device 1
  assert_aws_count close-tunnel 1
  assert_aws_count delete-thing 1
}

test_retire_refuses_shared_certificate() {
  retire_rules "{\"match\": [\"list-principal-things\"], \"stdout\": \"$THING\tedge-rpi-ffff0000\"},"
  run_fail "$REPO/mgt-station/ops/retire.sh" "$THING" --apply --confirm "$THING"
  assert_contains "$OUT" "shared with another thing"
  assert_no_mutation
}

run_tests
