#!/usr/bin/env bash
# Management station: install into a fake root, rendered configuration, and the
# iotctl wrapper (identity, group membership, audit trail, no stored AWS keys).
source "$(dirname "$0")/lib.sh"
SENV="$REPO/tests/fixtures/station.env"

station_env() {
  export FLEET_SKIP_SYSTEM=1 STATION_ROOT="$T/sroot" FLEET_SYSRUN_LOG="$T/sysrun.log"
  mkdir -p "$T/sroot/etc/nginx"; : > "$FLEET_SYSRUN_LOG"
  printf 'root:x:0:\n' > "$T/sroot/etc/group"; printf 'root:x:0:0::/root:/bin/bash\n' > "$T/sroot/etc/passwd"
  printf 'events {}\nhttp {}\n' > "$T/sroot/etc/nginx/nginx.conf"
}
sf() { echo "$T/sroot$1"; }

test_install_creates_accounts_state_and_configs() {
  station_env
  run_ok "$REPO/mgt-station/install.sh" --env "$SENV"
  grep -qx 'groupadd iot-management' "$FLEET_SYSRUN_LOG"
  grep -qx 'useradd --system --home-dir /var/lib/iot-fleet --no-create-home --shell /usr/sbin/nologin --user-group iot-fleet' "$FLEET_SYSRUN_LOG"
  grep -qx 'systemctl enable --now mosquitto.service dnsmasq.service chrony.service iot-enrolld.service' "$FLEET_SYSRUN_LOG"
  grep -qx 'systemctl enable --now iot-fleet-renew-certs.timer' "$FLEET_SYSRUN_LOG"
  # code installed read-only, workstation files and tests excluded; state private
  assert_file "$(sf /opt/iot-fleet/iotctl)"; [ -x "$(sf /opt/iot-fleet/iotctl)" ] || fail "iotctl not executable"
  assert_file "$(sf /opt/iot-fleet/lib/common.sh)"; assert_file "$(sf /opt/iot-fleet/services/base/components/com.ne2z.platform.HostUpdate/host-prep.sh)"
  assert_no_file "$(sf /opt/iot-fleet/tests)"
  assert_no_file "$(sf /opt/iot-fleet/workstation)"
  assert_eq "$(stat -c %a "$(sf /var/lib/iot-fleet)")" 700
  assert_eq "$(stat -c %a "$(sf /var/log/iot-fleet/audit.log)")" 640
  # CA key root-only, outside iot-fleet's state; public CA published
  assert_eq "$(stat -c %a "$(sf /etc/iot-fleet/private)")" 700
  assert_eq "$(stat -c %a "$(sf /etc/iot-fleet/private/station-ca.key)")" 600
  assert_no_file "$(sf /var/lib/iot-fleet/ca)"
  assert_file "$(sf /var/lib/iot-fleet/ssh/id_ed25519)"
  openssl verify -CAfile "$(sf /etc/iot-fleet/station-ca.pem)" "$(sf /etc/iot-fleet/mqtt/server.crt)" >/dev/null
  openssl x509 -in "$(sf /etc/iot-fleet/mqtt/server.crt)" -noout -ext subjectAltName | grep -q 'DNS:iot-mgmt.example.net'
  grep -q '^iot-enrolld:\$7\$101\$' "$(sf /etc/iot-fleet/mqtt/passwd)"
  ! grep -q "$(cat "$(sf /var/lib/iot-fleet/mqtt/enrolld.secret)")" "$(sf /etc/iot-fleet/mqtt/passwd)" || fail "secret in password file"
  # sudo: the group may run only iotctl, as iot-fleet
  grep -qx '%iot-management ALL=(iot-fleet) /opt/iot-fleet/iotctl' "$(sf /etc/sudoers.d/iot-fleet)"
  grep -qx 'iot-fleet ALL=(root) NOPASSWD: /usr/bin/systemctl reload mosquitto.service' "$(sf /etc/sudoers.d/iot-fleet)"
  grep -qx 'iot-fleet ALL=(root) NOPASSWD: /opt/iot-fleet/renew-certs.sh renew, /opt/iot-fleet/renew-certs.sh renew --force' "$(sf /etc/sudoers.d/iot-fleet)"
  grep -qx 'ExecStart=/opt/iot-fleet/renew-certs.sh renew' "$(sf /etc/systemd/system/iot-fleet-renew-certs.service)"
  grep -qx 'OnCalendar=daily' "$(sf /etc/systemd/system/iot-fleet-renew-certs.timer)"
  grep -q 'exec sudo -u iot-fleet /opt/iot-fleet/iotctl' "$(sf /usr/local/bin/iotctl)"
  # AWS: instance profile, no keys
  ! grep -qi 'aws_access_key_id\|aws_secret' "$(sf /var/lib/iot-fleet/.aws/config)" || fail "keys in aws config"
  grep -q 'include /etc/nginx/streams-enabled/\*.conf;' "$(sf /etc/nginx/nginx.conf)"
}

