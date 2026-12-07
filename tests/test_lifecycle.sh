#!/usr/bin/env bash
# Certificate rotation, OS patching and retirement against fake services.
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

# Pi side of rotation (iot-rotate-device, embedded in host-prep) with a fake Greengrass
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

# Automated rotation: CSR from the Pi over the tunnel, certificate back over it
test_rotate_start_runs_device_steps_over_tunnel() {
  mk_ca; mk_cert old "$THING"; mk_cert new "$THING"
  rotate_rules 2099-01-01T00:00:00+00:00
  python3 - "$FAKE_AWS_RULES" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
r[:0] = [{"match": ["iotsecuretunneling open-tunnel"], "stdout": "0b1c2d3e-0000-4000-8000-000000000002\tTOKEN-x"},
         {"match": ["iotsecuretunneling close-tunnel"], "stdout": ""}]
json.dump(r, open(sys.argv[1], "w"))
PY
  export FAKE_SSH_LOG="$T/ssh.log" FAKE_SSH_DIR="$T/sshd" FAKE_LP_LOG="$T/lp.log"
  mkdir -p "$FAKE_SSH_DIR" "$FLEET_STATE_DIR/ssh"
  ssh-keygen -q -t ed25519 -N '' -C '' -f "$T/hostkey"
  echo "$THING $(cut -d' ' -f1,2 "$T/hostkey.pub")" > "$FLEET_STATE_DIR/ssh/known_hosts"
  echo dummy > "$FLEET_STATE_DIR/ssh/id_ed25519"
  cp "$T/new.csr" "$FAKE_SSH_DIR/csr.out"
  run_ok "$REPO/mgt-station/ops/rotate.sh" start "$THING" --confirm "$THING:rotate"
  grep -q "iot-admin@127.0.0.1 sudo -n /usr/local/sbin/iot-rotate-device csr$" "$FAKE_SSH_LOG"
  grep -q "iot-admin@127.0.0.1 sudo -n /usr/local/sbin/iot-rotate-device activate$" "$FAKE_SSH_LOG"
  cmp -s "$FAKE_SSH_DIR/stdin-activate" "$FLEET_STATE_DIR/rotations/$THING/device.pem.crt" || fail "certificate not sent to the Pi"
  assert_aws_count create-certificate-from-csr 1
  assert_aws_count "Key=actor,Value=tester" 1
}

# ================================================================ patching (SSH over IoT secure tunnel)
TOKEN=SRCTOKEN-not-for-logs-0123456789
CANARY='Base-Canary\tAPRS-Canary'; PROD='Base-Prod\tAPRS-Prod'
patch_env() {  # patch_env <detect-output> [rings, tab separated] [arch attribute]
  export FAKE_SSH_LOG="$T/ssh.log" FAKE_SSH_DIR="$T/sshd" FAKE_LP_LOG="$T/lp.log"
  mkdir -p "$FAKE_SSH_DIR" "$FLEET_STATE_DIR/ssh"; : > "$FAKE_SSH_LOG"
  [ -f "$T/hostkey" ] || ssh-keygen -q -t ed25519 -N '' -C '' -f "$T/hostkey"
  echo "$THING $(cut -d' ' -f1,2 "$T/hostkey.pub")" > "$FLEET_STATE_DIR/ssh/known_hosts"
  echo "dummy" > "$FLEET_STATE_DIR/ssh/id_ed25519"
  printf '%s' "$1" > "$FAKE_SSH_DIR/detect.out"
  printf 'drift=host baseline v1: no drift\npkg=libssl3t64=3.0.13-0ubuntu3.4\npkg=bluez=5.72-0ubuntu5.1' > "$FAKE_SSH_DIR/scan.out"
  printf 'reboot_required=no' > "$FAKE_SSH_DIR/apply.out"
  printf 'host_prep=ok\ndrift=host baseline v1: no drift\ndone' > "$FAKE_SSH_DIR/verify.out"
  rules <<RULES
[
 {"match": ["describe-thing", "--query thingName"], "stdout": "$THING"},
 {"match": ["describe-thing", "attributes.arch"], "stdout": "${3:-aarch64}"},
 {"match": ["list-thing-groups-for-thing"], "stdout": "${2:-$CANARY}"},
 {"match": ["iotsecuretunneling open-tunnel", "thingName=$THING,services=SSH"], "stdout": "0b1c2d3e-0000-4000-8000-000000000001\t$TOKEN"},
 {"match": ["iotsecuretunneling close-tunnel", "0b1c2d3e-0000-4000-8000-000000000001", "--delete"], "stdout": ""},
 {"match": ["get-core-device"], "stdout": "HEALTHY"},
 {"match": ["list-objects-v2"], "stdout": "2099-01-01T00:00:00+00:00"}
]
RULES
}
RPI_OK="os=ubuntu\nversion_id=24.04\ncodename=noble\narch=aarch64\nkernel=6.8.0-1012-raspi\nhostname=$THING\nhost_prep_sha256=0000"
ssh_verbs() { sed -E 's/.*iot-admin@127\.0\.0\.1 sudo -n \/usr\/local\/sbin\/edge-patch ?//' "$FAKE_SSH_LOG" | awk '{print $1}' | tr '\n' ' '; }

