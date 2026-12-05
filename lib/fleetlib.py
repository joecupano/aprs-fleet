#!/usr/bin/env python3
"""APRS fleet helper: strict validation and JSON-aware rendering.

Stdlib only, so it runs on any workstation with python3. Nothing here calls
AWS; every output can be inspected before a request is sent.

Subcommands
  check-manifest FILE            validate a release manifest, print KEY=VALUE
  render-deployment --template T --ring R [--out O]
                                 render a Greengrass deployment from the
                                 environment (values exported by lib/release.sh)
  check-recipe --dir D --component C --version V
                                 check recipe name/version/artifact URIs, print
                                 the artifact file names
  render-recipe --dir D --bucket B [--out O]
                                 substitute the artifact bucket into a recipe
  render-policy KIND [--out O]
                                 KIND: thing | tes | tes-trust | data-bucket | art-bucket
  check-policy FILE              lint an IAM/IoT policy for over-broad grants
  json-equal A B                 exit 0 if two JSON files are semantically equal
"""
import argparse
import json
import os
import re
import sys

SEMVER = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+$")
RELEASE = re.compile(r"^[a-z0-9][a-z0-9._-]{0,31}$")
RING = re.compile(r"^APRS-Ring[01]$")
THING = re.compile(r"^aprs-pi-[0-9a-f]{8}$")
# Callsign with optional SSID 0-15 (receive-only; just a label in Direwolf).
CALLSIGN = re.compile(r"^[A-Z0-9]{3,7}(-([0-9]|1[0-5]))?$")
REGION = re.compile(r"^[a-z]{2}(-gov)?-[a-z]+-[0-9]$")
ACCOUNT = re.compile(r"^[0-9]{12}$")
BUCKET = re.compile(r"^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$")
IAM_NAME = re.compile(r"^[A-Za-z0-9+=,.@_-]{1,64}$")

# Deployed components. Greengrass nucleus lite itself is not a deployable public
# component: it is installed from its .deb, pinned in image/greengrass/artifacts.lock.
VERSION_KEYS = ["RX_VERSION", "UP_VERSION", "SECTUNNEL_VERSION", "LOGFWD_VERSION"]
ACTOR = re.compile(r"^[a-z_][a-z0-9_.-]{0,31}$")
MANIFEST_KEYS = ["RELEASE"] + VERSION_KEYS + ["MYCALL"]

# Values the deployment renderer consumes, with their validators.
RENDER_INPUTS = {
    "RING": RING, "RELEASE": RELEASE, "MYCALL": CALLSIGN, "APRS_ACTOR": ACTOR,
    "AWS_REGION": REGION, "ACCOUNT_ID": ACCOUNT, "DATA_BUCKET": BUCKET,
    **{k: SEMVER for k in VERSION_KEYS},
}

# Actions that AWS does not let us scope to a resource ARN. Every other Allow
# must name specific resources.
WILDCARD_RESOURCE_OK = {
    "greengrass:ResolveComponentCandidates",  # no resource-level permissions
}


class Invalid(Exception):
    pass


def fail(msg):
    print(f"ERROR: {msg}", file=sys.stderr)
    sys.exit(2)


# --------------------------------------------------------------------------- manifests
def parse_manifest(path):
    """Parse KEY=VALUE without executing anything. Unknown keys are errors."""
    values = {}
    with open(path, encoding="utf-8") as fh:
        for n, raw in enumerate(fh, 1):
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            m = re.match(r"^([A-Z_]+)=(.*)$", line)
            if not m:
                raise Invalid(f"{path}:{n}: expected KEY=VALUE, got {line!r}")
            key, val = m.group(1), m.group(2).strip()
            if key not in MANIFEST_KEYS:
                raise Invalid(f"{path}:{n}: unknown key {key}")
            if key in values:
                raise Invalid(f"{path}:{n}: duplicate key {key}")
            if len(val) >= 2 and val[0] == val[-1] and val[0] in "\"'":
                val = val[1:-1]
            values[key] = val
    missing = [k for k in ["RELEASE"] + VERSION_KEYS if not values.get(k)]
    if missing:
        raise Invalid(f"{path}: missing {', '.join(missing)} (all six component versions must be pinned)")
    if not RELEASE.match(values["RELEASE"]):
        raise Invalid(f"{path}: malformed RELEASE {values['RELEASE']!r}")
    stem = os.path.basename(path)
    if stem.endswith(".env") and stem[:-4] != values["RELEASE"]:
        raise Invalid(f"{path}: RELEASE={values['RELEASE']} does not match file name")
    for k in VERSION_KEYS:
        if not SEMVER.match(values[k]):
            raise Invalid(f"{path}: malformed {k} {values[k]!r} (expected MAJOR.MINOR.PATCH)")
    if values.get("MYCALL") and not CALLSIGN.match(values["MYCALL"]):
        raise Invalid(f"{path}: malformed MYCALL {values['MYCALL']!r}")
    return values


