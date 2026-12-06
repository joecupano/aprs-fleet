#!/usr/bin/env bash
# Local checks + regression tests. No AWS account, credentials, network or Pi
# needed: AWS is replaced by tests/fakes/aws and all inputs are synthetic.
#
# Usage: tests/run.sh            (from anywhere)
set -uo pipefail
REPO="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO" || exit 1
rc=0
step() { printf '\n== %s\n' "$*"; }

step "bash -n (syntax) on every shell script"
while IFS= read -r f; do
  bash -n "$f" || { echo "syntax error: $f"; rc=1; }
done < <(git ls-files -co --exclude-standard -- '*.sh'; printf '%s\n' tests/fakes/ssh tests/fakes/localproxy mgt-station/iotctl)
for f in iot-rotate-device aprs-patch iot-firewall-refresh; do      # files embedded in host-prep.sh
  bash device/host-prep.sh show-file "$f" | bash -n || { echo "syntax error: embedded $f"; rc=1; }
done
[ "$rc" = 0 ] && echo ok

step "python compile"
T0="$(mktemp -d)"; bash device/host-prep.sh show-file iot-firstboot > "$T0/iot_firstboot.py"
python3 -I -m py_compile mgt-station/lib/fleetlib.py mgt-station/lib/enrollsvc.py mgt-station/lib/stationlib.py mgt-station/components/com.ne2z.aprs.Uploader/uploader.py \
  tests/fakes/aws tests/test_enrollsvc.py "$T0/iot_firstboot.py" && echo ok || rc=1
rm -rf "$T0"
find "$REPO" -name __pycache__ -prune -exec rm -rf {} + 2>/dev/null

step "render generated JSON with synthetic values"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
(
  set -e
  export APRS_STATE_DIR="$T" APRS_ENV_FILE="$REPO/tests/fixtures/env.sh" PATH="$REPO/tests/fakes:$PATH"
  export FAKE_AWS_LOG="$T/aws.log" FAKE_AWS_STATE="$T/fake"
  mkdir -p "$T/releases"
  printf 'RELEASE=r1\nRX_VERSION=1.1.0\nUP_VERSION=1.1.0\nSECTUNNEL_VERSION=2.0.1\nLOGFWD_VERSION=1.0.3\nMYCALL=N0CALL-10\n' > "$T/releases/r1.env"
  for ring in APRS-Ring0 APRS-Ring1; do mgt-station/ops/release.sh render "$ring" r1 >/dev/null; done
  mgt-station/ops/policy.sh render --out "$T/policies" >/dev/null 2>&1
  (set -a; . "$REPO/tests/fixtures/env.sh"; python3 -I mgt-station/lib/fleetlib.py render-policy station --out "$T/policies/station.json")
  for f in "$T"/build/*.json "$T"/policies/*.json; do python3 -I -m json.tool "$f" >/dev/null; echo "  valid: $(basename "$f")"; done
  [ ! -s "$T/aws.log" ] || { echo "rendering called AWS"; exit 1; }
  for k in mosquitto mosquitto-acl nginx dnsmasq chrony sudoers aws-config enrolld-unit renew-unit renew-timer pi-station-conf; do
    python3 -I mgt-station/lib/stationlib.py render "$k" --env tests/fixtures/station.env > "$T/station-$k"
    echo "  rendered: station $k"
  done
) || rc=1

step "git diff --check"
git diff --check HEAD && echo ok || rc=1

for t in tests/test_*.sh; do
  step "$t"
  bash "$t" || rc=1
done

step "tests/test_enrollsvc.py (enrollment protocol: station service + first-boot agent)"
python3 -W ignore::ResourceWarning tests/test_enrollsvc.py 2>&1 | grep -vE ' (token|enroll)-[a-z]+ ' || true
python3 -W ignore::ResourceWarning tests/test_enrollsvc.py >/dev/null 2>&1 || rc=1
find "$REPO" -name __pycache__ -prune -exec rm -rf {} + 2>/dev/null

step "result"
[ "$rc" = 0 ] && echo "ALL CHECKS PASSED" || echo "FAILURES (see above)"
exit "$rc"