test_rendered_gateway_only_serves_the_edge_devices() {
  station_env
  run_ok "$REPO/mgt-station/install.sh" --env "$SENV"
  local n; n="$(sf /etc/nginx/streams-enabled/iot-fleet.conf)"
  grep -q 'allow 192.0.2.0/24;' "$n"; grep -q 'allow 198.51.100.0/24;' "$n"; grep -q 'deny all;' "$n"
  grep -q 'listen 192.0.2.10:8883;' "$n"; grep -q 'ssl_preread on;' "$n"
  grep -q 'default invalid.invalid;' "$n"
  ! grep -q 'ssl_certificate' "$n" || fail "pass-through must not terminate TLS"
  grep -q 'data\\.tunneling\\.iot\\.us\\-east\\-1\\.amazonaws\\.com' "$n"
  local d; d="$(sf /etc/dnsmasq.d/iot-fleet.conf)"
  grep -qx 'address=/amazonaws.com/192.0.2.10' "$d"; grep -qx 'no-resolv' "$d"; grep -qx 'listen-address=192.0.2.10' "$d"
  # nothing but AWS resolves or passes: no Ubuntu names, S3 only the fleet's buckets
  ! grep -qi 'ubuntu' "$d" "$n" || fail "an Ubuntu name is reachable"
  assert_eq "$(grep -c '^address=' "$d")" 1
  grep -qF '~^iot\-fleet\-data\-111122223333\.s3\.amazonaws\.com$ $ssl_preread_server_name;' "$n"
  ! grep -qF '[a-z0-9.-]+\.s3' "$n" || fail "wildcard S3 bucket pattern"
  ! grep -q '3142' "$n" || fail "apt cache still published"
  local m; m="$(sf /etc/mosquitto/conf.d/iot-fleet.conf)"
  grep -qx 'listener 8884' "$m"; grep -qx 'allow_anonymous false' "$m"; grep -qx 'listener 1884 127.0.0.1' "$m"
  grep -qx 'pattern write iotfleet/enroll/%u/request' "$(sf /etc/iot-fleet/mqtt/acl)"
  grep -qx 'pattern read iotfleet/enroll/%u/response' "$(sf /etc/iot-fleet/mqtt/acl)"
  grep -qx 'allow 192.0.2.0/24' "$(sf /etc/chrony/conf.d/iot-fleet.conf)"
}

# S3 through the pass-through: only the fleet's buckets and the listed AWS-owned
# Greengrass buckets, by virtual-hosted name; path-style and other buckets refused
test_s3_passthrough_only_fleet_and_listed_buckets() {
  station_env
  local env="$T/station.env"; cp "$SENV" "$env"            # never edit the shared fixture
  echo 'DEVICE_EXTRA_BUCKETS=aws-gg-artifacts-example,second.bucket' >> "$env"
  run_ok "$REPO/mgt-station/install.sh" --env "$env"
  local n; n="$(sf /etc/nginx/streams-enabled/iot-fleet.conf)"
  python3 -I - "$n" <<'EOF'
import re, sys
conf = open(sys.argv[1]).read()
pats = [re.compile(p) for p in re.findall(r"^\s*~(\S+) \$ssl_preread_server_name;$", conf, re.M)]
ok = lambda h: any(p.match(h) for p in pats)
for h in ("iot-fleet-data-111122223333.s3.amazonaws.com", "iot-fleet-data-111122223333.s3.us-east-1.amazonaws.com",
          "iot-fleet-artifacts-111122223333.s3-us-east-1.amazonaws.com", "aws-gg-artifacts-example.s3.us-east-1.amazonaws.com",
          "second.bucket.s3.amazonaws.com", "abc123-ats.iot.us-east-1.amazonaws.com", "logs.us-east-1.amazonaws.com"):
    assert ok(h), h
for h in ("s3.us-east-1.amazonaws.com", "s3.amazonaws.com", "evil-bucket.s3.amazonaws.com",
          "iot-fleet-data-111122223333.s3.amazonaws.com.evil.example", "x.iot-fleet-data-111122223333.s3.amazonaws.com",
          "snapshot.ubuntu.com", "archive.ubuntu.com", "secondxbucket.s3.amazonaws.com"):
    assert not ok(h), h
assert "$iot_fleet_upstream" in conf.split("log_format", 1)[1].split("\n", 1)[0], "SNI log lacks the upstream"
EOF
  sed -i 's/^DEVICE_EXTRA_BUCKETS=.*/DEVICE_EXTRA_BUCKETS=Bad_Bucket/' "$env"
  run_fail "$REPO/mgt-station/install.sh" --env "$env"
  assert_contains "$OUT" "DEVICE_EXTRA_BUCKETS"
}