def cmd_check_manifest(a):
    try:
        values = parse_manifest(a.file)
    except (Invalid, OSError) as e:
        fail(str(e))
    for k in MANIFEST_KEYS:
        if k in values:
            print(f"{k}={values[k]}")


# --------------------------------------------------------------------------- deployment
PLACEHOLDER = re.compile(r"\{\{([A-Z_]+)\}\}")


def substitute(node, env, used):
    if isinstance(node, str):
        def repl(m):
            used.add(m.group(1))
            if m.group(1) not in env:
                raise Invalid(f"template placeholder {{{{{m.group(1)}}}}} has no value")
            return env[m.group(1)]
        return PLACEHOLDER.sub(repl, node)
    if isinstance(node, list):
        return [substitute(x, env, used) for x in node]
    if isinstance(node, dict):
        return {k: substitute(v, env, used) for k, v in node.items()}
    return node


def render_deployment(template, env):
    values = {}
    problems = []
    for key, rx in RENDER_INPUTS.items():
        val = env.get(key, "")
        if not val:
            problems.append(f"{key} is empty")
        elif not rx.match(val):
            problems.append(f"{key} is malformed: {val!r}")
        else:
            values[key] = val
    if problems:
        raise Invalid("; ".join(problems))
    used = set()
    doc = substitute(template, values, used)
    # configurationUpdate.merge is a JSON *string* in the Greengrass API. The
    # template keeps it as an object so it can be validated; serialise here.
    for name, comp in doc.get("components", {}).items():
        upd = comp.get("configurationUpdate")
        if upd and isinstance(upd.get("merge"), (dict, list)):
            upd["merge"] = json.dumps(upd["merge"], separators=(",", ":"), sort_keys=True)
        if not SEMVER.match(comp.get("componentVersion", "")):
            raise Invalid(f"{name}: componentVersion not pinned")
    return doc


def cmd_render_deployment(a):
    try:
        with open(a.template, encoding="utf-8") as fh:
            template = json.load(fh)
        env = dict(os.environ)
        env["RING"] = a.ring
        doc = render_deployment(template, env)
    except (Invalid, OSError, json.JSONDecodeError) as e:
        fail(str(e))
    write_json(doc, a.out)


# --------------------------------------------------------------------------- recipes
def recipe_fields(path):
    text = open(path, encoding="utf-8").read()
    def top(key):
        m = re.search(rf'^{key}:\s*"?([^"\n]+?)"?\s*$', text, re.M)
        return m.group(1) if m else None
    uris = re.findall(r"^\s*-\s*URI:\s*(\S+)\s*$", text, re.M)
    return top("ComponentName"), top("ComponentVersion"), uris


def cmd_check_recipe(a):
    path = os.path.join(a.dir, "recipe.yaml")
    try:
        name, version, uris = recipe_fields(path)
    except OSError as e:
        fail(str(e))
    errs = []
    if name != a.component:
        errs.append(f"ComponentName is {name!r}, expected {a.component!r}")
    if version != a.version:
        errs.append(f"ComponentVersion is {version!r}, expected {a.version!r}")
    if not uris:
        errs.append("recipe has no artifact URIs")
    files = []
    prefix = f"s3://ART_BUCKET/{a.component}/{a.version}/"
    for uri in uris:
        if not uri.startswith(prefix):
            errs.append(f"artifact URI {uri} does not start with {prefix}")
            continue
        fname = uri[len(prefix):]
        if "/" in fname or not fname:
            errs.append(f"artifact URI {uri} must name a single file")
        elif not os.path.isfile(os.path.join(a.dir, fname)):
            errs.append(f"artifact {fname} referenced by recipe is missing from {a.dir}")
        else:
            files.append(fname)
    if errs:
        fail(f"{path}: " + "; ".join(errs))
    print("\n".join(files))


