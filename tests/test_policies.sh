#!/usr/bin/env bash
# Policy rendering and scope (no AWS).
source "$(dirname "$0")/lib.sh"

render() { run_ok "$REPO/ops/policy.sh" render --out "$T/p"; }

pycheck() { python3 -I - "$T/p" <<EOF
import json, sys, os
P = sys.argv[1]
def load(n): return json.load(open(os.path.join(P, n + ".json")))
def stmts(doc): return {s["Sid"]: s for s in doc["Statement"]}
def lst(x): return x if isinstance(x, list) else [x]
$1
EOF
}

test_all_policies_render_and_lint() {
  render
  local f
  for f in thing tes tes-trust data-bucket art-bucket; do
    assert_file "$T/p/$f.json"
    python3 -I -m json.tool "$T/p/$f.json" >/dev/null
  done
  for f in thing tes data-bucket art-bucket; do run_ok python3 -I "$REPO/lib/fleetlib.py" check-policy "$T/p/$f.json"; done
  assert_no_aws
}

test_iot_policy_is_bound_to_attached_thing() {
  render
  pycheck '
s = stmts(load("thing"))
T = "${iot:Connection.Thing.ThingName}"
base = "arn:aws:iot:us-east-1:111122223333"
c = s["ConnectAsAttachedThing"]
assert c["Resource"] == [f"{base}:client/{T}", f"{base}:client/{T}#*"], c
assert c["Condition"] == {"Bool": {"iot:Connection.Thing.IsAttached": "true"}}
for r in s["PublishReceiveOwnTopics"]["Resource"]:
    assert r.startswith(f"{base}:topic/$aws/things/{T}/"), r
assert sorted(s["PublishReceiveOwnTopics"]["Action"]) == ["iot:Publish", "iot:Receive"]
for r in s["SubscribeOwnTopicFilters"]["Resource"]:
    assert r.startswith(f"{base}:topicfilter/$aws/things/{T}/"), r
assert s["FleetRoleAliasOnly"]["Resource"] == f"{base}:rolealias/GreengrassV2TokenExchangeRoleAlias"
assert s["GreengrassOwnCoreDevice"]["Resource"] == f"{base}:thing/{T}"
assert s["ReceiveOwnTunnelNotifications"] == {"Sid": "ReceiveOwnTunnelNotifications", "Effect": "Allow",
    "Action": "iot:Receive", "Resource": f"{base}:topic/$aws/things/{T}/tunnels/notify"}
assert s["SubscribeOwnTunnelNotifications"]["Resource"] == f"{base}:topicfilter/$aws/things/{T}/tunnels/notify"
wild = [x for x in s.values() if "*" in lst(x["Resource"])]
assert [x["Action"] for x in wild] == ["greengrass:ResolveComponentCandidates"], wild
for x in s.values():
    for a in lst(x["Action"]):
        assert not a.endswith(":*"), a
'
}

test_tes_policy_scopes_uploads_to_own_prefix() {
  render
  pycheck '
s = stmts(load("tes"))
up = s["UploadOwnThingPrefix"]
assert up["Resource"] == "arn:aws:s3:::aprs-sigint-data-111122223333/aprs/thing=${credentials-iot:ThingName}/*", up
assert up["Condition"]["Null"] == {"credentials-iot:ThingName": "false"}
assert sorted(up["Action"]) == ["s3:AbortMultipartUpload", "s3:PutObject"]
# artifact access is read-only and writes are explicitly denied
r = s["ReadFleetArtifacts"]
assert r["Action"] == "s3:GetObject" and r["Resource"].startswith("arn:aws:s3:::aprs-gg-artifacts-111122223333/com.ne2z.aprs.")
d = s["DenyArtifactWrites"]
assert d["Effect"] == "Deny" and "s3:PutObject" in d["Action"] and d["Resource"] == "arn:aws:s3:::aprs-gg-artifacts-111122223333/*"
# no statement grants writes to the artifact bucket
for x in s.values():
    if x["Effect"] == "Allow" and any(a.startswith("s3:Put") for a in lst(x["Action"])):
        assert all("aprs-gg-artifacts" not in r for r in lst(x["Resource"])), x
# logs scoped to Greengrass groups and the thing own streams
assert s["GreengrassOwnLogStreams"]["Resource"].endswith("log-stream:/*/thing/${credentials-iot:ThingName}")
assert s["GreengrassLogGroups"]["Resource"] == "arn:aws:logs:us-east-1:111122223333:log-group:/aws/greengrass/*"
# no SSM, IAM or wildcard-resource grants remain for devices
for x in s.values():
    for a in lst(x["Action"]):
        assert not a.startswith(("ssm:", "iam:")), a
    assert x["Effect"] == "Deny" or "*" not in lst(x["Resource"]), x
trust = load("tes-trust")["Statement"][0]
assert trust["Principal"] == {"Service": "credentials.iot.amazonaws.com"}
'
}

