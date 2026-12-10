#!/usr/bin/env bash
# Release rendering, validation, deploy gating and publishing per service (no AWS).
source "$(dirname "$0")/lib.sh"
R="$REPO/mgt-station/ops/release.sh"

# Render releases of two services in ONE clean shell process with nothing pre-exported.
test_releases_render_per_service_in_one_clean_shell() {
  write_manifest r1 1.0.0 1.0.0 N0CALL-10
  write_manifest r2 1.1.0 1.1.0 N0CALL-7
  write_base_manifest b1 2.12.0
  env -i PATH="$PATH" HOME="$T" FLEET_STATE_DIR="$FLEET_STATE_DIR" FLEET_ENV_FILE="$FLEET_ENV_FILE" \
    FAKE_AWS_RULES="$FAKE_AWS_RULES" FAKE_AWS_LOG="$FAKE_AWS_LOG" FAKE_AWS_STATE="$FAKE_AWS_STATE" \
    FLEET_ACTOR=tester bash --noprofile --norc -c '
      set -e
      source "'"$REPO"'/mgt-station/lib/common.sh"; source "'"$REPO"'/mgt-station/lib/release.sh"; load_env
      release_render APRS-Canary r1 "'"$T"'/r1.json"
      release_render APRS-Prod r2 "'"$T"'/r2.json"
      release_render Base-Canary b1 "'"$T"'/b1.json"
      [ -z "${MYCALL:-}${RELEASE:-}" ] || { echo "release values leaked into caller"; exit 1; }'
  assert_eq "$(json_get "$T/r1.json" targetArn)" "arn:aws:iot:us-east-1:111122223333:thinggroup/APRS-Canary"
  assert_eq "$(json_get "$T/r1.json" deploymentName)" "APRS-Canary-r1"
  python3 -I - "$T/r1.json" "$T/r2.json" "$T/b1.json" <<'EOF'
import json, sys
r1, r2, b1 = (json.load(open(p)) for p in sys.argv[1:])
for name, doc, ring, ver, call in (("r1", r1, "APRS-Canary", "1.0.0", "N0CALL-10"), ("r2", r2, "APRS-Prod", "1.1.0", "N0CALL-7")):
    assert doc["targetArn"].endswith("thinggroup/" + ring), doc["targetArn"]
    got = {k: v["componentVersion"] for k, v in doc["components"].items()}
    # a service ring carries ONLY its own components; platform components come from Base
    assert got == {"com.ne2z.aprs.Receiver": ver, "com.ne2z.aprs.Uploader": ver}, (name, got)
    rx = json.loads(doc["components"]["com.ne2z.aprs.Receiver"]["configurationUpdate"]["merge"])
    assert rx["MyCall"] == call, rx
    up = json.loads(doc["components"]["com.ne2z.aprs.Uploader"]["configurationUpdate"]["merge"])
    assert up["Bucket"] == "iot-fleet-data-111122223333", up
    assert doc["tags"] == {"fleet": "iot-fleet", "service": "APRS", "release": name, "ring": ring, "actor": "tester"}, doc["tags"]
    abort = doc["iotJobConfiguration"]["abortConfig"]["criteriaList"][0]
    assert abort["thresholdPercentage"] == 20 and abort["minNumberOfExecutedThings"] == 2
got = {k: v["componentVersion"] for k, v in b1["components"].items()}
assert got == {"aws.greengrass.SecureTunneling": "2.12.0", "aws.greengrass.SystemLogForwarder": "1.0.3",
               "com.ne2z.platform.HostUpdate": "1.0.0"}, got
hu = json.loads(b1["components"]["com.ne2z.platform.HostUpdate"]["configurationUpdate"]["merge"])
assert hu == {"Release": "b1"}, hu
assert b1["targetArn"].endswith("thinggroup/Base-Canary") and b1["tags"]["service"] == "Base"
EOF
  assert_no_aws
}