test_patch_scan_is_non_mutating_over_verified_tunnel() {
  patch_env "$RPI_OK"
  run_ok "$REPO/mgt-station/ops/patch.sh" scan "$THING"
  local plan; plan="$(grep -xE "[0-9a-f]{12}" <<<"$OUT" | tail -1)"
  [[ "$plan" =~ ^[0-9a-f]{12}$ ]] || fail "no plan id in output: $OUT"
  assert_eq "$(ssh_verbs)" "detect scan "                 # nothing that changes the device
  grep -qx 'bluez=5.72-0ubuntu5.1' "$FLEET_STATE_DIR/patches/$plan/packages.txt"
  cmp -s "$FLEET_STATE_DIR/patches/$plan/host-prep.sh" "$REPO/edge/host-prep.sh" || fail "plan lacks host-prep copy"
  # transport: one tunnel bound to this thing, closed afterwards; host key pinned strictly
  assert_aws_count "open-tunnel" 1; assert_aws_count "close-tunnel" 1
  local opts; opts="$(head -1 "$FAKE_SSH_LOG")"
  assert_contains "$opts" "StrictHostKeyChecking=yes"
  assert_contains "$opts" "HostKeyAlias=$THING"
  assert_contains "$opts" "UserKnownHostsFile=$FLEET_STATE_DIR/ssh/known_hosts"
  assert_contains "$opts" "BatchMode=yes"
  assert_contains "$opts" "IdentityFile=$FLEET_STATE_DIR/ssh/id_ed25519"
  assert_contains "$opts" "ForwardAgent=no"
  assert_contains "$opts" "-e none"
  # the source token only reached localproxy through its environment
  grep -qx "token_env_len=${#TOKEN}" "$FAKE_LP_LOG" || fail "token not passed via env"
  ! grep -rqF "$TOKEN" "$FAKE_AWS_LOG" "$FAKE_SSH_LOG" "$FAKE_LP_LOG" "$FLEET_STATE_DIR" || fail "token leaked to logs or disk"
}

test_patch_scan_refresh_flag_is_forwarded() {
  patch_env "$RPI_OK"
  run_ok "$REPO/mgt-station/ops/patch.sh" scan "$THING" --refresh
  grep -q 'iot-admin@127.0.0.1 sudo -n /usr/local/sbin/edge-patch scan --refresh$' "$FAKE_SSH_LOG" || fail "refresh not forwarded: $(cat "$FAKE_SSH_LOG")"
}

test_patch_rejects_unsupported_os_and_closes_tunnel() {
  patch_env 'os=debian\nversion_id=12\narch=armv7l\nhost_prep_sha256=0000'
  run_fail "$REPO/mgt-station/ops/patch.sh" scan "$THING"
  assert_contains "$OUT" "architecture 'armv7l' but $THING was enrolled as aarch64"
  assert_eq "$(ssh_verbs)" "detect "
  assert_aws_count "close-tunnel" 1
}