# devices: the station by IP only; no apt cache, no network package sources
test_devices_reach_only_the_station_by_ip() {
  station_env
  run_ok "$REPO/mgt-station/install.sh" --env "$SENV"
  assert_eq "$(grep '^STATION_HOST=' "$(sf /etc/iot-fleet/public/station.conf)")" "STATION_HOST=192.0.2.10"
  assert_no_file "$(sf /etc/apt-cacher-ng/zz-iot-fleet.conf)"
  ! grep -q apt-cacher "$FLEET_SYSRUN_LOG" || fail "apt-cacher-ng still managed"
  local r; r="$(bash "$REPO/edge/host-prep.sh" show-file iot-firewall-refresh)"
  ! grep -q 'getent\|leases\|3142\|Proxy' <<<"$r" || fail "firewall refresh still resolves names or sets an apt proxy"
  assert_not_contains "$(bash "$REPO/edge/host-prep.sh" show-file firewall.nft)" '3142'
  assert_not_contains "$(bash "$REPO/edge/host-prep.sh" show-file firewall.nft)" 'firstboot_dns'
}

test_reinstall_keeps_ca_keys_and_tokens() {
  station_env
  run_ok "$REPO/mgt-station/install.sh" --env "$SENV"
  local ca key crt; ca="$(sha256sum "$(sf /etc/iot-fleet/private/station-ca.key)")"; key="$(sha256sum "$(sf /var/lib/iot-fleet/ssh/id_ed25519)")"
  crt="$(sha256sum "$(sf /etc/iot-fleet/mqtt/server.crt)")"
  run_ok "$REPO/mgt-station/install.sh" --env "$SENV"
  assert_eq "$(sha256sum "$(sf /etc/iot-fleet/private/station-ca.key)")" "$ca"
  assert_eq "$(sha256sum "$(sf /etc/iot-fleet/mqtt/server.crt)")" "$crt" "(broker certificate not due, so not reissued)"
  assert_eq "$(sha256sum "$(sf /var/lib/iot-fleet/ssh/id_ed25519)")" "$key"
  assert_eq "$(grep -c '^iot-enrolld:' "$(sf /etc/iot-fleet/mqtt/passwd)")" 1
}

test_rolesanywhere_uses_certificate_not_keys() {
  station_env
  sed 's/^CRED_MODE=ec2/CRED_MODE=rolesanywhere/' "$SENV" > "$T/ra.env"
  # First run: the RA_* ARNs come from bootstrap step 8, which needs the CA created here,
  # so the install must succeed without them, create the CA, and leave AWS unconfigured.
  run_ok "$REPO/mgt-station/install.sh" --env "$T/ra.env"
  assert_contains "$OUT" "Roles Anywhere ARNs (RA_*) not set yet"
  assert_file "$(sf /etc/iot-fleet/rolesanywhere-ca.pem)"
  [ ! -e "$(sf /var/lib/iot-fleet/.aws/config)" ] || fail "AWS config written before RA_* ARNs exist"
  cat >> "$T/ra.env" <<'EOF'
RA_TRUST_ANCHOR_ARN=arn:aws:rolesanywhere:us-east-1:111122223333:trust-anchor/00000000-0000-4000-8000-000000000001
RA_PROFILE_ARN=arn:aws:rolesanywhere:us-east-1:111122223333:profile/00000000-0000-4000-8000-000000000002
RA_ROLE_ARN=arn:aws:iam::111122223333:role/IoTFleetStationRole
EOF
  run_ok "$REPO/mgt-station/install.sh" --env "$T/ra.env"
  grep -q '^credential_process = /usr/local/bin/aws_signing_helper credential-process --certificate /var/lib/iot-fleet/rolesanywhere/current/cert.pem --private-key /var/lib/iot-fleet/rolesanywhere/current/key.pem' "$(sf /var/lib/iot-fleet/.aws/config)"
  openssl verify -CAfile "$(sf /etc/iot-fleet/rolesanywhere-ca.pem)" "$(sf /var/lib/iot-fleet/rolesanywhere/current/cert.pem)" >/dev/null
  openssl x509 -in "$(sf /var/lib/iot-fleet/rolesanywhere/current/cert.pem)" -noout -ext basicConstraints | grep -q 'CA:FALSE'
  assert_eq "$(stat -c %a "$(sf /etc/iot-fleet/private/rolesanywhere-ca.key)")" 600
  assert_no_file "$(sf /var/lib/iot-fleet/rolesanywhere/ca.key)"
  assert_no_aws
}