test_release_and_ring_must_belong_to_the_same_service() {
  write_manifest r1 1.0.0 1.0.0 N0CALL-10
  write_base_manifest r1 2.12.0
  run_ok "$R" render Base-Canary r1          # the Base release named r1
  run_ok "$R" render APRS-Canary r1          # the APRS release named r1
  rm "$FLEET_STATE_DIR/releases/base/r1.env"
  run_fail "$R" render Base-Canary r1
  assert_contains "$OUT" "releases/base/r1.env not found"
  # a manifest placed in another service's folder is refused
  cp "$FLEET_STATE_DIR/releases/aprs/r1.env" "$FLEET_STATE_DIR/releases/base/r1.env"
  run_fail "$R" render Base-Canary r1
  assert_contains "$OUT" "a APRS release must be in releases/aprs/"
  assert_no_aws
}

test_missing_component_fails_without_aws() {
  write_manifest r3 1.0.0 1.0.0 N0CALL-10
  sed -i '/Uploader/d' "$FLEET_STATE_DIR/releases/aprs/r3.env"
  run_fail "$R" render APRS-Canary r3
  assert_contains "$OUT" "missing COMPONENT com.ne2z.aprs.Uploader"
  run_fail "$R" deploy APRS-Canary r3 --confirm APRS-Canary:r3
  assert_no_aws
}

test_malformed_values_fail_without_aws() {
  write_manifest r5 1.0 1.0.0 N0CALL-10
  run_fail "$R" deploy APRS-Canary r5 --confirm APRS-Canary:r5
  assert_contains "$OUT" "malformed version for com.ne2z.aprs.Receiver"
  write_manifest r6 1.0.0 1.0.0 'N0CALL","Bucket":"evil'
  run_fail "$R" deploy APRS-Canary r6 --confirm APRS-Canary:r6
  assert_contains "$OUT" "malformed CONFIG_MYCALL"
  write_manifest r7 1.0.0 1.0.0 N0CALL-10
  echo 'EXTRA=$(touch /tmp/pwned)' >> "$FLEET_STATE_DIR/releases/aprs/r7.env"
  run_fail "$R" deploy APRS-Canary r7 --confirm APRS-Canary:r7
  assert_contains "$OUT" "unknown key EXTRA"
  write_manifest r8 1.0.0 1.0.0 N0CALL-10
  echo 'COMPONENT=com.ne2z.adsb.Decoder=1.0.0' >> "$FLEET_STATE_DIR/releases/aprs/r8.env"
  run_fail "$R" render APRS-Canary r8
  assert_contains "$OUT" "is not a component of APRS"
  write_manifest r9 1.0.0 1.0.0 N0CALL-10
  echo 'CONFIG_GAIN=40' >> "$FLEET_STATE_DIR/releases/aprs/r9.env"
  run_fail "$R" render APRS-Canary r9
  assert_contains "$OUT" "unknown key CONFIG_GAIN"
  run_fail "$R" deploy APRS-Ring0 r7 --confirm x
  assert_contains "$OUT" "invalid ring"
  run_fail "$R" deploy ADSB-Canary r7 --confirm x
  assert_contains "$OUT" "invalid ring"
  assert_no_aws
}

test_missing_config_is_refused() {
  write_manifest r1 1.0.0 1.0.0
  run_fail "$R" render APRS-Canary r1
  assert_contains "$OUT" "missing CONFIG_MYCALL"
  MYCALL=N0CALL-3 run_fail "$R" render APRS-Canary r1      # never taken from the environment
  assert_no_aws
}

