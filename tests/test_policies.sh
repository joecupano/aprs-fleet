#!/usr/bin/env bash
# Policy rendering and scope (no AWS).
source "$(dirname "$0")/lib.sh"

render() { run_ok "$REPO/mgt-station/ops/policy.sh" render --out "$T/p"; }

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
  for f in thing tes tes-trust data-bucket art-bucket access-readonly access-breakglass fleet-scp; do
    assert_file "$T/p/$f.json"
    python3 -I -m json.tool "$T/p/$f.json" >/dev/null
  done
  for f in thing tes data-bucket art-bucket; do run_ok python3 -I "$REPO/mgt-station/lib/fleetlib.py" check-policy "$T/p/$f.json"; done
  assert_no_aws
}

test_iot_policy_is_bound_to_attached_thing() {
  render
  pycheck '
s = stmts(load("thing"))
T = "${iot:Connection.Thing.ThingName}"
base = "arn:aws:iot:us-east-1:111122223333"
c = s["Connect"]
assert c["Resource"] == [f"{base}:client/{T}", f"{base}:client/{T}#*"], c
assert c["Condition"] == {"Bool": {"iot:Connection.Thing.IsAttached": "true"}}
assert sorted(s["Topics"]["Action"]) == ["iot:Publish", "iot:Receive", "iot:Subscribe"]
for r in s["Topics"]["Resource"]:
    assert r.startswith((f"{base}:topic/$aws/things/{T}/", f"{base}:topicfilter/$aws/things/{T}/")), r
assert f"{base}:topic/$aws/things/{T}/greengrass*/health/json" in s["Topics"]["Resource"]
# the device may receive and subscribe to its tunnel notifications, never publish to them
assert not any("tunnels" in r for r in s["Topics"]["Resource"])
assert s["Tunnel"]["Action"] == ["iot:Receive", "iot:Subscribe"]
assert s["Tunnel"]["Resource"] == [f"{base}:topic/$aws/things/{T}/tunnels/notify",
                                   f"{base}:topicfilter/$aws/things/{T}/tunnels/notify"]
assert s["Alias"]["Resource"] == f"{base}:rolealias/GreengrassV2TokenExchangeRoleAlias"
assert s["GGDevice"]["Resource"] == f"{base}:thing/{T}"
wild = [x for x in s.values() if "*" in lst(x["Resource"])]
assert [x["Action"] for x in wild] == ["greengrass:ResolveComponentCandidates"], wild
for x in s.values():
    for a in lst(x["Action"]):
        assert not a.endswith(":*"), a
'
}

test_iot_policy_fits_aws_size_limit_in_longest_region_names() {
  # CreatePolicy rejects IoT policies over 2048 characters (whitespace excluded).
  local r
  for r in us-east-1 ap-southeast-4 ap-northeast-3; do
    AWS_REGION="$r" run_ok bash -c "source '$REPO/tests/fixtures/env.sh'; AWS_REGION=$r python3 -I '$REPO/mgt-station/lib/fleetlib.py' render-policy thing --out '$T/size.json'"
    python3 -I - "$T/size.json" <<EOF
import re, sys
n = len(re.sub(r"\\s", "", open(sys.argv[1]).read()))
assert n <= 2048, n
EOF
  done
}

test_tes_policy_scopes_uploads_to_own_prefix() {
  render
  pycheck '
s = stmts(load("tes"))
up = s["UploadOwnThingPrefix"]
assert up["Resource"] == ["arn:aws:s3:::iot-fleet-data-111122223333/aprs/thing=${credentials-iot:ThingName}/*"], up
assert up["Condition"]["Null"] == {"credentials-iot:ThingName": "false"}
assert sorted(up["Action"]) == ["s3:AbortMultipartUpload", "s3:PutObject"]
# artifact access is read-only and writes are explicitly denied
r = s["ReadFleetArtifacts"]
assert r["Action"] == "s3:GetObject" and r["Resource"] == "arn:aws:s3:::iot-fleet-artifacts-111122223333/com.ne2z.*"
d = s["DenyArtifactWrites"]
assert d["Effect"] == "Deny" and "s3:PutObject" in d["Action"] and d["Resource"] == "arn:aws:s3:::iot-fleet-artifacts-111122223333/*"
# no statement grants writes to the artifact bucket
for x in s.values():
    if x["Effect"] == "Allow" and any(a.startswith("s3:Put") for a in lst(x["Action"])):
        assert all("iot-fleet-artifacts" not in r for r in lst(x["Resource"])), x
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
for name, bucket in (("data-bucket", "iot-fleet-data-111122223333"), ("art-bucket", "iot-fleet-artifacts-111122223333")):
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
  run_fail python3 -I "$REPO/mgt-station/lib/fleetlib.py" check-policy "$T/old-thing.json"
  assert_contains "$OUT" "wildcard action greengrass:*"
  # Old fleet-wide TES policy
  echo '{"Version":"2012-10-17","Statement":[{"Sid":"Logs","Effect":"Allow","Action":["logs:PutLogEvents"],"Resource":"arn:aws:logs:*:*:*"}]}' > "$T/old-tes.json"
  run_fail python3 -I "$REPO/mgt-station/lib/fleetlib.py" check-policy "$T/old-tes.json"
  assert_contains "$OUT" "account-wide resource arn:aws:logs:*:*:*"
}