test_patch_rejects_wrong_fleet_target_before_tunnel() {
  patch_env "$RPI_OK" "SomeOtherGroup"
  run_fail "$REPO/mgt-station/ops/patch.sh" scan "$THING"
  assert_contains "$OUT" "in group 'SomeOtherGroup', which is not a fleet ring"
  patch_env "$RPI_OK" 'APRS-Canary'
  run_fail "$REPO/mgt-station/ops/patch.sh" scan "$THING"
  assert_contains "$OUT" "in no base ring"
  patch_env "$RPI_OK" 'Base-Canary\tBase-Prod'
  run_fail "$REPO/mgt-station/ops/patch.sh" scan "$THING"
  assert_contains "$OUT" "in two base rings"
  patch_env "$RPI_OK" 'Base-Canary\tAPRS-Canary\tAPRS-Prod'
  run_fail "$REPO/mgt-station/ops/patch.sh" scan "$THING"
  assert_contains "$OUT" "in two rings of service"
  patch_env "$RPI_OK" "$CANARY" "None"
  run_fail "$REPO/mgt-station/ops/patch.sh" detect "$THING"
  assert_contains "$OUT" "no valid arch attribute"
  assert_aws_count open-tunnel 0
  : > "$FLEET_STATE_DIR/ssh/known_hosts"; : > "$FAKE_AWS_LOG"   # not enrolled with a pinned host key
  run_fail "$REPO/mgt-station/ops/patch.sh" detect "$THING"
  assert_contains "$OUT" "no pinned SSH host key"
  assert_no_aws
  run_fail "$REPO/mgt-station/ops/patch.sh" detect not-a-thing
  assert_contains "$OUT" "invalid thing name"
  [ ! -s "$FAKE_SSH_LOG" ] || fail "ssh was used"
}

test_patch_production_requires_verified_canary() {
  patch_env "$RPI_OK"
  run_ok "$REPO/mgt-station/ops/patch.sh" scan "$THING"
  local plan; plan="$(grep -xE "[0-9a-f]{12}" <<<"$OUT" | tail -1)"
  patch_env "$RPI_OK" "$PROD"; : > "$FAKE_AWS_LOG"
  run_fail "$REPO/mgt-station/ops/patch.sh" apply "$THING" "$plan" --confirm "$THING:$plan"
  assert_contains "$OUT" "no verified canary device in: Base-Canary APRS-Canary"
  assert_aws_count open-tunnel 0
  # canary: pushes the planned host baseline on stdin and installs exact versions
  patch_env "$RPI_OK" "$CANARY"
  run_ok "$REPO/mgt-station/ops/patch.sh" apply "$THING" "$plan" --confirm "$THING:$plan"
  local sha; sha="$(sha256sum "$REPO/edge/host-prep.sh" | cut -c1-64)"
  grep -q "iot-admin@127.0.0.1 sudo -n /usr/local/sbin/edge-patch apply $sha bluez=5.72-0ubuntu5.1 libssl3t64=3.0.13-0ubuntu3.4$" "$FAKE_SSH_LOG" || fail "apply args: $(cat "$FAKE_SSH_LOG")"
  cmp -s "$FAKE_SSH_DIR/stdin-apply" "$REPO/edge/host-prep.sh" || fail "host-prep not sent on stdin"
  # verify, then production is allowed for the same plan
  run_ok "$REPO/mgt-station/ops/patch.sh" verify "$THING" "$plan"
  grep -q $'\tverified\tBase-Canary\tBase-Canary,APRS-Canary$' "$FLEET_STATE_DIR/patches/$plan/log.tsv"
  patch_env "$RPI_OK" "$PROD"
  run_ok "$REPO/mgt-station/ops/patch.sh" apply "$THING" "$plan" --confirm "$THING:$plan"
}

test_patch_verify_fails_on_missing_versions_or_drift() {
  patch_env "$RPI_OK"
  run_ok "$REPO/mgt-station/ops/patch.sh" scan "$THING"; local plan; plan="$(grep -xE "[0-9a-f]{12}" <<<"$OUT" | tail -1)"
  run_ok "$REPO/mgt-station/ops/patch.sh" apply "$THING" "$plan" --confirm "$THING:$plan"
  printf 'host_prep=ok\nmissing=bluez\ndrift=package iw not installed\ndone' > "$FAKE_SSH_DIR/verify.out"
  run_fail "$REPO/mgt-station/ops/patch.sh" verify "$THING" "$plan"
  assert_contains "$OUT" "planned versions not installed: bluez"
  assert_contains "$OUT" "baseline drift"
  ! grep -q verified "$FLEET_STATE_DIR/patches/$plan/log.tsv" || fail "recorded as verified"
}