def cmd_render_recipe(a):
    if not BUCKET.match(a.bucket):
        fail(f"malformed bucket {a.bucket!r}")
    text = open(os.path.join(a.dir, "recipe.yaml"), encoding="utf-8").read()
    out = text.replace("s3://ART_BUCKET/", f"s3://{a.bucket}/")
    if "ART_BUCKET" in out:
        fail("recipe still contains ART_BUCKET outside an s3:// artifact URI")
    if a.out:
        with open(a.out, "w", encoding="utf-8") as fh:
            fh.write(out)
    else:
        sys.stdout.write(out)


# --------------------------------------------------------------------------- policies
def env_req(key, rx):
    val = os.environ.get(key, "")
    if not rx.match(val):
        fail(f"{key} is missing or malformed: {val!r}")
    return val


# AWS IoT rejects policy documents over 2048 characters (whitespace excluded; a hard
# limit that CreatePolicy enforces). Sids are therefore short and statements merged;
# cmd_render_policy enforces the limit so tests catch an overrun before AWS does.
IOT_POLICY_MAX = 2048


def thing_policy():
    r = env_req("AWS_REGION", REGION)
    acct = env_req("ACCOUNT_ID", ACCOUNT)
    alias = env_req("TES_ALIAS", IAM_NAME)
    t = "${iot:Connection.Thing.ThingName}"
    iot = f"arn:aws:iot:{r}:{acct}"
    return {"Version": "2012-10-17", "Statement": [
        {"Sid": "Connect", "Effect": "Allow", "Action": "iot:Connect",
         # The nucleus opens extra connections named <thing>#2, <thing>#3, ...
         "Resource": [f"{iot}:client/{t}", f"{iot}:client/{t}#*"],
         "Condition": {"Bool": {"iot:Connection.Thing.IsAttached": "true"}}},
        # One statement for the three actions: Publish/Receive apply only to topic ARNs and
        # Subscribe only to topicfilter ARNs, so effective permissions are unchanged.
        # greengrass*/health/json covers the greengrass/ and greengrassv2/ health topics.
        {"Sid": "Topics", "Effect": "Allow",
         "Action": ["iot:Publish", "iot:Receive", "iot:Subscribe"],
         "Resource": [f"{iot}:topic/$aws/things/{t}/greengrass*/health/json",
                      f"{iot}:topic/$aws/things/{t}/jobs/*",
                      f"{iot}:topic/$aws/things/{t}/shadow/*",
                      f"{iot}:topicfilter/$aws/things/{t}/jobs/*",
                      f"{iot}:topicfilter/$aws/things/{t}/shadow/*"]},
        # Secure tunneling (SSH patch transport): IoT Core pushes the destination
        # token for a tunnel opened to this thing on $aws/things/<thing>/tunnels/notify.
        # Receive and subscribe only: the device may not publish here.
        {"Sid": "Tunnel", "Effect": "Allow", "Action": ["iot:Receive", "iot:Subscribe"],
         "Resource": [f"{iot}:topic/$aws/things/{t}/tunnels/notify",
                      f"{iot}:topicfilter/$aws/things/{t}/tunnels/notify"]},
        {"Sid": "Alias", "Effect": "Allow", "Action": "iot:AssumeRoleWithCertificate",
         "Resource": f"{iot}:rolealias/{alias}"},
        {"Sid": "GGDevice", "Effect": "Allow",
         "Action": ["greengrass:GetDeploymentConfiguration", "greengrass:ListThingGroupsForCoreDevice"],
         "Resource": f"{iot}:thing/{t}"},
        {"Sid": "GGArtifacts", "Effect": "Allow",
         "Action": "greengrass:GetComponentVersionArtifact",
         # AWS-provided components may be authorized against the "aws" account ARN or
         # the caller's own account ARN; "*" covers both in one string (size limit).
         "Resource": [f"arn:aws:greengrass:{r}:{acct}:components:com.ne2z.aprs.*",
                      f"arn:aws:greengrass:{r}:*:components:aws.greengrass.*"]},
        # ResolveComponentCandidates has no resource-level permissions
        {"Sid": "GGResolve", "Effect": "Allow",
         "Action": "greengrass:ResolveComponentCandidates", "Resource": "*"},
    ]}


