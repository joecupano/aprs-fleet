#!/usr/bin/env bash
# Repository layout: each top-level folder holds what runs in one place.
#   workstation/   the administrator workstation (runs from the checkout)
#   mgt-station/   the management station (copied to /opt/iot-fleet by install.sh)
#   edge/          edge devices: host baseline (built into images) and session checks
# Shared files are copied, not shared; the copies must stay identical.
source "$(dirname "$0")/lib.sh"

# original|copy
COPIES=(
  "mgt-station/lib/common.sh|workstation/lib/common.sh"
  "mgt-station/lib/fleetlib.py|workstation/lib/fleetlib.py"
  "mgt-station/ops/policy.sh|workstation/lib/policy.sh"
  "edge/host-prep.sh|mgt-station/services/base/components/com.ne2z.platform.HostUpdate/host-prep.sh"
)

test_copies_are_identical() {
  local p a b bad=""
  for p in "${COPIES[@]}"; do
    a="${p%%|*}" b="${p#*|}"
    cmp -s "$REPO/$a" "$REPO/$b" || bad+="
      $a and $b differ. Keep the one you edited and copy it over the other, e.g.: cp $a $b"
  done
  [ -z "$bad" ] || fail "copies differ:$bad"
}

test_old_top_level_folders_are_gone() {
  local d
  for d in station ops lib bin components deployments org image device pi-setup pi; do
    [ ! -e "$REPO/$d" ] || fail "$d/ is back at the top level"
  done
  ! ls "$REPO"/[0-9]_*.sh >/dev/null 2>&1 || fail "numbered scripts at the top level"
}

# mgt-station/ works on its own: install.sh copies only it to the station.
test_mgt_station_works_on_its_own() {
  cp -r "$REPO/mgt-station" "$T/ms"
  export FLEET_SKIP_SYSTEM=1 STATION_ROOT="$T/sroot" FLEET_SYSRUN_LOG="$T/sysrun.log"
  mkdir -p "$T/sroot/etc/nginx"; : > "$FLEET_SYSRUN_LOG"
  printf 'root:x:0:\n' > "$T/sroot/etc/group"; printf 'root:x:0:0::/root:/bin/bash\n' > "$T/sroot/etc/passwd"
  printf 'events {}\nhttp {}\n' > "$T/sroot/etc/nginx/nginx.conf"
  run_ok "$T/ms/install.sh" --env "$REPO/tests/fixtures/station.env"
  local F="$T/sroot/opt/iot-fleet"
  assert_file "$F/iotctl"; assert_file "$F/renew-certs.sh"; assert_file "$F/ops/release.sh"
  assert_file "$F/lib/common.sh"; assert_file "$F/services/base/components/com.ne2z.platform.HostUpdate/host-prep.sh"; assert_file "$F/bin/localproxy"
  assert_no_file "$F/workstation"; assert_no_file "$F/tests"; assert_no_file "$F/mgt-station"
  grep -q "exec sudo -u iot-fleet /opt/iot-fleet/iotctl" "$T/sroot/usr/local/bin/iotctl"
  # the published baseline checksum is the Pi's
  assert_eq "$(cut -c1-64 "$T/sroot/etc/iot-fleet/public/host-prep.sha256")" "$(sha256sum "$REPO/edge/host-prep.sh" | cut -c1-64)"
  # a stale file from an older layout is removed on re-install
  mkdir -p "$F/station"; touch "$F/station/iotctl"
  run_ok "$T/ms/install.sh" --env "$REPO/tests/fixtures/station.env"
  assert_no_file "$F/station"
  run_ok "$T/ms/ops/policy.sh" render --out "$T/pol"
  assert_file "$T/pol/thing.json"
  write_manifest r1 1.1.0 1.1.0 N0CALL-10
  run_ok "$T/ms/ops/release.sh" render APRS-Canary r1
  write_base_manifest b1 2.0.1
  run_ok "$T/ms/ops/release.sh" render Base-Canary b1
}

# workstation/ needs only itself, edge/ (the device baseline it puts in images)
# and the service registry mgt-station/services/ (rings, data prefixes for policies).
test_workstation_works_with_only_edge_and_registry() {
  mkdir -p "$T/repo/mgt-station"; cp -r "$REPO/workstation" "$REPO/edge" "$T/repo/"
  cp -r "$REPO/mgt-station/services" "$T/repo/mgt-station/"
  run_ok "$T/repo/workstation/lib/policy.sh" render --out "$T/pol"
  assert_file "$T/pol/thing.json"; assert_file "$T/pol/fleet-scp.json"
  # Step 3.9: a relative CA path is read from where you ran it, not workstation/
  mkdir -p "$T/here"; echo "not a certificate" > "$T/here/ca.pem"
  OUT="$(cd "$T/here" && "$T/repo/workstation/8_create_station-role.sh" rolesanywhere ca.pem 2>&1)" && fail "accepted a non-CA file"
  assert_contains "$OUT" "is not a CA certificate"
}

run_tests