test_buckets_enforce_https_and_deny_device_artifact_writes() {
  render
  pycheck '
for name, bucket in (("data-bucket", "aprs-sigint-data-111122223333"), ("art-bucket", "aprs-gg-artifacts-111122223333")):
    s = stmts(load(name))["DenyInsecureTransport"]
    assert s["Effect"] == "Deny" and s["Condition"] == {"Bool": {"aws:SecureTransport": "false"}}
    assert s["Resource"] == [f"arn:aws:s3:::{bucket}", f"arn:aws:s3:::{bucket}/*"]
d = stmts(load("art-bucket"))["DenyDeviceWrites"]
assert d["Condition"] == {"ArnLike": {"aws:PrincipalArn": "arn:aws:iam::111122223333:role/GreengrassV2TokenExchangeRole"}}
'
}

test_linter_rejects_blanket_policies() {
  # Old step-7 IoT policy
  echo '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":["iot:Connect","iot:Publish","greengrass:*"],"Resource":"*"}]}' > "$T/old-thing.json"
  run_fail python3 -I "$REPO/lib/fleetlib.py" check-policy "$T/old-thing.json"
  assert_contains "$OUT" "wildcard action greengrass:*"
  # Old fleet-wide TES policy
  echo '{"Version":"2012-10-17","Statement":[{"Sid":"Logs","Effect":"Allow","Action":["logs:PutLogEvents"],"Resource":"arn:aws:logs:*:*:*"}]}' > "$T/old-tes.json"
  run_fail python3 -I "$REPO/lib/fleetlib.py" check-policy "$T/old-tes.json"
  assert_contains "$OUT" "account-wide resource arn:aws:logs:*:*:*"
}

test_malformed_inputs_refuse_to_render() {
  sed 's/^export ACCOUNT_ID=.*/export ACCOUNT_ID=12345/' "$APRS_ENV_FILE" > "$T/env1.sh"
  APRS_ENV_FILE="$T/env1.sh" run_fail "$REPO/ops/policy.sh" render --out "$T/p"
  assert_contains "$OUT" "ACCOUNT_ID is missing or malformed"
  sed 's/^export DATA_BUCKET=.*/export DATA_BUCKET=bad\\"bucket/' "$APRS_ENV_FILE" > "$T/env2.sh"
  APRS_ENV_FILE="$T/env2.sh" run_fail "$REPO/ops/policy.sh" render --out "$T/p"
  assert_contains "$OUT" "DATA_BUCKET is missing or malformed"
  assert_no_aws
}

test_station_role_is_least_privilege() {
  set -a; source "$APRS_ENV_FILE"; set +a
  run_ok python3 -I "$REPO/lib/fleetlib.py" render-policy station --out "$T/station.json"
  run_ok python3 -I "$REPO/lib/fleetlib.py" check-policy --station "$T/station.json"
  python3 -I - "$T/station.json" <<'EOF'
import json, sys
d = json.load(open(sys.argv[1]))
s = {x["Sid"]: x for x in d["Statement"]}
def lst(x): return x if isinstance(x, list) else [x]
acts = {a for x in d["Statement"] for a in lst(x["Action"])}
assert not any(a.startswith(("iam:", "sts:", "iot:CreatePolicy", "iot:CreatePolicyVersion", "iot:DeletePolicy")) for a in acts), acts
assert not any(a.endswith(":*") for a in acts)
t = s["OpenSSHTunnelsToFleetThings"]
assert "arn:aws:iot:us-east-1:111122223333:thing/aprs-pi-*" in t["Resource"]
assert t["Condition"] == {"ForAllValues:StringEquals": {"iot:TunnelDestinationService": ["SSH"]}}
assert s["AttachOnlyTheDevicePolicy"]["Resource"][0] == "arn:aws:iot:us-east-1:111122223333:policy/APRSCoreDevicePolicy"
assert s["FleetThings"]["Resource"] == "arn:aws:iot:us-east-1:111122223333:thing/aprs-pi-*"
assert all(r.endswith(("APRS-Ring0", "APRS-Ring1")) or "deployments" in r for r in s["RingDeployments"]["Resource"])
assert "iot:RotateTunnelAccessToken" not in acts
wild = sorted(a for x in d["Statement"] if "*" in lst(x["Resource"]) for a in lst(x["Action"]))
assert set(wild) <= {"iot:CreateCertificateFromCsr", "iot:DescribeEndpoint", "iot:ListTunnels",
                     "greengrass:ListCoreDevices", "greengrass:ListComponents", "greengrass:ListDeployments"}, wild
EOF
  # without the station allowances the generic linter rejects it (proves the allow-list is explicit)
  run_fail python3 -I "$REPO/lib/fleetlib.py" check-policy "$T/station.json"
  run_ok python3 -I "$REPO/lib/fleetlib.py" render-policy station-trust-ec2 --out "$T/t.json"
  grep -q '"ec2.amazonaws.com"' "$T/t.json"
  run_fail python3 -I "$REPO/lib/fleetlib.py" render-policy station-trust-rolesanywhere --out "$T/t.json"
  run_ok python3 -I "$REPO/lib/fleetlib.py" render-policy station-trust-rolesanywhere --out "$T/t.json" \
    --trust-anchor-arn arn:aws:rolesanywhere:us-east-1:111122223333:trust-anchor/00000000-0000-4000-8000-000000000001
  grep -q '"aws:SourceArn"' "$T/t.json"
}

run_tests