test_malformed_inputs_refuse_to_render() {
  sed 's/^export ACCOUNT_ID=.*/export ACCOUNT_ID=12345/' "$FLEET_ENV_FILE" > "$T/env1.sh"
  FLEET_ENV_FILE="$T/env1.sh" run_fail "$REPO/mgt-station/ops/policy.sh" render --out "$T/p"
  assert_contains "$OUT" "ACCOUNT_ID is missing or malformed"
  sed 's/^export DATA_BUCKET=.*/export DATA_BUCKET=bad\\"bucket/' "$FLEET_ENV_FILE" > "$T/env2.sh"
  FLEET_ENV_FILE="$T/env2.sh" run_fail "$REPO/mgt-station/ops/policy.sh" render --out "$T/p"
  assert_contains "$OUT" "DATA_BUCKET is missing or malformed"
  assert_no_aws
}

test_station_role_is_least_privilege() {
  set -a; source "$FLEET_ENV_FILE"; set +a
  run_ok python3 -I "$REPO/mgt-station/lib/fleetlib.py" render-policy station --out "$T/station.json"
  run_ok python3 -I "$REPO/mgt-station/lib/fleetlib.py" check-policy --station "$T/station.json"
  python3 -I - "$T/station.json" <<'EOF'
import json, sys
d = json.load(open(sys.argv[1]))
s = {x["Sid"]: x for x in d["Statement"]}
def lst(x): return x if isinstance(x, list) else [x]
acts = {a for x in d["Statement"] for a in lst(x["Action"])}
assert not any(a.startswith(("iam:", "sts:", "iot:CreatePolicy", "iot:CreatePolicyVersion", "iot:DeletePolicy")) for a in acts), acts
assert not any(a.endswith(":*") for a in acts)
t = s["OpenSSHTunnelsToFleetThings"]
assert "arn:aws:iot:us-east-1:111122223333:thing/edge-*" in t["Resource"]
assert t["Condition"] == {"ForAllValues:StringEquals": {"iot:TunnelDestinationService": ["SSH"]}}
assert s["AttachOnlyTheDevicePolicy"]["Resource"][0] == "arn:aws:iot:us-east-1:111122223333:policy/IoTFleetCoreDevicePolicy"
assert s["FleetThings"]["Resource"] == "arn:aws:iot:us-east-1:111122223333:thing/edge-*"
assert sorted(r for r in s["RingDeployments"]["Resource"] if "thinggroup" in r) == ["arn:aws:iot:us-east-1:111122223333:thinggroup/*-Canary", "arn:aws:iot:us-east-1:111122223333:thinggroup/*-Prod"]
assert all("thinggroup/*-" in r or "deployments" in r for r in s["RingDeployments"]["Resource"])
assert "iot:RotateTunnelAccessToken" not in acts
# one-off device actions (iotctl device, rotation) are IoT jobs on fleet things only
j = s["DeploymentJobs"]
assert {"iot:CreateJob", "iot:DescribeJobExecution", "iot:ListJobExecutionsForThing", "iot:CancelJob"} <= set(j["Action"]), j
assert "arn:aws:iot:us-east-1:111122223333:thing/edge-*" in j["Resource"] and "*" not in j["Resource"]
wild =sorted(a for x in d["Statement"] if "*" in lst(x["Resource"]) for a in lst(x["Action"]))
assert set(wild) <= {"iot:CreateCertificateFromCsr", "iot:DescribeEndpoint", "iot:ListTunnels",
                     "greengrass:ListCoreDevices", "greengrass:ListComponents", "greengrass:ListDeployments"}, wild
EOF
  # without the station allowances the generic linter rejects it (proves the allow-list is explicit)
  run_fail python3 -I "$REPO/mgt-station/lib/fleetlib.py" check-policy "$T/station.json"
  run_ok python3 -I "$REPO/mgt-station/lib/fleetlib.py" render-policy station-trust-ec2 --out "$T/t.json"
  grep -q '"ec2.amazonaws.com"' "$T/t.json"
  run_fail python3 -I "$REPO/mgt-station/lib/fleetlib.py" render-policy station-trust-rolesanywhere --out "$T/t.json"
  run_ok python3 -I "$REPO/mgt-station/lib/fleetlib.py" render-policy station-trust-rolesanywhere --out "$T/t.json" \
    --trust-anchor-arn arn:aws:rolesanywhere:us-east-1:111122223333:trust-anchor/00000000-0000-4000-8000-000000000001
  grep -q '"aws:SourceArn"' "$T/t.json"
}