test_install_refuses_unsafe_station_env() {
  station_env
  sed 's#^EDGE_NETWORKS=.*#EDGE_NETWORKS=0.0.0.0/0#' "$SENV" > "$T/open.env"
  run_fail "$REPO/mgt-station/install.sh" --env "$T/open.env"
  assert_contains "$OUT" "EDGE_NETWORKS"
  { cat "$SENV"; echo "AWS_ACCESS_KEY_ID=AKIAEXAMPLEEXAMPLE00"; } > "$T/keys.env"
  run_fail "$REPO/mgt-station/install.sh" --env "$T/keys.env"
  assert_contains "$OUT" "static AWS credentials are not allowed"
  assert_eq "$(cat "$FLEET_SYSRUN_LOG")" ""
}

# ---------------------------------------------------------------- iotctl
iotctl_env() {
  mkdir -p "$T/bin" "$T/istate/.aws"
  cat > "$T/bin/id" <<'EOF'
#!/bin/bash
case "$*" in
  -un) echo "$FAKE_SVC_USER" ;;
  "-nG alice") echo "alice iot-management" ;;
  "-nG bob") echo "bob users" ;;
  *) exec /usr/bin/id "$@" ;;
esac
EOF
  printf '#!/bin/sh\nexit 0\n' > "$T/bin/logger"; chmod +x "$T/bin/"*
  export FAKE_SVC_USER=iot-fleet IOTCTL_SERVICE_USER=iot-fleet IOTCTL_FLEET="$REPO/mgt-station" IOTCTL_STATE="$T/istate" \
    IOTCTL_ENV="$SENV" IOTCTL_AUDIT_LOG="$T/audit.log" IOTCTL_TEST_PATH="$T/bin:$REPO/tests/fakes"
  export PATH="$T/bin:$PATH"; : > "$T/audit.log"
}
ICTL="$REPO/mgt-station/iotctl"

test_iotctl_requires_a_named_member_via_sudo() {
  iotctl_env
  FAKE_SVC_USER=alice run_fail "$ICTL" token list
  assert_contains "$OUT" "do not call this file directly"
  run_fail env -u SUDO_USER "$ICTL" token list
  assert_contains "$OUT" "named person"
  SUDO_USER=root run_fail "$ICTL" token list
  assert_contains "$OUT" "use your own account"
  SUDO_USER=bob run_fail "$ICTL" token list
  assert_contains "$OUT" "bob is not a member of iot-management"
  assert_eq "$(cat "$T/audit.log")" ""
}

test_iotctl_audits_each_command_with_the_person() {
  iotctl_env
  SUDO_USER=alice run_ok "$ICTL" token create --note "card 7"
  local tok; tok="$(grep -E '^[0-9a-f]{16}\.' <<<"$OUT")"
  [ -n "$tok" ] || fail "no token printed: $OUT"
  grep -q 'actor=alice pid=[0-9]* start cmd=token enroll' "$T/audit.log" || grep -q "actor=alice pid=[0-9]* start cmd=token" "$T/audit.log" || fail "no start entry: $(cat "$T/audit.log")"
  grep -q 'actor=alice .* end cmd=token rc=0' "$T/audit.log"
  ! grep -qF "${tok#*.}" "$T/audit.log" || fail "token secret in the audit log"
  grep -q '"created_by": "alice"' "$T/istate/enroll/tokens/"*.json
  SUDO_USER=alice run_fail "$ICTL" bash -c id
  assert_contains "$OUT" "unknown command"
  grep -q 'actor=alice .* denied cmd=bash' "$T/audit.log"
  SUDO_USER=alice run_ok "$ICTL" audit 3
  assert_contains "$OUT" "actor=alice"
}

test_iotctl_passes_actor_into_aws_records() {
  iotctl_env
  mkdir -p "$T/istate/releases"
  FLEET_STATE_DIR="$T/istate" write_manifest r1 1.1.0 1.1.0 N0CALL-10
  SUDO_USER=alice run_ok "$ICTL" release render APRS-Canary r1
  grep -q '"actor": "alice"' "$T/istate/build/deploy-APRS-Canary-r1.json"
}

test_iotctl_refuses_stored_aws_keys() {
  iotctl_env
  printf '[default]\naws_access_key_id = AKIAEXAMPLEEXAMPLE00\n' > "$T/istate/.aws/credentials"
  SUDO_USER=alice run_fail "$ICTL" token list
  assert_contains "$OUT" "static AWS credentials found"
}

run_tests
