#!/usr/bin/env bash
# Release rendering, validation, deploy gating and publishing (no AWS).
source "$(dirname "$0")/lib.sh"
R="$REPO/mgt-station/ops/release.sh"

# Render two releases in ONE clean shell process with nothing pre-exported.
test_two_releases_render_in_one_clean_shell() {
  write_manifest r1 1.0.0 1.0.0 2.12.0 N0CALL-10
  write_manifest r2 1.1.0 1.1.0 2.14.3 N0CALL-7
  env -i PATH="$PATH" HOME="$T" FLEET_STATE_DIR="$FLEET_STATE_DIR" FLEET_ENV_FILE="$FLEET_ENV_FILE" \
    FAKE_AWS_RULES="$FAKE_AWS_RULES" FAKE_AWS_LOG="$FAKE_AWS_LOG" FAKE_AWS_STATE="$FAKE_AWS_STATE" \
    FLEET_ACTOR=tester bash --noprofile --norc -c '
      set -e
      source "'"$REPO"'/mgt-station/lib/common.sh"; source "'"$REPO"'/mgt-station/lib/release.sh"; load_env
      [ -z "${RX_VERSION:-}${SECTUNNEL_VERSION:-}" ] || { echo "versions pre-exported"; exit 1; }
      release_render APRS-Ring0 r1 "'"$T"'/r1.json"
      release_render APRS-Ring1 r2 "'"$T"'/r2.json"
      [ -z "${RX_VERSION:-}${MYCALL:-}" ] || { echo "release values leaked into caller"; exit 1; }'
  local f="$T/r1.json"
  assert_eq "$(json_get "$f" targetArn)" "arn:aws:iot:us-east-1:111122223333:thinggroup/APRS-Ring0"
  assert_eq "$(json_get "$f" deploymentName)" "aprs-APRS-Ring0-r1"
  python3 -I - "$T/r1.json" "$T/r2.json" <<'EOF'
import json, sys
r1, r2 = (json.load(open(p)) for p in sys.argv[1:])
want = {
  r"r1": ("APRS-Ring0", {"com.ne2z.aprs.Receiver": "1.0.0", "com.ne2z.aprs.Uploader": "1.0.0",
          "aws.greengrass.SecureTunneling": "2.12.0",
          "aws.greengrass.SystemLogForwarder": "1.0.3"}, "N0CALL-10"),
  r"r2": ("APRS-Ring1", {"com.ne2z.aprs.Receiver": "1.1.0", "com.ne2z.aprs.Uploader": "1.1.0",
          "aws.greengrass.SecureTunneling": "2.14.3",
          "aws.greengrass.SystemLogForwarder": "1.0.3"}, "N0CALL-7"),
}
for name, doc in (("r1", r1), ("r2", r2)):
    ring, versions, call = want[name]
    assert doc["targetArn"].endswith("thinggroup/" + ring), doc["targetArn"]
    got = {k: v["componentVersion"] for k, v in doc["components"].items()}
    assert got == versions, (name, got)
    rx = json.loads(doc["components"]["com.ne2z.aprs.Receiver"]["configurationUpdate"]["merge"])
    assert rx["MyCall"] == call, rx
    up = json.loads(doc["components"]["com.ne2z.aprs.Uploader"]["configurationUpdate"]["merge"])
    assert up["Bucket"] == "iot-fleet-data-111122223333", up
    assert doc["tags"] == {"fleet": "iot-fleet", "release": name, "ring": ring, "actor": "tester"}, doc["tags"]
    assert len(doc["components"]) == 4
    abort = doc["iotJobConfiguration"]["abortConfig"]["criteriaList"][0]
    assert abort["thresholdPercentage"] == 20 and abort["minNumberOfExecutedThings"] == 2
EOF
  assert_no_aws
}

test_missing_version_fails_without_aws() {
  write_manifest r1 1.0.0 1.0.0 2.12.0 N0CALL-10
  write_manifest r3 1.0.0 1.0.0 "" N0CALL-10
  # A previous release's value in the caller's environment must not fill the gap
  export SECTUNNEL_VERSION=2.12.0
  run_fail "$R" render APRS-Ring0 r3
  assert_contains "$OUT" "missing SECTUNNEL_VERSION"
  run_fail "$R" deploy APRS-Ring0 r3 --confirm APRS-Ring0:r3
  assert_no_aws
}

test_malformed_values_fail_without_aws() {
  write_manifest r5 1.0 1.0.0 2.12.0 N0CALL-10
  run_fail "$R" deploy APRS-Ring0 r5 --confirm APRS-Ring0:r5
  assert_contains "$OUT" "malformed RX_VERSION"
  write_manifest r6 1.0.0 1.0.0 2.12.0 'N0CALL","Bucket":"evil'
  run_fail "$R" deploy APRS-Ring0 r6 --confirm APRS-Ring0:r6
  assert_contains "$OUT" "malformed MYCALL"
  write_manifest r7 1.0.0 1.0.0 2.12.0 N0CALL-10
  echo 'EXTRA=$(touch /tmp/pwned)' >> "$FLEET_STATE_DIR/releases/r7.env"
  run_fail "$R" deploy APRS-Ring0 r7 --confirm APRS-Ring0:r7
  assert_contains "$OUT" "unknown key EXTRA"
  run_fail "$R" deploy APRS-Ring2 r7 --confirm x
  assert_contains "$OUT" "invalid ring"
  assert_no_aws
}