def tes_trust():
    return {"Version": "2012-10-17", "Statement": [{
        "Effect": "Allow", "Principal": {"Service": "credentials.iot.amazonaws.com"},
        "Action": "sts:AssumeRole"}]}


def tes_policy():
    r = env_req("AWS_REGION", REGION)
    acct = env_req("ACCOUNT_ID", ACCOUNT)
    data = env_req("DATA_BUCKET", BUCKET)
    art = env_req("ART_BUCKET", BUCKET)
    thing = "${credentials-iot:ThingName}"
    lg = f"arn:aws:logs:{r}:{acct}:log-group:/aws/greengrass/*"
    return {"Version": "2012-10-17", "Statement": [
        {"Sid": "ReadFleetArtifacts", "Effect": "Allow", "Action": "s3:GetObject",
         "Resource": f"arn:aws:s3:::{art}/com.ne2z.aprs.*"},
        {"Sid": "ArtifactBucketLocation", "Effect": "Allow", "Action": "s3:GetBucketLocation",
         "Resource": f"arn:aws:s3:::{art}"},
        {"Sid": "DenyArtifactWrites", "Effect": "Deny",
         "Action": ["s3:PutObject", "s3:PutObjectAcl", "s3:PutObjectTagging", "s3:DeleteObject",
                    "s3:DeleteObjectVersion", "s3:AbortMultipartUpload"],
         "Resource": f"arn:aws:s3:::{art}/*"},
        {"Sid": "UploadOwnThingPrefix", "Effect": "Allow",
         "Action": ["s3:PutObject", "s3:AbortMultipartUpload"],
         "Resource": f"arn:aws:s3:::{data}/aprs/thing={thing}/*",
         "Condition": {"Null": {"credentials-iot:ThingName": "false"},
                       "StringLike": {"credentials-iot:ThingName": "aprs-pi-*"}}},
        {"Sid": "GreengrassLogGroups", "Effect": "Allow",
         "Action": ["logs:CreateLogGroup", "logs:CreateLogStream", "logs:DescribeLogStreams"],
         "Resource": lg},
        {"Sid": "GreengrassOwnLogStreams", "Effect": "Allow", "Action": "logs:PutLogEvents",
         # LogManager names streams /<yyyy>/<mm>/<dd>/thing/<thing>
         "Resource": f"{lg}:log-stream:/*/thing/{thing}",
         "Condition": {"Null": {"credentials-iot:ThingName": "false"}}},
    ]}


