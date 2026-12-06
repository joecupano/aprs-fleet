#!/usr/bin/env bash
# Management station certificates: mgt-station/renew-certs.sh (issue, renew, status),
# root-only CA keys, migration from the older layout, and `iotctl station`.
source "$(dirname "$0")/lib.sh"
SENV="$REPO/tests/fixtures/station.env"
RC="$REPO/mgt-station/renew-certs.sh"

station_env() {
  export FLEET_SKIP_SYSTEM=1 STATION_ROOT="$T/sroot" FLEET_SYSRUN_LOG="$T/sysrun.log"
  mkdir -p "$T/sroot/etc/nginx"; : > "$FLEET_SYSRUN_LOG"
  printf 'root:x:0:\n' > "$T/sroot/etc/group"; printf 'root:x:0:0::/root:/bin/bash\n' > "$T/sroot/etc/passwd"
  printf 'events {}\nhttp {}\n' > "$T/sroot/etc/nginx/nginx.conf"
}
sf() { echo "$T/sroot$1"; }
RAD=/var/lib/iot-fleet/rolesanywhere

# A Roles Anywhere station with AWS configured (both install runs done).
ra_station() {
  station_env
  sed 's/^CRED_MODE=ec2/CRED_MODE=rolesanywhere/' "$SENV" > "$T/ra.env"
  run_ok "$REPO/mgt-station/install.sh" --env "$T/ra.env"
  cat >> "$T/ra.env" <<'EOF'
RA_TRUST_ANCHOR_ARN=arn:aws:rolesanywhere:us-east-1:111122223333:trust-anchor/00000000-0000-4000-8000-000000000001
RA_PROFILE_ARN=arn:aws:rolesanywhere:us-east-1:111122223333:profile/00000000-0000-4000-8000-000000000002
RA_ROLE_ARN=arn:aws:iam::111122223333:role/IoTFleetStationRole
EOF
  run_ok "$REPO/mgt-station/install.sh" --env "$T/ra.env"
}
sts_ok()     { rules <<<'[{"match": ["sts get-caller-identity"], "stdout": "arn:aws:sts::111122223333:assumed-role/IoTFleetStationRole/station"}]'; }
sts_denied() { rules <<<'[{"match": ["sts get-caller-identity"], "stderr": "AccessDeniedException", "exit": 255}]'; }
current() { readlink "$(sf $RAD/current)"; }
fp() { openssl x509 -in "$1" -noout -fingerprint -sha256; }

test_renew_does_nothing_when_not_due() {
  ra_station
  local before; before="$(current)"; : > "$FLEET_SYSRUN_LOG"
  run_ok "$RC" renew
  assert_eq "$(current)" "$before"
  assert_no_aws
  assert_not_contains "$(cat "$FLEET_SYSRUN_LOG")" "try-restart"
}

test_ra_renewal_tries_new_pair_then_switches_and_keeps_previous() {
  ra_station; sts_ok
  local old oldkey; old="$(current)"; oldkey="$(sha256sum < "$(sf $RAD/current/key.pem)")"
  sleep 1                                               # certificate directories are named by the second
  RENEW_DAYS=400 run_ok "$RC" renew                     # 365-day certificate is now "due"
  assert_aws_count "sts get-caller-identity" 1
  [ "$(current)" != "$old" ] || fail "current was not switched"
  [ "$(sha256sum < "$(sf $RAD/current/key.pem)")" != "$oldkey" ] || fail "renewal reused the old key"
  openssl verify -CAfile "$(sf /etc/iot-fleet/rolesanywhere-ca.pem)" "$(sf $RAD/current/cert.pem)" >/dev/null
  assert_file "$(sf $RAD/$old/cert.pem)"                # previous pair kept for rollback
  assert_no_file "$(sf $RAD/$(current)/aws-config)"
  grep -q 'renew-certs renewed Roles Anywhere certificate' "$(sf /var/log/iot-fleet/audit.log)"
  # a further renewal prunes the oldest pair, keeping the new and the previous one
  local second; second="$(current)"; sleep 1
  run_ok "$RC" renew --force
  assert_eq "$(ls "$(sf $RAD/certs)" | wc -l | tr -d ' ')" 2
  assert_no_file "$(sf $RAD/$old)"
  assert_file "$(sf $RAD/$second/cert.pem)"
}