# deploy_rules <arch of the canary thing> [things in APRS-Prod, tab separated]
deploy_rules() {
  rules <<EOF
[
 {"match": ["describe-component", "com.ne2z.aprs.Receiver:versions:1.0.0"], "stdout": "DEPLOYABLE"},
 {"match": ["describe-component", "com.ne2z.aprs.Uploader:versions:1.1.0"], "stdout": "DEPLOYABLE"},
 {"match": ["create-deployment", "--cli-input-json"], "stdout": "dep-0001"},
 {"match": ["list-thing-groups-for-thing", "edge-rpi-0000abcd"], "stdout": "Base-Canary\tAPRS-Canary"},
 {"match": ["list-thing-groups-for-thing", "edge-nuc-0000beef"], "stdout": "Base-Canary\tAPRS-Canary"},
 {"match": ["describe-thing", "edge-rpi-0000abcd", "attributes.arch"], "stdout": "aarch64"},
 {"match": ["describe-thing", "edge-nuc-0000beef", "attributes.arch"], "stdout": "x86_64"},
 {"match": ["describe-thing", "edge-rpi-1111abcd", "attributes.arch"], "stdout": "aarch64"},
 {"match": ["describe-thing", "edge-nuc-1111beef", "attributes.arch"], "stdout": "x86_64"},
 {"match": ["list-things-in-thing-group", "APRS-Prod"], "stdout": "${1:-}"},
 {"match": ["list-effective-deployments", "dep-0001"], "stdout": "SUCCEEDED\t2020-01-01T00:00:00+00:00"},
 {"match": ["list-installed-components"], "stdout": "com.ne2z.aprs.Receiver\t1.0.0\tRUNNING\ncom.ne2z.aprs.Uploader\t1.1.0\tRUNNING\naws.greengrass.SecureTunneling\t2.12.0\tRUNNING"},
 {"match": ["get-core-device"], "stdout": "HEALTHY"},
 {"match": ["list-objects-v2", "aprs/thing="], "stdout": "2099-01-01T00:00:00+00:00"}
]
EOF
}

test_deploy_canary_then_gate_production() {
  write_manifest r1 1.0.0 1.1.0 N0CALL-10
  deploy_rules "edge-rpi-1111abcd"
  run_fail "$R" deploy APRS-Prod r1 --confirm APRS-Prod:r1
  assert_contains "$OUT" "no canary verification"
  assert_no_aws
  run_ok "$R" deploy APRS-Canary r1 --confirm APRS-Canary:r1
  assert_aws_count create-deployment 1
  # The exact rendered document was sent
  local cap; cap="$(awk -F'\t' '/create-deployment/{print $1}' "$FAKE_AWS_STATE/captures.idx")"
  python3 -I -c 'import json,sys; a=json.load(open(sys.argv[1])); b=json.load(open(sys.argv[2])); assert a==b' \
    "$FAKE_AWS_STATE/$cap" "$FLEET_STATE_DIR/build/deploy-APRS-Canary-r1.json"
  grep -q $'\tr1\tdep-0001\t' "$FLEET_STATE_DIR/releases/APRS-Canary.history"
  run_ok "$R" verify-canary aprs r1 edge-rpi-0000abcd
  assert_file "$FLEET_STATE_DIR/releases/aprs/r1.canary-aarch64"
  run_ok "$R" deploy APRS-Prod r1 --confirm APRS-Prod:r1
  assert_aws_count create-deployment 2
}

test_production_needs_a_canary_per_architecture() {
  write_manifest r1 1.0.0 1.1.0 N0CALL-10
  deploy_rules "edge-rpi-1111abcd\\tedge-nuc-1111beef"
  run_ok "$R" deploy APRS-Canary r1 --confirm APRS-Canary:r1
  run_ok "$R" verify-canary APRS r1 edge-rpi-0000abcd
  run_fail "$R" deploy APRS-Prod r1 --confirm APRS-Prod:r1
  assert_contains "$OUT" "APRS-Prod has devices with no canary verification of r1: x86_64"
  assert_aws_count create-deployment 1
  run_ok "$R" verify-canary aprs r1 edge-nuc-0000beef
  assert_file "$FLEET_STATE_DIR/releases/aprs/r1.canary-x86_64"
  run_ok "$R" deploy APRS-Prod r1 --confirm APRS-Prod:r1
  assert_aws_count create-deployment 2
}

