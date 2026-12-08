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
for f in iot-rotate-device iot-staged-upgrade iot-firewall-refresh iot-wifi iot-growfs; do      # files embedded in host-prep.sh
  bash edge/host-prep.sh show-file "$f" | bash -n || { echo "syntax error: embedded $f"; rc=1; }
done
[ "$rc" = 0 ] && echo ok

step "python compile"
T0="$(mktemp -d)"; bash edge/host-prep.sh show-file iot-firstboot > "$T0/iot_firstboot.py"
bash edge/host-prep.sh show-file iot-jobs-agent > "$T0/iot_jobs_agent.py"
python3 -I -m py_compile mgt-station/lib/fleetlib.py mgt-station/lib/enrollsvc.py mgt-station/lib/stationlib.py mgt-station/services/aprs/components/com.ne2z.aprs.Uploader/uploader.py mgt-station/services/aprs/components/com.ne2z.aprs.Receiver/unpack-runtime.py \
  tests/fakes/aws tests/test_enrollsvc.py tests/test_jobs_agent.py "$T0/iot_firstboot.py" "$T0/iot_jobs_agent.py" && echo ok || rc=1
rm -rf "$T0"
find "$REPO" -name __pycache__ -prune -exec rm -rf {} + 2>/dev/null

step "render generated JSON with synthetic values"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
(
  set -e
  export FLEET_STATE_DIR="$T" FLEET_ENV_FILE="$REPO/tests/fixtures/env.sh" PATH="$REPO/tests/fakes:$PATH"
  export FAKE_AWS_LOG="$T/aws.log" FAKE_AWS_STATE="$T/fake"
  mkdir -p "$T/releases/aprs" "$T/releases/base"
  printf 'SERVICE=APRS\nRELEASE=r1\nCOMPONENT=com.ne2z.aprs.Receiver=2.0.0\nCOMPONENT=com.ne2z.aprs.Uploader=2.0.0\nCONFIG_MYCALL=N0CALL-10\n' > "$T/releases/aprs/r1.env"
  printf 'SERVICE=Base\nRELEASE=r1\nCOMPONENT=aws.greengrass.SecureTunneling=2.0.1\nCOMPONENT=aws.greengrass.SystemLogForwarder=1.0.3\nCOMPONENT=com.ne2z.platform.HostUpdate=1.0.0\n' > "$T/releases/base/r1.env"
  for ring in $(python3 -I mgt-station/lib/fleetlib.py rings --services mgt-station/services); do mgt-station/ops/release.sh render "$ring" r1 >/dev/null; done
  mgt-station/ops/policy.sh render --out "$T/policies" >/dev/null 2>&1
  (set -a; . "$REPO/tests/fixtures/env.sh"; python3 -I mgt-station/lib/fleetlib.py render-policy station --out "$T/policies/station.json")
  for f in "$T"/build/*.json "$T"/policies/*.json; do python3 -I -m json.tool "$f" >/dev/null; echo "  valid: $(basename "$f")"; done
  [ ! -s "$T/aws.log" ] || { echo "rendering called AWS"; exit 1; }
  for k in mosquitto mosquitto-acl nginx dnsmasq chrony sudoers aws-config enrolld-unit renew-unit renew-timer edge-station-conf; do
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

step "tests/test_jobs_agent.py (device jobs agent: allow-list, reboot across boots, rotation hand-off)"
python3 -W ignore::ResourceWarning tests/test_jobs_agent.py 2>&1 | grep -vE 'iotfleet-[A-Za-z0-9_-]+: [A-Z_]+$' || true
python3 -W ignore::ResourceWarning tests/test_jobs_agent.py >/dev/null 2>&1 || rc=1
find "$REPO" -name __pycache__ -prune -exec rm -rf {} + 2>/dev/null

step "documentation links (files and #anchors)"
python3 -I tests/check_doc_links.py || rc=1

step "result"
[ "$rc" = 0 ] && echo "ALL CHECKS PASSED" || echo "FAILURES (see above)"
exit "$rc"