test_ra_renewal_keeps_current_when_aws_refuses_new_pair() {
  ra_station; sts_denied
  local old oldfp; old="$(current)"; oldfp="$(fp "$(sf $RAD/current/cert.pem)")"; sleep 1
  run_fail "$RC" renew --force
  assert_contains "$OUT" "FAILED to renew Roles Anywhere certificate"
  assert_eq "$(current)" "$old"
  assert_eq "$(fp "$(sf $RAD/current/cert.pem)")" "$oldfp"
  assert_eq "$(ls "$(sf $RAD/certs)" | wc -l | tr -d ' ')" 1 "(the refused pair is removed)"
}

test_broker_renewal_restarts_mosquitto_and_keeps_ca() {
  station_env
  run_ok "$REPO/mgt-station/install.sh" --env "$SENV"
  local key ca; key="$(sha256sum < "$(sf /etc/iot-fleet/mqtt/server.key)")"; ca="$(sha256sum < "$(sf /etc/iot-fleet/private/station-ca.key)")"
  : > "$FLEET_SYSRUN_LOG"
  RENEW_DAYS=900 run_ok "$RC" renew
  [ "$(sha256sum < "$(sf /etc/iot-fleet/mqtt/server.key)")" != "$key" ] || fail "broker key not replaced"
  assert_eq "$(sha256sum < "$(sf /etc/iot-fleet/private/station-ca.key)")" "$ca"
  openssl verify -CAfile "$(sf /etc/iot-fleet/station-ca.pem)" "$(sf /etc/iot-fleet/mqtt/server.crt)" >/dev/null
  grep -qx 'systemctl try-restart mosquitto.service' "$FLEET_SYSRUN_LOG"
  assert_eq "$(stat -c %a "$(sf /etc/iot-fleet/mqtt/server.key)")" 640
  assert_no_aws
}

test_broker_reissued_when_station_address_changes() {
  station_env
  run_ok "$REPO/mgt-station/install.sh" --env "$SENV"
  sed 's/^STATION_HOST=.*/STATION_HOST=192.0.2.10/' "$SENV" > "$T/ip.env"
  run_ok "$REPO/mgt-station/install.sh" --env "$T/ip.env"
  openssl x509 -in "$(sf /etc/iot-fleet/mqtt/server.crt)" -noout -ext subjectAltName | grep -q 'IP Address:192.0.2.10'
  assert_contains "$OUT" "address changed"
}

test_install_migrates_old_layout_without_changing_cas() {
  ra_station
  local sca rca; sca="$(sha256sum < "$(sf /etc/iot-fleet/private/station-ca.key)")"; rca="$(sha256sum < "$(sf /etc/iot-fleet/private/rolesanywhere-ca.key)")"
  # rebuild the layout an older install.sh left behind
  local S; S="$(sf /var/lib/iot-fleet)"
  mkdir -p "$S/ca"; mv "$(sf /etc/iot-fleet/private/station-ca.key)" "$S/ca/ca.key"; cp "$(sf /etc/iot-fleet/station-ca.pem)" "$S/ca/ca.pem"
  mv "$(sf /etc/iot-fleet/private/rolesanywhere-ca.key)" "$S/rolesanywhere/ca.key"; cp "$(sf /etc/iot-fleet/rolesanywhere-ca.pem)" "$S/rolesanywhere/ca.pem"
  local cur; cur="$(current)"; mv "$S/rolesanywhere/$cur/cert.pem" "$S/rolesanywhere/$cur/key.pem" "$S/rolesanywhere/"
  rm -rf "$S/rolesanywhere/current" "$S/rolesanywhere/certs"
  run_ok "$REPO/mgt-station/install.sh" --env "$T/ra.env"
  assert_contains "$OUT" "moved the station CA key"
  assert_eq "$(sha256sum < "$(sf /etc/iot-fleet/private/station-ca.key)")" "$sca"
  assert_eq "$(sha256sum < "$(sf /etc/iot-fleet/private/rolesanywhere-ca.key)")" "$rca"
  assert_no_file "$S/ca"; assert_no_file "$S/rolesanywhere/ca.key"; assert_no_file "$S/rolesanywhere/cert.pem"
  openssl verify -CAfile "$(sf /etc/iot-fleet/rolesanywhere-ca.pem)" "$(sf $RAD/current/cert.pem)" >/dev/null
  [[ "$(current)" =~ ^certs/[0-9]{8}T[0-9]{6}Z$ ]] || fail "unexpected current: $(current)"
  assert_no_aws
}