host_report() {   # host_report <reboot_required> [packages_sha256]: what the canary's check job reports
  local hp to="$(printf 'c%.0s' $(seq 64))"; hp="$(sha256sum "$REPO/mgt-station/services/base/components/com.ne2z.platform.HostUpdate/host-prep.sh" | cut -c1-64)"
  printf '{"drift": "none", "host_update_release": "b1", "host_update_packages_to": "%s", "packages_sha256": "%s", "host_update_result": "ok", "host_update_detail": "none", "reboot_required": "%s", "host_prep_sha256": "%s", "nucleus_result": "none", "arch": "aarch64"}' \
    "$to" "${2:-$to}" "$1" "$hp" > "$T/host-report.json"
}

# Base carries platform components (and host updates) under every service: its
# production ring needs a verified Base-Canary device per architecture AND service.
test_base_production_needs_a_canary_per_architecture_and_service() {
  cp -r "$REPO/mgt-station/services" "$T/svc"
  mkdir -p "$T/svc/adsb/components/com.ne2z.adsb.Decoder"
  printf 'SERVICE=ADSB\nDESCRIPTION=ADS-B\nCOMPONENT_PREFIX=com.ne2z.adsb.\nCOMPONENTS=com.ne2z.adsb.Decoder\nDATA_PREFIX=adsb\n' > "$T/svc/adsb/service.conf"
  printf 'ComponentName: com.ne2z.adsb.Decoder\nComponentVersion: "1.0.0"\n' > "$T/svc/adsb/components/com.ne2z.adsb.Decoder/recipe.yaml"
  cp "$REPO/mgt-station/services/aprs/deployment.template.json" "$T/svc/adsb/"
  export FLEET_SERVICES_DIR="$T/svc"
  write_base_manifest b1 2.12.0
  rules <<EOF
[
 {"match": ["describe-component", "com.ne2z.platform.HostUpdate:versions:1.0.0"], "stdout": "DEPLOYABLE"},
 {"match": ["create-deployment", "--cli-input-json"], "stdout": "dep-0001"},
 {"match": ["create-job", "iotfleet-check-"], "stdout": "{}"},
 {"match": ["describe-job-execution", "detailsMap"], "stdout_file": "$T/host-report.json"},
 {"match": ["describe-job-execution", "execution.status"], "stdout": "SUCCEEDED"},
 {"match": ["list-things-in-thing-group", "Base-Prod"], "stdout": "edge-rpi-1111abcd\tedge-rpi-2222abcd"},
 {"match": ["list-thing-groups-for-thing", "edge-rpi-1111abcd"], "stdout": "Base-Prod\tAPRS-Prod"},
 {"match": ["list-thing-groups-for-thing", "edge-rpi-2222abcd"], "stdout": "Base-Prod\tADSB-Prod"},
 {"match": ["list-thing-groups-for-thing", "edge-rpi-0000abcd"], "stdout": "Base-Canary\tAPRS-Canary"},
 {"match": ["list-thing-groups-for-thing", "edge-rpi-3333abcd"], "stdout": "Base-Canary\tADSB-Canary"},
 {"match": ["describe-thing", "attributes.arch"], "stdout": "aarch64"},
 {"match": ["list-effective-deployments", "dep-0001"], "stdout": "SUCCEEDED\t2020-01-01T00:00:00+00:00"},
 {"match": ["list-installed-components"], "stdout": "aws.greengrass.SecureTunneling\t2.12.0\tRUNNING\naws.greengrass.SystemLogForwarder\t1.0.3\tRUNNING\ncom.ne2z.platform.HostUpdate\t1.0.0\tFINISHED"},
 {"match": ["get-core-device"], "stdout": "HEALTHY"},
 {"match": ["list-objects-v2", "aprs/thing=edge-rpi-0000abcd"], "stdout": "2099-01-01T00:00:00+00:00"},
 {"match": ["list-objects-v2", "adsb/thing=edge-rpi-3333abcd"], "stdout": "2099-01-01T00:00:00+00:00"}
]
EOF
  host_report yes
  run_ok "$R" deploy Base-Canary b1 --confirm Base-Canary:b1
  # HostUpdate applied, but the device still needs its reboot: not verified
  run_fail "$R" verify-canary base b1 edge-rpi-0000abcd
  assert_contains "$OUT" "reboot it: iotctl device reboot edge-rpi-0000abcd"
  assert_no_file "$FLEET_STATE_DIR/releases/base/b1.canary-aarch64-aprs"
  # packages not at the change set's state (e.g. changed by hand in a shell): not verified
  host_report no "$(printf 'd%.0s' $(seq 64))"
  run_fail "$R" verify-canary base b1 edge-rpi-0000abcd
  assert_contains "$OUT" "is not the change set's"
  host_report no
  run_ok "$R" verify-canary base b1 edge-rpi-0000abcd
  assert_contains "$OUT" "host: packages at the change set's state"
  assert_contains "$OUT" "fresh aprs upload"
  assert_file "$FLEET_STATE_DIR/releases/base/b1.canary-aarch64-aprs"
  run_fail "$R" deploy Base-Prod b1 --confirm Base-Prod:b1
  assert_contains "$OUT" "Base-Prod has devices with no canary verification of b1: aarch64-adsb"
  assert_aws_count create-deployment 1
  run_ok "$R" verify-canary base b1 edge-rpi-3333abcd
  assert_contains "$OUT" "fresh adsb upload"
  run_ok "$R" deploy Base-Prod b1 --confirm Base-Prod:b1
  assert_aws_count create-deployment 2
}