test_missing_mycall_is_not_inherited() {
  write_manifest r1 1.0.0 1.0.0 2.12.0 N0CALL-10
  write_manifest r8 1.0.0 1.0.0 2.12.0
  run_ok "$R" render APRS-Ring0 r1
  run_fail "$R" render APRS-Ring0 r8
  assert_contains "$OUT" "MYCALL is empty"
  MYCALL=N0CALL-3 run_ok "$R" render APRS-Ring0 r8     # explicit fallback for old manifests
  assert_no_aws
}

deploy_rules() {
  rules <<EOF
[
 {"match": ["describe-component", "com.ne2z.aprs.Receiver:versions:1.0.0"], "stdout": "DEPLOYABLE"},
 {"match": ["describe-component", "com.ne2z.aprs.Uploader:versions:1.1.0"], "stdout": "DEPLOYABLE"},
 {"match": ["create-deployment", "--cli-input-json"], "stdout": "dep-0001"},
 {"match": ["list-thing-groups-for-thing", "edge-rpi-0000abcd"], "stdout": "APRS-Ring0"},
 {"match": ["list-effective-deployments", "dep-0001"], "stdout": "SUCCEEDED\t2020-01-01T00:00:00+00:00"},
 {"match": ["list-installed-components"], "stdout": "com.ne2z.aprs.Receiver\t1.0.0\tRUNNING\ncom.ne2z.aprs.Uploader\t1.1.0\tRUNNING\naws.greengrass.SecureTunneling\t2.12.0\tRUNNING\naws.greengrass.SystemLogForwarder\t1.0.3\tRUNNING"},
 {"match": ["get-core-device"], "stdout": "HEALTHY"},
 {"match": ["list-objects-v2"], "stdout": "2099-01-01T00:00:00+00:00"}
]
EOF
}

test_deploy_canary_then_gate_production() {
  write_manifest r1 1.0.0 1.1.0 2.12.0 N0CALL-10
  deploy_rules
  run_fail "$R" deploy APRS-Ring1 r1 --confirm APRS-Ring1:r1
  assert_contains "$OUT" "no canary verification"
  assert_no_aws
  run_ok "$R" deploy APRS-Ring0 r1 --confirm APRS-Ring0:r1
  assert_aws_count create-deployment 1
  # The exact rendered document was sent
  local cap; cap="$(awk -F'\t' '/create-deployment/{print $1}' "$FAKE_AWS_STATE/captures.idx")"
  python3 -I -c 'import json,sys; a=json.load(open(sys.argv[1])); b=json.load(open(sys.argv[2])); assert a==b' \
    "$FAKE_AWS_STATE/$cap" "$FLEET_STATE_DIR/build/deploy-APRS-Ring0-r1.json"
  grep -q $'\tr1\tdep-0001\t' "$FLEET_STATE_DIR/releases/APRS-Ring0.history"
  run_ok "$R" verify-canary r1 edge-rpi-0000abcd
  assert_file "$FLEET_STATE_DIR/releases/r1.canary-ok"
  run_ok "$R" deploy APRS-Ring1 r1 --confirm APRS-Ring1:r1
  assert_aws_count create-deployment 2
}

test_canary_verification_rejects_wrong_version() {
  write_manifest r1 1.0.0 1.2.0 2.12.0 N0CALL-10
  deploy_rules
  sed -i 's/Uploader:versions:1.1.0/Uploader:versions:1.2.0/' "$FAKE_AWS_RULES"
  run_ok "$R" deploy APRS-Ring0 r1 --confirm APRS-Ring0:r1
  run_fail "$R" verify-canary r1 edge-rpi-0000abcd
  assert_contains "$OUT" "com.ne2z.aprs.Uploader is 1.1.0, release pins 1.2.0"
  assert_no_file "$FLEET_STATE_DIR/releases/r1.canary-ok"
}

test_edited_manifest_is_refused() {
  write_manifest r1 1.0.0 1.1.0 2.12.0 N0CALL-10
  deploy_rules
  run_ok "$R" deploy APRS-Ring0 r1 --confirm APRS-Ring0:r1
  sed -i 's/SECTUNNEL_VERSION=2.12.0/SECTUNNEL_VERSION=2.13.0/' "$FLEET_STATE_DIR/releases/r1.env"
  : > "$FAKE_AWS_LOG"
  run_fail "$R" deploy APRS-Ring0 r1 --confirm APRS-Ring0:r1
  assert_contains "$OUT" "changed after it was pinned"
  assert_no_aws
}