def station_policy():
    """Least privilege for the station's iot-manager role: enroll/rotate/retire
    fleet things, deploy to the two rings, publish fleet components, open SSH
    tunnels to fleet things only. No IAM, no policy authoring."""
    r = env_req("AWS_REGION", REGION)
    acct = env_req("ACCOUNT_ID", ACCOUNT)
    data = env_req("DATA_BUCKET", BUCKET)
    art = env_req("ART_BUCKET", BUCKET)
    pol = env_req("DEVICE_POLICY", IAM_NAME)
    iot = f"arn:aws:iot:{r}:{acct}"
    gg = f"arn:aws:greengrass:{r}:{acct}"
    things = f"{iot}:thing/aprs-pi-*"
    rings = [f"{iot}:thinggroup/APRS-Ring0", f"{iot}:thinggroup/APRS-Ring1"]
    return {"Version": "2012-10-17", "Statement": [
        {"Sid": "FleetThings", "Effect": "Allow",
         "Action": ["iot:CreateThing", "iot:DescribeThing", "iot:UpdateThing", "iot:DeleteThing",
                    "iot:ListThingPrincipals", "iot:ListThingGroupsForThing",
                    "iot:AttachThingPrincipal", "iot:DetachThingPrincipal"],
         "Resource": things},
        {"Sid": "RingMembership", "Effect": "Allow",
         "Action": ["iot:AddThingToThingGroup", "iot:RemoveThingFromThingGroup",
                    "iot:ListThingsInThingGroup", "iot:DescribeThingGroup"],
         "Resource": rings + [things]},
        {"Sid": "IssueCertificatesFromDeviceCSRs", "Effect": "Allow",
         "Action": ["iot:CreateCertificateFromCsr", "iot:DescribeEndpoint"], "Resource": "*"},
        {"Sid": "ManageCertificates", "Effect": "Allow",
         "Action": ["iot:DescribeCertificate", "iot:UpdateCertificate", "iot:ListPrincipalThings",
                    "iot:ListAttachedPolicies"],
         "Resource": f"{iot}:cert/*"},
        {"Sid": "AttachOnlyTheDevicePolicy", "Effect": "Allow",
         "Action": ["iot:AttachPolicy", "iot:DetachPolicy", "iot:ListTargetsForPolicy"],
         "Resource": [f"{iot}:policy/{pol}", f"{iot}:cert/*"]},
        {"Sid": "OpenSSHTunnelsToFleetThings", "Effect": "Allow", "Action": "iot:OpenTunnel",
         "Resource": [f"{iot}:tunnel/*", things],
         "Condition": {"ForAllValues:StringEquals": {"iot:TunnelDestinationService": ["SSH"]}}},
        {"Sid": "TagFleetTunnels", "Effect": "Allow", "Action": "iot:TagResource",
         "Resource": f"{iot}:tunnel/*",
         "Condition": {"StringEquals": {"aws:RequestTag/fleet": "aprs"}}},
        {"Sid": "ManageFleetTunnels", "Effect": "Allow",
         "Action": ["iot:CloseTunnel", "iot:DescribeTunnel"], "Resource": f"{iot}:tunnel/*",
         "Condition": {"StringEquals": {"aws:ResourceTag/fleet": "aprs"}}},
        {"Sid": "ListWithoutResourceScope", "Effect": "Allow",
         "Action": ["iot:ListTunnels", "greengrass:ListCoreDevices", "greengrass:ListComponents",
                    "greengrass:ListDeployments"], "Resource": "*"},
        {"Sid": "RingDeployments", "Effect": "Allow",
         "Action": ["greengrass:CreateDeployment", "greengrass:CancelDeployment", "greengrass:GetDeployment"],
         "Resource": rings + [f"{gg}:deployments:*"]},
        {"Sid": "DeploymentJobs", "Effect": "Allow",
         "Action": ["iot:CreateJob", "iot:DescribeJob", "iot:UpdateJob", "iot:CancelJob",
                    "iot:DescribeThingGroup", "iot:GetThingShadow", "iot:UpdateThingShadow",
                    "iot:DeleteThingShadow"],
         "Resource": rings + [things, f"{iot}:job/*"]},
        {"Sid": "FleetCoreDevices", "Effect": "Allow",
         "Action": ["greengrass:GetCoreDevice", "greengrass:DeleteCoreDevice",
                    "greengrass:ListEffectiveDeployments", "greengrass:ListInstalledComponents"],
         "Resource": f"{gg}:coreDevices:aprs-pi-*"},
        {"Sid": "PublishFleetComponents", "Effect": "Allow",
         "Action": ["greengrass:CreateComponentVersion", "greengrass:DescribeComponent",
                    "greengrass:ListComponentVersions"],
         "Resource": f"{gg}:components:com.ne2z.aprs.*"},
        # Read-only on AWS-provided components. IAM evaluates these against the
        # caller's account ARN (arn:...:<account>:components:aws.greengrass.X).
        {"Sid": "ReadAwsComponents", "Effect": "Allow",
         "Action": ["greengrass:DescribeComponent", "greengrass:ListComponentVersions"],
         "Resource": [f"{gg}:components:aws.greengrass.*", f"arn:aws:greengrass:{r}:aws:components:aws.greengrass.*"]},
        {"Sid": "PublishArtifacts", "Effect": "Allow", "Action": ["s3:PutObject", "s3:GetObject"],
         "Resource": f"arn:aws:s3:::{art}/com.ne2z.aprs.*"},
        # Without ListBucket, S3 answers HeadObject on a not-yet-uploaded artifact with
        # 403 instead of 404, and publish cannot tell "missing" from "forbidden".
        # No s3:prefix condition: HeadObject carries no prefix, so one would never match.
        {"Sid": "ListArtifacts", "Effect": "Allow", "Action": "s3:ListBucket",
         "Resource": f"arn:aws:s3:::{art}"},
        {"Sid": "ReadAprsData", "Effect": "Allow", "Action": "s3:GetObject",
         "Resource": f"arn:aws:s3:::{data}/aprs/*"},
        {"Sid": "ListAprsData", "Effect": "Allow", "Action": "s3:ListBucket",
         "Resource": f"arn:aws:s3:::{data}", "Condition": {"StringLike": {"s3:prefix": ["aprs/*"]}}},
        {"Sid": "ReadFleetLogs", "Effect": "Allow", "Action": ["logs:FilterLogEvents", "logs:StartLiveTail",
         "logs:DescribeLogStreams"], "Resource": f"arn:aws:logs:{r}:{acct}:log-group:/aws/greengrass/*"},
    ]}