test_canary_verification_rejects_wrong_version_and_wrong_ring() {
  write_manifest r1 1.0.0 1.2.0 N0CALL-10
  deploy_rules
  sed -i 's/Uploader:versions:1.1.0/Uploader:versions:1.2.0/' "$FAKE_AWS_RULES"
  run_ok "$R" deploy APRS-Canary r1 --confirm APRS-Canary:r1
  run_fail "$R" verify-canary aprs r1 edge-rpi-0000abcd
  assert_contains "$OUT" "com.ne2z.aprs.Uploader is 1.1.0, release pins 1.2.0"
  assert_no_file "$FLEET_STATE_DIR/releases/aprs/r1.canary-aarch64"
  sed -i 's/"Base-Canary\\tAPRS-Canary"}/"Base-Canary"}/' "$FAKE_AWS_RULES"
  run_fail "$R" verify-canary aprs r1 edge-rpi-0000abcd
  assert_contains "$OUT" "is not in APRS-Canary"
}

test_edited_manifest_is_refused() {
  write_manifest r1 1.0.0 1.1.0 N0CALL-10
  deploy_rules
  run_ok "$R" deploy APRS-Canary r1 --confirm APRS-Canary:r1
  sed -i 's/Receiver=1.0.0/Receiver=1.0.1/' "$FLEET_STATE_DIR/releases/aprs/r1.env"
  : > "$FAKE_AWS_LOG"
  run_fail "$R" deploy APRS-Canary r1 --confirm APRS-Canary:r1
  assert_contains "$OUT" "changed after it was pinned"
  assert_no_aws
}

test_rollback_redeploys_previous_manifest() {
  write_manifest r1 1.0.0 1.1.0 N0CALL-10
  deploy_rules
  # r1 was previously promoted to production
  printf '2026-01-01T00:00:00Z\tr1\tdep-0000\t%s\n' "$(sha256sum "$FLEET_STATE_DIR/releases/aprs/r1.env" | cut -d' ' -f1)" \
    > "$FLEET_STATE_DIR/releases/APRS-Prod.history"
  run_ok "$R" deploy APRS-Prod r1 --rollback --confirm APRS-Prod:r1
  assert_aws_count create-deployment 1
  write_manifest r9 1.0.0 1.1.0 N0CALL-10
  run_fail "$R" deploy APRS-Prod r9 --rollback --confirm APRS-Prod:r9
  assert_contains "$OUT" "only redeploys a manifest previously deployed"
}