test_rollback_redeploys_previous_manifest() {
  write_manifest r1 1.0.0 1.1.0 2.12.0 N0CALL-10
  deploy_rules
  # r1 was previously promoted to production
  printf '2026-01-01T00:00:00Z\tr1\tdep-0000\t%s\n' "$(sha256sum "$FLEET_STATE_DIR/releases/r1.env" | cut -d' ' -f1)" \
    > "$FLEET_STATE_DIR/releases/APRS-Ring1.history"
  run_ok "$R" deploy APRS-Ring1 r1 --rollback --confirm APRS-Ring1:r1
  assert_aws_count create-deployment 1
  write_manifest r9 1.0.0 1.1.0 2.12.0 N0CALL-10
  run_fail "$R" deploy APRS-Ring1 r9 --rollback --confirm APRS-Ring1:r9
  assert_contains "$OUT" "only redeploys a manifest previously deployed"
}

test_prepare_pins_all_four_versions_once() {
  rules <<'EOF'
[
 {"match": ["list-component-versions", "aws.greengrass.SecureTunneling"], "stdout": "1.0.19"},
 {"match": ["list-component-versions", "aws.greengrass.SystemLogForwarder"], "stdout": "1.0.3"}
]
EOF
  run_ok "$R" prepare r2 --mycall N0CALL-10
  local m="$FLEET_STATE_DIR/releases/r2.env"
  grep -qx 'RX_VERSION=1.1.0' "$m"; grep -qx 'UP_VERSION=1.1.0' "$m"   # from the recipes
  grep -qx 'SECTUNNEL_VERSION=1.0.19' "$m"; grep -qx 'LOGFWD_VERSION=1.0.3' "$m"
  assert_aws_count list-component-versions 2
  run_fail "$R" prepare r2 --mycall N0CALL-10
  assert_contains "$OUT" "immutable"
  # Rendering for both rings reuses the recorded versions without asking AWS again
  : > "$FAKE_AWS_LOG"
  run_ok "$R" render APRS-Ring0 r2; run_ok "$R" render APRS-Ring1 r2
  assert_no_aws
}

test_prepare_rejects_malformed_resolved_version() {
  rules <<'EOF'
[{"match": ["list-component-versions"], "stdout": "None"}]
EOF
  run_fail "$R" prepare r2 --mycall N0CALL-10
  assert_no_file "$FLEET_STATE_DIR/releases/r2.env"
}

test_publish_stops_on_artifact_upload_failure() {
  rules <<EOF
[
 {"match": ["describe-component"], $NF},
 {"match": ["head-object"], "stderr": "An error occurred (404) when calling the HeadObject operation: Not Found", "exit": 254},
 {"match": ["put-object"], "stderr": "upload failed: AccessDenied", "exit": 1}
]
EOF
  run_fail "$R" publish com.ne2z.aprs.Uploader 1.1.0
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
  write_manifest r1 1.1.0 1.1.0 2.12.0 N0CALL-10
  run_fail "$R" publish-release r1
  assert_contains "$OUT" "component registration failed for com.ne2z.aprs.Receiver"
  # The sequence stopped: the Uploader was never touched
  assert_not_contains "$(aws_calls)" "com.ne2z.aprs.Uploader"
}

test_publish_rerun_never_overwrites_registered_artifacts() {
  rules <<'EOF'
[{"match": ["describe-component", "com.ne2z.aprs.Uploader:versions:1.1.0"], "stdout": "DEPLOYABLE"}]
EOF
  run_ok "$R" publish com.ne2z.aprs.Uploader 1.1.0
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
  run_fail "$R" publish com.ne2z.aprs.Uploader 1.1.0
  assert_contains "$OUT" "exists with different content"
  assert_aws_count put-object 0
}

test_publish_checks_recipe_version_before_aws() {
  run_fail "$R" publish com.ne2z.aprs.Uploader 9.9.9
  assert_contains "$OUT" "ComponentVersion is '1.1.0', expected '9.9.9'"
  assert_no_aws
}

test_documented_entry_points_are_executable() {
  local refs f mode missing=""
  refs="$(grep -ohE '(workstation/([0-9]+_[A-Za-z0-9_-]+|[a-z-]+|image/[a-z-]+|lib/policy)\.sh|mgt-station/(install\.sh|iotctl|renew-certs\.sh|ops/[a-z-]+\.sh)|edge/(host-prep|aprs_check)\.sh|tests/[a-z_]+\.(sh|py))' "$REPO/README.md" "$REPO"/docs/*.md | grep -vx workstation/env.sh | sort -u)"
  [ -n "$refs" ] || fail "no entry points found in README.md or docs/"
  # a script named without its folder, or by its old path (layout-tree lines aside)
  ! grep -nE '(^|[^/A-Za-z0-9_-])((\./)?([0-9]+_[A-Za-z0-9_-]+\.sh|setup-org\.sh|write-tokens?\.sh|build-pi-gen\.sh)|(station|ops|lib|bin|components|deployments|device|pi-setup)/)' "$REPO/README.md" "$REPO"/docs/*.md \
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