test_people_permission_sets_cannot_change_the_fleet() {
  render
  pycheck '
def acts(doc): return {a for x in doc["Statement"] if x["Effect"] == "Allow" for a in lst(x["Action"])}
ro, bg = load("access-readonly"), load("access-breakglass")
# read-only: only verbs that observe
readverbs = ("Describe", "List", "Get", "Filter", "StartLiveTail", "StartQuery", "StopQuery", "LookupEvents")
for a in acts(ro):
    assert a.split(":")[1].startswith(readverbs), a
# break-glass: exactly the stop actions, plus look-ups
stop = {a for a in acts(bg) if not a.split(":")[1].startswith(("Describe", "List", "Get"))}
assert stop == {"iot:UpdateCertificate", "greengrass:CancelDeployment", "iot:CancelJob", "iot:CloseTunnel",
                "rolesanywhere:DisableTrustAnchor", "rolesanywhere:DisableProfile",
                "ec2:DisassociateIamInstanceProfile"}, stop
# neither can deploy, publish, issue, open tunnels, touch IAM or policies
for doc in (ro, bg):
    for a in acts(doc):
        assert not a.startswith(("iam:", "sts:", "sso:", "organizations:")), a
        assert a not in ("greengrass:CreateDeployment", "greengrass:CreateComponentVersion", "iot:OpenTunnel",
                         "iot:CreateCertificateFromCsr", "iot:AttachPolicy", "iot:CreatePolicyVersion",
                         "iot:AddThingToThingGroup", "s3:PutObject"), a
        assert not a.endswith(":*"), a
# data access stays inside the APRS prefix; logs inside the fleet log groups
s = stmts(ro)
assert s["ReadServiceData"]["Resource"] == ["arn:aws:s3:::iot-fleet-data-111122223333/aprs/*"]
assert s["ReadFleetLogs"]["Resource"] == "arn:aws:logs:us-east-1:111122223333:log-group:/aws/greengrass/*"
d = stmts(bg)["DetachStationInstanceProfile"]["Condition"]["ArnEquals"]["ec2:InstanceProfile"]
assert d == "arn:aws:iam::111122223333:instance-profile/IoTFleetStationProfile", d
'
  # the generic linter (no allowances) rejects both: the Resource "*" allow-lists are explicit
  run_fail python3 -I "$REPO/mgt-station/lib/fleetlib.py" check-policy "$T/p/access-readonly.json"
  run_fail python3 -I "$REPO/mgt-station/lib/fleetlib.py" check-policy "$T/p/access-breakglass.json"
}

fleetpy_env() { (set -a; . "$REPO/tests/fixtures/env.sh"; python3 -I "$REPO/mgt-station/lib/fleetlib.py" "$@"); }