test_prepare_pins_every_component_once() {
  rules <<'EOF'
[
 {"match": ["list-component-versions", "aws.greengrass.SecureTunneling"], "stdout": "1.0.19"},
 {"match": ["list-component-versions", "aws.greengrass.SystemLogForwarder"], "stdout": "1.0.3"}
]
EOF
  run_ok "$R" prepare aprs r2 --config MYCALL=N0CALL-10
  local m="$FLEET_STATE_DIR/releases/aprs/r2.env"
  grep -qx 'COMPONENT=com.ne2z.aprs.Receiver=2.0.0' "$m"; grep -qx 'COMPONENT=com.ne2z.aprs.Uploader=2.0.0' "$m"   # from the recipes
  grep -qx 'CONFIG_MYCALL=N0CALL-10' "$m"
  assert_no_aws                                   # APRS has only its own components
  run_fail "$R" prepare aprs r2 --config MYCALL=N0CALL-10
  assert_contains "$OUT" "immutable"
  run_fail "$R" prepare base p0 --config SNAPSHOT=20261201T000000Z   # packages are in HostUpdate, not a setting
  assert_contains "$OUT" "has no config SNAPSHOT"
  : > "$FAKE_AWS_LOG"
  run_ok "$R" prepare base p1
  grep -qx 'COMPONENT=com.ne2z.platform.HostUpdate=1.0.0' "$FLEET_STATE_DIR/releases/base/p1.env"
  ! grep -q '^CONFIG_' "$FLEET_STATE_DIR/releases/base/p1.env" || fail "Base has no release settings"
  grep -qx 'COMPONENT=aws.greengrass.SecureTunneling=1.0.19' "$FLEET_STATE_DIR/releases/base/p1.env"
  grep -qx 'COMPONENT=aws.greengrass.SystemLogForwarder=1.0.3' "$FLEET_STATE_DIR/releases/base/p1.env"
  assert_aws_count list-component-versions 2
  # Rendering for both rings reuses the recorded versions without asking AWS again
  : > "$FAKE_AWS_LOG"
  run_ok "$R" render Base-Canary p1; run_ok "$R" render Base-Prod p1
  assert_no_aws
}

test_prepare_validates_inputs() {
  run_fail "$R" prepare aprs r2
  assert_contains "$OUT" "set --config MYCALL="
  run_fail "$R" prepare aprs r2 --config MYCALL=N0CALL-10 --component com.ne2z.adsb.Decoder=1.0.0
  assert_contains "$OUT" "is not a component of APRS"
  run_fail "$R" prepare aprs r2 --config GAIN=40
  assert_contains "$OUT" "has no config GAIN"
  run_fail "$R" prepare adsb r2
  assert_contains "$OUT" "unknown service 'adsb'"
  run_ok "$R" prepare APRS r3 --config MYCALL=N0CALL-10 --component com.ne2z.aprs.Receiver=1.0.7
  grep -qx 'COMPONENT=com.ne2z.aprs.Receiver=1.0.7' "$FLEET_STATE_DIR/releases/aprs/r3.env"
  assert_no_aws
}

test_prepare_rejects_malformed_resolved_version() {
  rules <<'EOF'
[{"match": ["list-component-versions"], "stdout": "None"}]
EOF
  run_fail "$R" prepare base b2
  assert_no_file "$FLEET_STATE_DIR/releases/base/b2.env"
}

test_services_lists_the_registry() {
  run_ok "$R" services
  assert_contains "$OUT" "Base (base)"
  assert_contains "$OUT" "APRS-Canary, APRS-Prod"
  assert_contains "$OUT" "s3://<data bucket>/aprs/thing=<thing>/"
  assert_no_aws
}

test_publish_stops_on_artifact_upload_failure() {
  rules <<EOF
[
 {"match": ["describe-component"], $NF},
 {"match": ["head-object"], "stderr": "An error occurred (404) when calling the HeadObject operation: Not Found", "exit": 254},
 {"match": ["put-object"], "stderr": "upload failed: AccessDenied", "exit": 1}
]
EOF
  run_fail "$R" publish com.ne2z.aprs.Uploader 2.0.0
  assert_contains "$OUT" "artifact upload failed"
  assert_aws_count create-component-version 0
}