def station_trust(mode, anchor=""):
    if mode == "ec2":
        return {"Version": "2012-10-17", "Statement": [{"Effect": "Allow",
                "Principal": {"Service": "ec2.amazonaws.com"}, "Action": "sts:AssumeRole"}]}
    if not re.match(r"^arn:aws[a-z-]*:rolesanywhere:[a-z0-9-]+:[0-9]{12}:trust-anchor/[0-9a-f-]{36}$", anchor):
        fail("rolesanywhere trust needs --trust-anchor-arn")
    return {"Version": "2012-10-17", "Statement": [{"Effect": "Allow",
            "Principal": {"Service": "rolesanywhere.amazonaws.com"},
            "Action": ["sts:AssumeRole", "sts:TagSession", "sts:SetSourceIdentity"],
            "Condition": {"ArnEquals": {"aws:SourceArn": anchor}}}]}


def deny_insecure(bucket):
    return {"Sid": "DenyInsecureTransport", "Effect": "Deny", "Principal": "*", "Action": "s3:*",
            "Resource": [f"arn:aws:s3:::{bucket}", f"arn:aws:s3:::{bucket}/*"],
            "Condition": {"Bool": {"aws:SecureTransport": "false"}}}


def data_bucket_policy():
    return {"Version": "2012-10-17", "Statement": [deny_insecure(env_req("DATA_BUCKET", BUCKET))]}


def art_bucket_policy():
    art = env_req("ART_BUCKET", BUCKET)
    acct = env_req("ACCOUNT_ID", ACCOUNT)
    tes_role = env_req("TES_ROLE", IAM_NAME)
    return {"Version": "2012-10-17", "Statement": [
        deny_insecure(art),
        {"Sid": "DenyDeviceWrites", "Effect": "Deny", "Principal": "*",
         "Action": ["s3:PutObject", "s3:DeleteObject", "s3:DeleteObjectVersion", "s3:PutObjectAcl"],
         "Resource": f"arn:aws:s3:::{art}/*",
         "Condition": {"ArnLike": {"aws:PrincipalArn": f"arn:aws:iam::{acct}:role/{tes_role}"}}},
    ]}


