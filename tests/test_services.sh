#!/usr/bin/env bash
# Service registry (mgt-station/services/<svc>/service.conf): validation rules,
# ring resolution, and how a second service flows into rings and policies.
source "$(dirname "$0")/lib.sh"
F() { python3 -I "$REPO/mgt-station/lib/fleetlib.py" "$@"; }

# a copy of the real registry, plus an ADSB service with one component
registry_with_adsb() {
  cp -r "$REPO/mgt-station/services" "$T/svc"
  mkdir -p "$T/svc/adsb/components/com.ne2z.adsb.Decoder"
  cat > "$T/svc/adsb/service.conf" <<'EOF'
SERVICE=ADSB
DESCRIPTION=ADS-B decoder (1090 MHz)
COMPONENT_PREFIX=com.ne2z.adsb.
COMPONENTS=com.ne2z.adsb.Decoder
DATA_PREFIX=adsb
EOF
  printf 'ComponentName: com.ne2z.adsb.Decoder\nComponentVersion: "1.0.0"\n' > "$T/svc/adsb/components/com.ne2z.adsb.Decoder/recipe.yaml"
  python3 -I - "$REPO/mgt-station/services/aprs/deployment.template.json" "$T/svc/adsb/deployment.template.json" <<'EOF'
import json, sys
d = json.load(open(sys.argv[1]))
d["components"] = {"com.ne2z.adsb.Decoder": {"componentVersion": "{{VERSION:com.ne2z.adsb.Decoder}}"}}
json.dump(d, open(sys.argv[2], "w"), indent=2)
EOF
  export FLEET_SERVICES_DIR="$T/svc"
}

test_real_registry_is_valid() {
  run_ok F services
  assert_contains "$OUT" $'base\tBase\t-'
  assert_contains "$OUT" $'aprs\tAPRS\taprs'
  run_ok F rings
  assert_eq "$(tr '\n' ' ' <<<"$OUT")" "Base-Canary Base-Prod APRS-Canary APRS-Prod "
}

test_rings_resolve_to_their_service() {
  run_ok F ring-info APRS-Prod
  assert_contains "$OUT" "SERVICE_DIR=aprs"; assert_contains "$OUT" "STAGE=Prod"
  for r in APRS-Ring0 aprs-Canary APRS-canary ADSB-Canary Base-Staging ""; do
    run_fail F ring-info "$r"
  done
  run_ok F service-info APRS; assert_contains "$OUT" "CANARY_RING=APRS-Canary"
  run_ok F service-info aprs
  run_fail F service-info adsb
}

test_a_new_service_brings_its_rings_and_upload_prefix() {
  registry_with_adsb
  run_ok F rings
  assert_contains "$OUT" "ADSB-Canary"; assert_contains "$OUT" "ADSB-Prod"
  run_ok F component-service com.ne2z.adsb.Decoder; assert_eq "$OUT" adsb
  (set -a; . "$REPO/tests/fixtures/env.sh"; F render-policy tes --out "$T/tes.json"; F render-policy station --out "$T/station.json")
  python3 -I - "$T/tes.json" "$T/station.json" <<'EOF'
import json, sys
tes, st = (json.load(open(p)) for p in sys.argv[1:])
up = {s["Sid"]: s for s in tes["Statement"]}["UploadOwnThingPrefix"]["Resource"]
d = "arn:aws:s3:::iot-fleet-data-111122223333"
assert up == [f"{d}/adsb/thing=${{credentials-iot:ThingName}}/*", f"{d}/aprs/thing=${{credentials-iot:ThingName}}/*"], up
# never a wildcard in front of thing=: a device could write under another device's prefix
assert not any(r.startswith(f"{d}/*") for r in up)
rd = {s["Sid"]: s for s in st["Statement"]}["ReadServiceData"]["Resource"]
assert rd == [f"{d}/adsb/*", f"{d}/aprs/*"], rd
EOF
  # the new service's releases render to its own rings only
  mkdir -p "$FLEET_STATE_DIR/releases/adsb"
  printf 'SERVICE=ADSB\nRELEASE=a1\nCOMPONENT=com.ne2z.adsb.Decoder=1.0.0\n' > "$FLEET_STATE_DIR/releases/adsb/a1.env"
  run_ok "$REPO/mgt-station/ops/release.sh" render ADSB-Canary a1
  assert_contains "$OUT" '"com.ne2z.adsb.Decoder"'
  assert_not_contains "$OUT" "aws.greengrass.SecureTunneling"
  assert_no_aws
}