test_publish_stops_on_registration_failure() {
  rules <<EOF
[
 {"match": ["describe-component"], $NF},
 {"match": ["head-object"], "stderr": "Not Found (404)", "exit": 254},
 {"match": ["put-object"], "stdout": ""},
 {"match": ["create-component-version"], "stderr": "InvalidParameterException", "exit": 254}
]
EOF
  write_manifest r1 2.0.0 2.0.0 N0CALL-10
  run_fail "$R" publish-release aprs r1
  assert_contains "$OUT" "component registration failed for com.ne2z.aprs.Receiver"
  # The sequence stopped: the Uploader was never touched
  assert_not_contains "$(aws_calls)" "com.ne2z.aprs.Uploader"
}

test_publish_only_the_fleets_own_components() {
  run_fail "$R" publish aws.greengrass.SecureTunneling 1.0.0
  assert_contains "$OUT" "only the fleet's own components are published"
  run_fail "$R" publish com.ne2z.adsb.Decoder 1.0.0
  assert_contains "$OUT" "unknown component"
  # HostUpdate ships artifacts built on the workstation (the nucleus package and the change
  # sets): publishing refuses while any the recipe references is missing
  write_base_manifest b1 2.12.0
  run_fail "$R" publish-release base b1
  assert_contains "$OUT" "referenced by recipe is missing"
  assert_no_aws
}

test_publish_rerun_never_overwrites_registered_artifacts() {
  rules <<'EOF'
[{"match": ["describe-component", "com.ne2z.aprs.Uploader:versions:2.0.0"], "stdout": "DEPLOYABLE"}]
EOF
  run_ok "$R" publish com.ne2z.aprs.Uploader 2.0.0
  assert_aws_count put-object 0
  assert_aws_count create-component-version 0
}

test_publish_refuses_different_unregistered_artifact() {
  rules <<EOF
[
 {"match": ["describe-component"], $NF},
 {"match": ["head-object"], "stdout": "0000000000000000000000000000000000000000000000000000000000000000"}
]
EOF
  run_fail "$R" publish com.ne2z.aprs.Uploader 2.0.0
  assert_contains "$OUT" "exists with different content"
  assert_aws_count put-object 0
}

test_publish_checks_recipe_version_before_aws() {
  run_fail "$R" publish com.ne2z.aprs.Uploader 9.9.9
  assert_contains "$OUT" "ComponentVersion is '2.0.0', expected '9.9.9'"
  assert_no_aws
}

test_documented_entry_points_are_executable() {
  local refs f mode missing=""
  refs="$(grep -ohE '(workstation/([0-9]+_[A-Za-z0-9_-]+|[a-z-]+|image/[a-z-]+|components/[a-z-]+|lib/policy)\.sh|mgt-station/(install\.sh|iotctl|renew-certs\.sh|ops/[a-z-]+\.sh)|edge/(host-prep|aprs_check)\.sh|tests/[a-z_]+\.(sh|py))' "$REPO/README.md" "$REPO"/docs/*.md | grep -vx workstation/env.sh | sort -u)"
  [ -n "$refs" ] || fail "no entry points found in README.md or docs/"
  # a script named without its folder, or by its old path (layout-tree lines aside)
  ! grep -nE '(^|[^/A-Za-z0-9_-])((\./)?([0-9]+_[A-Za-z0-9_-]+\.sh|setup-org\.sh|write-tokens?\.sh|build-image\.sh)|(station|ops|lib|bin|components|deployments|device|pi-setup)/)' "$REPO/README.md" "$REPO"/docs/*.md \
    | grep -vE '^[^:]+:[0-9]+:(│|├|└)' || fail "script named without its folder or by an old path (above)"
  for f in $refs; do
    [ -f "$REPO/$f" ] || { missing+=" $f(missing)"; continue; }
    mode="$(git -C "$REPO" ls-files -s -- "$f" | awk '{print $1}')"
    [ "$mode" = 100755 ] || missing+=" $f(index:${mode:-untracked})"
    [ -x "$REPO/$f" ] || missing+=" $f(not +x on disk)"
  done
  [ -z "$missing" ] || fail "not executable:$missing"
}

run_tests