test_install_refuses_to_replace_a_lost_ca_key() {
  station_env
  run_ok "$REPO/mgt-station/install.sh" --env "$SENV"
  rm "$(sf /etc/iot-fleet/private/station-ca.key)"
  run_fail "$REPO/mgt-station/install.sh" --env "$SENV"
  assert_contains "$OUT" "Restore /etc/iot-fleet/private from backup"
}

test_renew_refuses_symlinked_state() {
  ra_station
  mkdir -p "$T/elsewhere"; rm -rf "$(sf $RAD/certs)"; ln -s "$T/elsewhere" "$(sf $RAD/certs)"
  run_fail "$RC" renew --force
  assert_contains "$OUT" "symbolic link"
  assert_eq "$(ls -A "$T/elsewhere")" ""
}

test_status_and_warn() {
  ra_station
  run_ok "$RC" status
  assert_contains "$OUT" "Roles Anywhere client"
  assert_contains "$OUT" "enrollment broker"
  assert_contains "$OUT" " ok"
  run_ok "$RC" warn
  assert_eq "$OUT" ""
  WARN_DAYS=400 run_ok "$RC" warn
  assert_contains "$OUT" "Roles Anywhere client certificate expires in"
}

test_renew_rejects_bad_arguments() {
  station_env
  run_ok "$REPO/mgt-station/install.sh" --env "$SENV"
  run_fail "$RC" renew --days 3
  assert_contains "$OUT" "usage: renew-certs.sh renew [--force]"
}

# ---------------------------------------------------------------- iotctl station
iotctl_env() {
  mkdir -p "$T/bin" "$T/istate/.aws"
  printf '#!/bin/bash\ncase "$*" in -un) echo iot-fleet ;; "-nG alice") echo "alice iot-management" ;; *) exec /usr/bin/id "$@" ;; esac\n' > "$T/bin/id"
  printf '#!/bin/sh\nexit 0\n' > "$T/bin/logger"
  printf '#!/bin/sh\necho "sudo $*" >> "%s"\n' "$T/sudo.log" > "$T/bin/sudo"
  chmod +x "$T/bin/"*
  export IOTCTL_SERVICE_USER=iot-fleet IOTCTL_FLEET="$REPO/mgt-station" IOTCTL_STATE="$T/istate" \
    IOTCTL_ENV="$SENV" IOTCTL_AUDIT_LOG="$T/audit.log" IOTCTL_TEST_PATH="$T/bin:$REPO/tests/fakes"
  export PATH="$T/bin:$PATH"; : > "$T/audit.log"; : > "$T/sudo.log"
}

test_iotctl_station_renew_uses_exact_sudo_rule() {
  iotctl_env
  SUDO_USER=alice run_ok "$REPO/mgt-station/iotctl" station renew-certs --force
  grep -qx "sudo -n $REPO/mgt-station/renew-certs.sh renew --force" "$T/sudo.log"
  grep -q 'actor=alice .* start cmd=station sudo -n .*/renew-certs.sh renew --force' "$T/audit.log"
  SUDO_USER=alice run_fail "$REPO/mgt-station/iotctl" station renew-certs --days 1
  assert_contains "$OUT" "usage: iotctl station renew-certs [--force]"
  assert_eq "$(wc -l < "$T/sudo.log" | tr -d ' ')" 1
}

run_tests