test_patch_plan_tampering_is_detected() {
  patch_env "$RPI_OK"
  run_ok "$REPO/mgt-station/ops/patch.sh" scan "$THING"
  local plan; plan="$(grep -xE "[0-9a-f]{12}" <<<"$OUT" | tail -1)"
  echo 'evil; rm -rf /' >> "$FLEET_STATE_DIR/patches/$plan/packages.txt"
  run_fail "$REPO/mgt-station/ops/patch.sh" apply "$THING" "$plan" --confirm "$THING:$plan"
  assert_contains "$OUT" "invalid package line"
  sed -i '$d' "$FLEET_STATE_DIR/patches/$plan/packages.txt"
  echo 'touch /tmp/x' >> "$FLEET_STATE_DIR/patches/$plan/host-prep.sh"
  run_fail "$REPO/mgt-station/ops/patch.sh" apply "$THING" "$plan" --confirm "$THING:$plan"
  assert_contains "$OUT" "does not match its recorded sha256"
  assert_eq "$(ssh_verbs)" "detect scan "
}

# Production devices need the plan verified on a canary of every ring layer they run.
test_patch_gate_covers_each_service_of_the_target() {
  patch_env "$RPI_OK" Base-Canary                       # a canary running no service
  run_ok "$REPO/mgt-station/ops/patch.sh" scan "$THING"
  local plan; plan="$(grep -xE "[0-9a-f]{12}" <<<"$OUT" | tail -1)"
  run_ok "$REPO/mgt-station/ops/patch.sh" apply "$THING" "$plan" --confirm "$THING:$plan"
  run_ok "$REPO/mgt-station/ops/patch.sh" verify "$THING" "$plan"
  assert_contains "$OUT" "upload check skipped"
  # enough for a production device that runs no service either
  patch_env "$RPI_OK" Base-Prod
  run_ok "$REPO/mgt-station/ops/patch.sh" apply "$THING" "$plan" --confirm "$THING:$plan"
  # not for one running APRS: no APRS-Canary device has verified this plan
  patch_env "$RPI_OK" "$PROD"
  run_fail "$REPO/mgt-station/ops/patch.sh" apply "$THING" "$plan" --confirm "$THING:$plan"
  assert_contains "$OUT" "no verified canary device in: APRS-Canary"
  # a production service ring makes the device production even in Base-Canary
  patch_env "$RPI_OK" 'Base-Canary\tAPRS-Prod'
  run_fail "$REPO/mgt-station/ops/patch.sh" apply "$THING" "$plan" --confirm "$THING:$plan"
  assert_contains "$OUT" "no verified canary device in: APRS-Canary"
  # once an APRS canary verifies it, production APRS devices may take it
  patch_env "$RPI_OK" "$CANARY"
  run_ok "$REPO/mgt-station/ops/patch.sh" apply "$THING" "$plan" --confirm "$THING:$plan"
  run_ok "$REPO/mgt-station/ops/patch.sh" verify "$THING" "$plan"
  assert_contains "$OUT" "fresh aprs upload"
  patch_env "$RPI_OK" "$PROD"
  run_ok "$REPO/mgt-station/ops/patch.sh" apply "$THING" "$plan" --confirm "$THING:$plan"
}

test_patch_rejects_unsupported_os_on_known_arch() {
  patch_env 'os=debian\nversion_id=12\narch=aarch64\nhost_prep_sha256=0000'
  run_fail "$REPO/mgt-station/ops/patch.sh" scan "$THING"
  assert_contains "$OUT" "unsupported OS target 'debian:12:aarch64'"
  assert_eq "$(ssh_verbs)" "detect "
}

test_patch_accepts_nuc_target() {
  patch_env "os=ubuntu\nversion_id=24.04\narch=x86_64\nhost_prep_sha256=0000" "$CANARY" x86_64
  run_ok "$REPO/mgt-station/ops/patch.sh" detect "$THING"
  assert_contains "$OUT" "rings=Base-Canary,APRS-Canary"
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