test_access_alert_patterns() {
  local k
  for k in identity-center elevated-session organization root; do fleetpy_env render-alert "$k" --out "$T/$k.json" || fail "render $k"; done
  python3 -I - "$T" <<'PY'
import json, sys, os
L = lambda n: json.load(open(os.path.join(sys.argv[1], n + ".json")))
ic = L("identity-center")["detail"]
assert set(ic["eventSource"]) == {"sso.amazonaws.com", "identitystore.amazonaws.com"}
assert {"CreateAccountAssignment", "PutInlinePolicyToPermissionSet", "CreateGroupMembership"} <= set(ic["eventName"])
el = L("elevated-session")["detail"]
w = [x["wildcard"] for x in el["requestParameters"]["roleArn"]]
assert any("AWSReservedSSO_AdministratorAccess_" in x for x in w) and any("AWSReservedSSO_IoTFleetBreakGlass_" in x for x in w), w
assert any("AWSReservedSSO_IoTFleetOrgAdministrator_" in x for x in w), w
assert all(x.startswith("arn:aws:iam::111122223333:role/aws-reserved/sso.amazonaws.com/") for x in w), w
og = L("organization")["detail"]
assert og["eventSource"] == ["organizations.amazonaws.com"]
assert {"AttachPolicy", "DetachPolicy", "UpdatePolicy", "RegisterDelegatedAdministrator", "LeaveOrganization"} <= set(og["eventName"])
rt = L("root")
assert rt["detail"] == {"userIdentity": {"type": ["Root"]}}
assert "AWS Console Sign In via CloudTrail" in rt["detail-type"]
PY
  fleetpy_env render-policy alert-topic --topic arn:aws:sns:eu-west-1:111122223333:iot-fleet-access-alerts --out "$T/topic.json" || fail "topic"
  grep -q 'arn:aws:events:eu-west-1:111122223333:rule/iot-fleet-access-\*' "$T/topic.json"
  ! fleetpy_env render-policy alert-topic --topic arn:aws:sns:eu-west-1:999999999999:iot-fleet-access-alerts >/dev/null 2>&1 \
    || fail "accepted another account's topic"
}

test_fleet_scp_lets_only_the_station_start_things() {
  fleetpy_env render-policy fleet-scp --out "$T/scp.json" || fail "render"
  python3 -I - "$T/scp.json" <<'PY'
import json, re, sys
d = json.load(open(sys.argv[1]))
assert len(re.sub(r"\s", "", json.dumps(d))) <= 10240, "SCP over the 10,240 character limit"
s = {x["Sid"]: x for x in d["Statement"]}
assert all(x["Effect"] == "Deny" for x in d["Statement"]), "an SCP here only denies"
st = s["OnlyTheStationStartsThingsOnPis"]
assert st["Condition"] == {"ArnNotLike": {"aws:PrincipalArn": "arn:aws:iam::111122223333:role/IoTFleetStationRole"}}
assert {"greengrass:CreateDeployment", "greengrass:CreateComponentVersion", "iot:OpenTunnel",
        "iot:CreateCertificateFromCsr", "iot:AttachPolicy", "iot:AttachThingPrincipal",
        "iot:AddThingToThingGroup", "iot:CreateJob"} <= set(st["Action"]), st["Action"]
# every other way to get a working device certificate or into a tunnel
assert {"iot:AttachPrincipalPolicy", "iot:CreateKeysAndCertificate", "iot:RegisterCertificate",
        "iot:RegisterCertificateWithoutCA", "iot:RegisterThing", "iot:StartThingRegistrationTask",
        "iot:CreateProvisioningTemplate", "iot:RotateTunnelAccessToken"} <= set(st["Action"]), st["Action"]
# break-glass must keep working for people while the station is down
denied = {a for x in d["Statement"] for a in (x["Action"] if isinstance(x["Action"], list) else [x["Action"]])}
for a in ("iot:UpdateCertificate", "greengrass:CancelDeployment", "iot:CancelJob", "iot:CloseTunnel",
          "rolesanywhere:DisableTrustAnchor", "rolesanywhere:DisableProfile", "ec2:DisassociateIamInstanceProfile"):
    assert a not in denied, a
au = s["OnlyAdministratorsChangeFleetAudit"]
assert "cloudtrail:StopLogging" in au["Action"] and "events:DeleteRule" in au["Action"]
assert au["Condition"]["ArnNotLike"]["aws:PrincipalArn"].endswith("AWSReservedSSO_AdministratorAccess_*")
assert all(":111122223333:" in r for r in au["Resource"]), au["Resource"]
assert s["StayInTheOrganization"]["Action"] == "organizations:LeaveOrganization"
PY
}

test_organization_trail_bucket_policy() {
  fleetpy_env render-policy trail-bucket --bucket b --trail iot-fleet-org-trail --org-id o-abcdefghij --out "$T/tb.json" || fail "render"
  grep -q '"arn:aws:s3:::b/AWSLogs/o-abcdefghij/\*"' "$T/tb.json" || fail "org prefix"
  grep -q '"arn:aws:s3:::b/AWSLogs/111122223333/\*"' "$T/tb.json" || fail "account prefix"
  ! fleetpy_env render-policy trail-bucket --bucket b --trail t --org-id bogus >/dev/null 2>&1 || fail "accepted a bad org id"
  fleetpy_env render-policy trail-bucket --bucket b --trail t --out "$T/tb1.json"
  ! grep -q 'o-' "$T/tb1.json" || fail "org prefix without --org-id"
}

run_tests