def cmd_render_policy(a):
    kinds = {"thing": thing_policy, "tes": tes_policy, "tes-trust": tes_trust, "station": station_policy,
             "station-trust-ec2": lambda: station_trust("ec2"),
             "station-trust-rolesanywhere": lambda: station_trust("rolesanywhere", a.trust_anchor_arn or ""),
             "data-bucket": data_bucket_policy, "art-bucket": art_bucket_policy}
    doc = kinds[a.kind]()
    if a.kind == "thing":
        size = len(re.sub(r"\s", "", json.dumps(doc)))
        if size > IOT_POLICY_MAX:
            fail(f"IoT policy is {size} characters without whitespace; AWS allows {IOT_POLICY_MAX}")
    if not a.kind.endswith("trust") and "trust-" not in a.kind:
        problems = lint_policy(doc, STATION_WILDCARD_OK if a.kind == "station" else frozenset())
        if problems:
            fail("; ".join(problems))
    write_json(doc, a.out)


def as_list(x):
    return x if isinstance(x, list) else [x]


# Station role: AWS actions with no resource-level permissions
STATION_WILDCARD_OK = {
    "iot:CreateCertificateFromCsr", "iot:DescribeEndpoint", "iot:ListThings",
    "greengrass:ListCoreDevices", "greengrass:ListComponents", "greengrass:ListDeployments",
    "iot:ListTunnels", "iot:ListThingGroups",
}


def lint_policy(doc, extra_ok=frozenset()):
    problems = []
    for s in doc.get("Statement", []):
        if s.get("Effect") != "Allow":
            continue
        actions = as_list(s.get("Action", []))
        for act in actions:
            if act == "*" or act.endswith(":*"):
                problems.append(f"{s.get('Sid', '?')}: wildcard action {act}")
        for res in as_list(s.get("Resource", [])):
            if res == "*" and not set(actions) <= (WILDCARD_RESOURCE_OK | set(extra_ok)):
                problems.append(f"{s.get('Sid', '?')}: Resource '*' for {actions}")
            if re.search(r":(logs|s3|iot):\*:\*:\*|arn:aws:logs:\*", res):
                problems.append(f"{s.get('Sid', '?')}: account-wide resource {res}")
    return problems


def cmd_check_policy(a):
    with open(a.file, encoding="utf-8") as fh:
        problems = lint_policy(json.load(fh), STATION_WILDCARD_OK if a.station else frozenset())
    if problems:
        fail("; ".join(problems))
    print("ok")


# --------------------------------------------------------------------------- misc
def cmd_json_equal(a):
    with open(a.a, encoding="utf-8") as fa, open(a.b, encoding="utf-8") as fb:
        sys.exit(0 if json.load(fa) == json.load(fb) else 1)


def write_json(doc, out):
    text = json.dumps(doc, indent=2) + "\n"
    if out:
        with open(out, "w", encoding="utf-8") as fh:
            fh.write(text)
    else:
        sys.stdout.write(text)


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("check-manifest"); s.add_argument("file"); s.set_defaults(fn=cmd_check_manifest)
    s = sub.add_parser("render-deployment"); s.add_argument("--template", required=True)
    s.add_argument("--ring", required=True); s.add_argument("--out"); s.set_defaults(fn=cmd_render_deployment)
    s = sub.add_parser("check-recipe"); s.add_argument("--dir", required=True)
    s.add_argument("--component", required=True); s.add_argument("--version", required=True)
    s.set_defaults(fn=cmd_check_recipe)
    s = sub.add_parser("render-recipe"); s.add_argument("--dir", required=True)
    s.add_argument("--bucket", required=True); s.add_argument("--out"); s.set_defaults(fn=cmd_render_recipe)
    s = sub.add_parser("render-policy")
    s.add_argument("kind", choices=["thing", "tes", "tes-trust", "data-bucket", "art-bucket", "station",
                                    "station-trust-ec2", "station-trust-rolesanywhere"])
    s.add_argument("--trust-anchor-arn")
    s.add_argument("--out")
    s.set_defaults(fn=cmd_render_policy)
    s = sub.add_parser("check-policy"); s.add_argument("file"); s.add_argument("--station", action="store_true")
    s.set_defaults(fn=cmd_check_policy)
    s = sub.add_parser("json-equal"); s.add_argument("a"); s.add_argument("b"); s.set_defaults(fn=cmd_json_equal)
    a = p.parse_args()
    a.fn(a)


if __name__ == "__main__":
    main()