# break_registry <sed expression> <file under svc/>: expect the registry to be refused
refused() {
  local file="$1" expr="$2" want="$3"
  rm -rf "$T/svc"; registry_with_adsb
  if [ -n "$expr" ]; then sed -i "$expr" "$T/svc/$file"; fi
  run_fail F services
  assert_contains "$OUT" "$want"
}

test_registry_rules_are_enforced() {
  refused adsb/service.conf 's/^COMPONENT_PREFIX=.*/COMPONENT_PREFIX=com.ne2z./' "overlaps"
  refused adsb/service.conf 's/^DATA_PREFIX=.*/DATA_PREFIX=aprs/' "DATA_PREFIX aprs is used by both"
  refused adsb/service.conf 's/^COMPONENTS=.*/COMPONENTS=com.ne2z.adsb.Decoder com.ne2z.aprs.Receiver/' "outside COMPONENT_PREFIX"
  refused adsb/service.conf 's/^COMPONENTS=.*/COMPONENTS=com.ne2z.adsb.Decoder aws.greengrass.SecureTunneling/' "outside COMPONENT_PREFIX"
  refused adsb/service.conf 's/^COMPONENTS=.*/COMPONENTS=com.ne2z.adsb.Missing/' "has no components/com.ne2z.adsb.Missing/recipe.yaml"
  refused adsb/service.conf 's/^COMPONENT_PREFIX=.*/COMPONENT_PREFIX=org.example.adsb./' "COMPONENT_PREFIX must look like com.ne2z."
  refused adsb/service.conf 's/^SERVICE=.*/SERVICE=Radar/' "SERVICE must be adsb"
  refused adsb/service.conf '$a CONFIG_GAIN=[0-9]+' "must be an anchored regex"
  refused adsb/service.conf '$a CONFIG_GAIN=^([0-9]+$' "not a valid regex"
  refused adsb/service.conf '$a EXTRA=1' "unknown key EXTRA"
  refused base/service.conf 's/^COMPONENTS=.*/COMPONENTS=aws.greengrass.SecureTunneling com.ne2z.aprs.Receiver/' "Base deploys AWS-provided"
  refused base/service.conf 's/^COMPONENT_PREFIX=.*/COMPONENT_PREFIX=com.ne2z.base./' "the Base service's COMPONENT_PREFIX is com.ne2z.platform."
  refused base/service.conf '$a DATA_PREFIX=base' "the Base service takes no"
  rm -rf "$T/svc"; registry_with_adsb; rm "$T/svc/adsb/deployment.template.json"
  run_fail F services; assert_contains "$OUT" "deployment.template.json is missing"
  rm -rf "$T/svc"; registry_with_adsb; rm -r "$T/svc/base"
  run_fail F services; assert_contains "$OUT" "the base/ service (platform components) is missing"
}

test_template_must_match_the_release() {
  registry_with_adsb
  mkdir -p "$FLEET_STATE_DIR/releases/adsb"
  printf 'SERVICE=ADSB\nRELEASE=a1\nCOMPONENT=com.ne2z.adsb.Decoder=1.0.0\n' > "$FLEET_STATE_DIR/releases/adsb/a1.env"
  # a template that deploys a component the release does not pin
  python3 -I - "$T/svc/adsb/deployment.template.json" <<'EOF'
import json, sys
d = json.load(open(sys.argv[1])); d["components"]["aws.greengrass.SecureTunneling"] = {"componentVersion": "2.0.0"}
json.dump(d, open(sys.argv[1], "w"))
EOF
  run_fail "$REPO/mgt-station/ops/release.sh" render ADSB-Canary a1
  assert_contains "$OUT" "the release pins"
  assert_no_aws
}

run_tests
