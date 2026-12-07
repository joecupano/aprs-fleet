#!/usr/bin/env bash
# Edge host baseline (edge/host-prep.sh, Ubuntu 24.04 on Pi and NUC): single
# iot-admin account, station-only firewall, wired-only network, localhost-only
# sshd, pinned Greengrass nucleus lite, hardware access for components, purged
# packages, first-boot units, the patch helper and the pi-gen image stage.
# Fake filesystem root.
source "$(dirname "$0")/lib.sh"
HP="$REPO/edge/host-prep.sh"

host_env() {
  export FLEET_SKIP_SYSTEM=1 FLEET_HOST_ROOT="$T/root" APT_LOG="$T/apt.log" FLEET_SYSRUN_LOG="$T/sysrun.log"
  mkdir -p "$T/root/etc" "$T/bin" "$T/in/greengrass"; : > "$APT_LOG"; : > "$FLEET_SYSRUN_LOG"
  printf 'root:x:0:0::/root:/bin/bash\nggc_user:x:998:998::/nonexistent:/usr/sbin/nologin\n' > "$T/root/etc/passwd"
  printf 'ID=ubuntu\nVERSION_ID="24.04"\nVERSION_CODENAME=noble\n' > "$T/root/etc/os-release"
  for c in apt-get dpkg-query sudo shutdown; do :; done
  cat > "$T/bin/apt-get" <<'EOF'
#!/bin/bash
echo "apt-get $*" >> "$APT_LOG"
case " $* " in *" -s "*) echo "Inst libssl3t64 [3.0.13-0ubuntu3.1] (3.0.13-0ubuntu3.4 Ubuntu:24.04/noble-updates [arm64])" ;; esac
EOF
  printf '#!/bin/bash\necho "2.0.1-1"\n' > "$T/bin/dpkg-query"
  printf '#!/bin/bash\necho "shutdown $*" >> "$APT_LOG"\n' > "$T/bin/shutdown"
  chmod +x "$T/bin/"*; export PATH="$T/bin:$PATH"
  # station inputs (as found in the image bundle)
  printf 'STATION_HOST=iot-mgmt.example.net\nSTATION_ENROLL_PORT=8884\n' > "$T/in/station.conf"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$T/in/ca.key" \
    -subj "/CN=station CA" -days 2 -out "$T/in/station-ca.pem" 2>/dev/null
  ssh-keygen -q -t ed25519 -N '' -C 'iot-fleet@station' -f "$T/in/station-key"
  echo "fake deb" > "$T/in/greengrass/aws-greengrass-lite_2.2.0_arm64.deb"
  cp "$T/in/station-ca.pem" "$T/in/greengrass/AmazonRootCA1.pem"
  cat > "$T/in/greengrass/artifacts.lock" <<EOF
GREENGRASS_LITE_VERSION=2.2.0
GREENGRASS_LITE_PACKAGE=aws-greengrass-lite
GREENGRASS_LITE_DEB=aws-greengrass-lite_2.2.0_arm64.deb
GREENGRASS_LITE_SHA256=$(sha256sum "$T/in/greengrass/aws-greengrass-lite_2.2.0_arm64.deb" | cut -c1-64)
AMAZON_ROOT_CA1_SHA256=$(sha256sum "$T/in/greengrass/AmazonRootCA1.pem" | cut -c1-64)
EOF
}
first_apply() { run_ok bash "$HP" apply --platform "${PLATFORM:-rpi}" "$@" --station-conf "$T/in/station.conf" --station-ca "$T/in/station-ca.pem" \
  --station-key "$T/in/station-key.pub" --greengrass "$T/in/greengrass"; }
f() { echo "$T/root$1"; }

test_check_is_non_mutating_and_reports_drift() {
  host_env
  local before; before="$(find "$T/root" | sort)"
  run_fail bash "$HP" check
  assert_contains "$OUT" "station.conf missing"
  assert_contains "$OUT" "iot-admin authorized_keys missing"
  assert_contains "$OUT" "file /etc/iot-fleet/firewall.nft differs or is missing"
  assert_eq "$(find "$T/root" | sort)" "$before" "(check changed the filesystem)"
  assert_eq "$(cat "$FLEET_SYSRUN_LOG")" ""
}

test_first_apply_requires_station_inputs() {
  host_env
  run_fail bash "$HP" apply
  assert_contains "$OUT" "first apply needs --platform rpi|nuc"
  run_fail bash "$HP" apply --platform pi
  assert_contains "$OUT" "--platform must be rpi or nuc"
  run_fail bash "$HP" apply --platform rpi
  assert_contains "$OUT" "first apply needs --station-conf"
  ssh-keygen -q -t rsa -b 2048 -N '' -f "$T/rsa"
  run_fail bash "$HP" apply --platform rpi --station-conf "$T/in/station.conf" --station-ca "$T/in/station-ca.pem" \
    --station-key "$T/rsa.pub" --greengrass "$T/in/greengrass"
  assert_contains "$OUT" "ssh-ed25519"
  printf 'STATION_HOST=$(id)\n' > "$T/bad.conf"
  run_fail bash "$HP" apply --platform rpi --station-conf "$T/bad.conf"
  assert_contains "$OUT" "station.conf"
  echo tampered >> "$T/in/greengrass/aws-greengrass-lite_2.2.0_arm64.deb"
  run_fail bash "$HP" apply --platform rpi --station-conf "$T/in/station.conf" --station-ca "$T/in/station-ca.pem" \
    --station-key "$T/in/station-key.pub" --greengrass "$T/in/greengrass"
  assert_contains "$OUT" "sha256 mismatch"
  assert_no_file "$(f /home/iot-admin/.ssh/authorized_keys)"
}

test_apply_builds_single_account_station_only_baseline() {
  host_env
  first_apply
  assert_contains "$OUT" "no drift"
  # one account: iot-admin, key-only, only the station key, only from localhost
  local ak; ak="$(f /home/iot-admin/.ssh/authorized_keys)"
  assert_eq "$(stat -c %a "$ak")" 600
  assert_eq "$(grep -c . "$ak")" 1
  grep -q '^from="127.0.0.1,::1",no-agent-forwarding,no-port-forwarding,no-X11-forwarding ssh-ed25519 ' "$ak"
  grep -qx 'useradd --create-home --home-dir /home/iot-admin --shell /bin/bash --comment IoT fleet management iot-admin' "$FLEET_SYSRUN_LOG"
  grep -qx 'passwd -l iot-admin' "$FLEET_SYSRUN_LOG"
  grep -qx 'iot-admin ALL=(ALL) NOPASSWD: ALL' "$(f /etc/sudoers.d/iot-admin)"
  ! ls "$(f /etc/sudoers.d)" | grep -qvE '^iot-(admin|wifi)$' || fail "unexpected sudoers files"
  # components may only read WiFi scan results as root
  assert_eq "$(grep -v '^#' "$(f /etc/sudoers.d/iot-wifi)")" "ggc_user ALL=(root) NOPASSWD: /usr/local/sbin/iot-wifi scan"
  # sshd: localhost (tunnel) only, key-only, iot-admin only
  local sd; sd="$(f /etc/ssh/sshd_config.d/10-iot-fleet.conf)"
  for l in 'ListenAddress 127.0.0.1' 'ListenAddress ::1' 'AllowUsers iot-admin' 'PasswordAuthentication no' 'PermitRootLogin no'; do
    grep -qx "$l" "$sd" || fail "sshd lacks: $l"
  done
  # firewall: inbound dropped, outbound only to the station set
  local fw; fw="$(f /etc/iot-fleet/firewall.nft)"
  grep -q 'type filter hook input priority filter; policy drop;' "$fw"
  grep -q 'type filter hook output priority filter; policy drop;' "$fw"
  grep -q 'ip daddr @station4 tcp dport { 443, 3142, 8443, 8883, 8884 } accept' "$fw"
  grep -q 'ip daddr @station4 udp dport { 53, 123 } accept' "$fw"
  ! grep -E 'accept' "$fw" | grep -vE '@station|@firstboot_dns4|lo"|established|dport 67|dport 68|icmp' | grep -q . || fail "unexpected accept rule"
  # network: wired only, DNS never from DHCP, resolv.conf a plain file (no resolved stub)
  local np; np="$(f /etc/netplan/90-iot-fleet.yaml)"
  assert_eq "$(stat -c %a "$np")" 600
  ! grep -qE 'wifis|access-points' "$np" || fail "netplan configures WiFi"
  grep -q 'use-dns: false' "$np"
  [ -f "$(f /etc/resolv.conf)" ] && [ ! -L "$(f /etc/resolv.conf)" ] || fail "resolv.conf is not a plain file"
  grep -qx 'systemctl disable ssh.socket systemd-resolved.service' "$FLEET_SYSRUN_LOG"
  grep -qx 'systemctl mask systemd-resolved.service' "$FLEET_SYSRUN_LOG"
  # nothing that reconfigures the device behind the patch workflow
  grep -qx 'purge cloud-init snapd unattended-upgrades wpasupplicant network-manager modemmanager' "$FLEET_SYSRUN_LOG"
  grep -qx 'Pin-Priority: -1' "$(f /etc/apt/preferences.d/iot-fleet)"
  grep -q '^Package: cloud-init snapd ' "$(f /etc/apt/preferences.d/iot-fleet)"
  # hardware for components: USB via plugdev, no Bluetooth networking, service data dir
  grep -q 'GROUP="plugdev"' "$(f /etc/udev/rules.d/60-iot-fleet-usb.rules)"
  grep -qx 'blacklist bnep' "$(f /etc/modprobe.d/iot-fleet.conf)"
  grep -qx 'blacklist dvb_usb_rtl28xxu' "$(f /etc/modprobe.d/iot-fleet.conf)"
  assert_eq "$(stat -c %a "$(f /var/lib/iot-services)")" 750
  assert_no_file "$(f /var/lib/aprs)"
  assert_eq "$(cat "$(f /etc/iot-fleet/platform)")" rpi
  # station identity, pinned Greengrass nucleus lite, first boot pending
  cmp -s "$(f /etc/iot-fleet/station-ca.pem)" "$T/in/station-ca.pem"
  grep -qx 'STATION_HOST=iot-mgmt.example.net' "$(f /etc/iot-fleet/station.conf)"
  cmp -s "$(f /etc/greengrass/AmazonRootCA1.pem)" "$T/in/greengrass/AmazonRootCA1.pem"
  grep -qx "apt-get install -y -q $T/in/greengrass/aws-greengrass-lite_2.2.0_arm64.deb" "$FLEET_SYSRUN_LOG"
  grep -qx 'systemctl enable iot-firstboot.service' "$FLEET_SYSRUN_LOG"
  grep -qx 'systemctl disable greengrass-lite.target' "$FLEET_SYSRUN_LOG"
  grep -qx 'systemctl enable iot-firewall.service iot-firewall-refresh.timer iot-hostkey.service iot-growfs.service ssh.service' "$FLEET_SYSRUN_LOG"
  grep -qx 'HostKey /etc/ssh/ssh_host_ed25519_key' "$(f /etc/ssh/sshd_config.d/10-iot-fleet.conf)"
  grep -qx 'ConditionPathExists=!/var/lib/iot-fleet-device/enrolled' "$(f /etc/systemd/system/iot-firstboot.service)"
  grep -qx 'RestartPreventExitStatus=3' "$(f /etc/systemd/system/iot-firstboot.service)"
  cmp -s "$(f /usr/local/sbin/edge-host-prep)" "$HP" || fail "installed host-prep differs"
  run_ok bash "$HP" check
  # later applies (patch workflow) keep everything without the inputs
  run_ok bash "$HP" apply
}

test_other_login_accounts_are_locked() {
  host_env
  echo 'pi:x:1000:1000::/home/pi:/bin/bash' >> "$T/root/etc/passwd"
  run_fail bash "$HP" check
  assert_contains "$OUT" "login-capable account pi (only iot-admin is allowed)"
  first_apply
  assert_contains "$OUT" "Locked account 'pi'"
  grep -qx 'usermod --lock --expiredate 1 --shell /usr/sbin/nologin pi' "$FLEET_SYSRUN_LOG"
  grep -qx 'gpasswd -d pi sudo' "$FLEET_SYSRUN_LOG"
  echo 'mallory:x:1001:1001::/home/mallory:/bin/sh' >> "$T/root/etc/passwd"
  run_fail bash "$HP" check
  assert_contains "$OUT" "login-capable account mallory"
}

test_check_flags_extra_or_unrestricted_keys() {
  host_env
  first_apply
  cat "$T/in/station-key.pub" >> "$(f /home/iot-admin/.ssh/authorized_keys)"
  run_fail bash "$HP" check
  assert_contains "$OUT" "must hold exactly the station key, localhost-only"
}

test_enrolled_device_keeps_greengrass_enabled() {
  host_env
  first_apply
  touch "$(f /var/lib/iot-fleet-device/enrolled)"; : > "$FLEET_SYSRUN_LOG"
  run_ok bash "$HP" apply
  grep -qx 'systemctl disable iot-firstboot.service' "$FLEET_SYSRUN_LOG"
  ! grep -q 'disable greengrass' "$FLEET_SYSRUN_LOG" || fail "would stop Greengrass on an enrolled device"
}

test_image_mode_skips_live_system_actions() {
  host_env
  first_apply --image
  ! grep -qE '^(udevadm|modprobe|/usr/local/sbin/iot-firewall-refresh|sshd -t)|reload' "$FLEET_SYSRUN_LOG" || fail "live actions in image mode: $(cat "$FLEET_SYSRUN_LOG")"
  grep -qx 'systemctl enable iot-firstboot.service' "$FLEET_SYSRUN_LOG"
  : > "$FLEET_SYSRUN_LOG"
  run_ok bash "$HP" apply
  grep -qx '/usr/local/sbin/iot-firewall-refresh' "$FLEET_SYSRUN_LOG"
  grep -qx 'sshd -t' "$FLEET_SYSRUN_LOG"
}

test_patch_helper_scan_only_simulates_and_apply_checks_sha() {
  host_env
  first_apply
  local p sha; p="$(f /usr/local/sbin/edge-patch)"; sha="$(sha256sum "$HP" | cut -c1-64)"
  : > "$APT_LOG"
  run_ok "$p" scan
  assert_contains "$OUT" "pkg=libssl3t64=3.0.13-0ubuntu3.4"
  assert_eq "$(cat "$APT_LOG")" "apt-get -s -q upgrade"
  run_fail "$p" apply "$(printf '0%.0s' {1..64})" libssl3t64=3.0.13-0ubuntu3.4 < "$HP"
  assert_contains "$OUT" "does not match"
  run_fail "$p" apply "$sha" 'libssl3t64=1;rm' < "$HP"
  assert_contains "$OUT" "invalid package spec"
  assert_not_contains "$(cat "$APT_LOG")" "install"
  run_ok "$p" apply "$sha" libssl3t64=3.0.13-0ubuntu3.4 < "$HP"
  grep -qx 'apt-get install -y -q --only-upgrade -o Dpkg::Options::=--force-confold libssl3t64=3.0.13-0ubuntu3.4' "$APT_LOG"
  run_ok "$p" detect
  assert_contains "$OUT" "os=ubuntu"
  assert_contains "$OUT" "version_id=24.04"
  assert_contains "$OUT" "platform=rpi"
  assert_contains "$OUT" "host_prep_sha256=$sha"
  run_fail "$p" bash
}

test_platforms_and_os_are_enforced() {
  host_env
  PLATFORM=nuc first_apply
  assert_eq "$(cat "$(f /etc/iot-fleet/platform)")" nuc
  run_fail bash "$HP" apply --platform rpi                   # recorded platform never changes
  assert_contains "$OUT" "recorded as platform nuc, not rpi"
  run_ok bash "$HP" apply                                     # later applies use the recorded one
  rm -rf "$T/root"; mkdir -p "$T/root/etc"
  printf 'root:x:0:0::/root:/bin/bash\n' > "$T/root/etc/passwd"
  printf 'ID=debian\nVERSION_ID="12"\n' > "$T/root/etc/os-release"
  run_fail bash "$HP" apply --platform rpi
  assert_contains "$OUT" "for Ubuntu 24.04 LTS Server; this host runs debian:12"
  run_fail bash "$HP" check
  assert_contains "$OUT" "OS is debian:12, not ubuntu:24.04"
}

test_check_flags_network_drift() {
  host_env
  mkdir -p "$(f /etc/netplan)"; echo 'network: {wifis: {}}' > "$(f /etc/netplan/50-cloud-init.yaml)"
  ln -s ../run/systemd/resolve/stub-resolv.conf "$(f /etc/resolv.conf)"
  run_fail bash "$HP" check
  assert_contains "$OUT" "netplan file /etc/netplan/50-cloud-init.yaml (only 90-iot-fleet.yaml is allowed)"
  assert_contains "$OUT" "/etc/resolv.conf is a symlink"
  first_apply
  assert_no_file "$(f /etc/netplan/50-cloud-init.yaml)"
  [ ! -L "$(f /etc/resolv.conf)" ] || fail "resolv.conf still a symlink"
}

# iot-wifi parses iw output into fixed fields and never prints anything else
test_wifi_helper_scans_only() {
  local w="$T/iot-wifi"; bash "$HP" show-file iot-wifi > "$w"; chmod +x "$w"
  mkdir -p "$T/bin" "$T/net/wlan0/wireless" "$T/net/eth0"
  cat > "$T/bin/iw" <<'EOF'
#!/bin/bash
echo "iw $*" >> "$T_LOG"
[ "$*" = "dev wlan0 scan" ] || exit 1
printf 'BSS aa:bb:cc:dd:ee:01(on wlan0)\n\tfreq: 2412\n\tsignal: -48.00 dBm\n\tSSID: Lab Net\n'
printf 'BSS aa:bb:cc:dd:ee:02(on wlan0)\n\tfreq: 5180\n\tsignal: -71.00 dBm\n\tSSID: \x1b[31mevil\n'
EOF
  printf '#!/bin/bash\necho "ip $*" >> "$T_LOG"\n' > "$T/bin/ip"; chmod +x "$T/bin/"*
  export T_LOG="$T/wifi.log"
  OUT="$(IOT_WIFI_PATH="$T/bin:$PATH" IOT_WIFI_SYS="$T/net" "$w" scan)" || fail "scan failed"
  assert_contains "$OUT" "bssid=aa:bb:cc:dd:ee:01 freq=2412 signal=-48.00 ssid=Lab Net"
  assert_contains "$OUT" "bssid=aa:bb:cc:dd:ee:02 freq=5180 signal=-71.00 ssid="
  ! printf '%s' "$OUT" | grep -q $'\x1b' || fail "control characters passed through"
  assert_eq "$(grep -c . "$T_LOG")" 2                  # link up + one scan, only on the WiFi interface
  grep -qx 'ip link set dev wlan0 up' "$T_LOG"
  IOT_WIFI_PATH="$T/bin:$PATH" run_fail "$w" connect Lab
  IOT_WIFI_PATH="$T/bin:$PATH" run_fail "$w" scan extra
  ! grep -qE 'connect|wpa|nmcli' "$w" || fail "helper can associate"
}

test_component_recipes_never_run_as_root() {
  local r
  for r in "$REPO"/mgt-station/services/*/components/*/recipe.yaml; do
    ! grep -q 'RequiresPrivilege: true' "$r" || fail "$r requests root"
    ! grep -vE '^[[:space:]]*#' "$r" | grep -qE 'apt-get|usermod|modprobe|udevadm' || fail "$r changes the host"
  done
}

# pi-gen substage with a stand-in for pi-gen's on_chroot
test_pigen_stage_applies_baseline_and_strips_identity() {
  host_env
  local R="$T/rootfs" S="$T/stage"
  mkdir -p "$R/etc/ssh" "$S"; cp -r "$REPO/workstation/image/pi-gen/stage-aprs/00-host-prep" "$S/"
  cp "$T/root/etc/passwd" "$T/root/etc/os-release" "$R/etc/"
  echo key > "$R/etc/ssh/ssh_host_ed25519_key"; echo id > "$R/etc/machine-id"
  local F="$S/00-host-prep/files"; mkdir -p "$F"
  cp "$HP" "$F/host-prep.sh"; cp "$T/in/station.conf" "$T/in/station-ca.pem" "$F/"
  cp "$T/in/station-key.pub" "$F/station-key.pub"; cp -r "$T/in/greengrass" "$F/"; echo "HOST_PREP_VERSION=4" > "$F/image-release"
  ( cd "$S/00-host-prep"
    on_chroot() { sed "s|/root/aprs-build|$ROOTFS_DIR/root/aprs-build|g" | FLEET_HOST_ROOT="$ROOTFS_DIR" bash; }
    export -f on_chroot; export ROOTFS_DIR="$R"
    bash ./00-run.sh ) > "$T/stage.out" 2>&1 || fail "stage failed: $(cat "$T/stage.out")"
  assert_file "$R/home/iot-admin/.ssh/authorized_keys"
  assert_file "$R/etc/iot-fleet/firewall.nft"
  assert_file "$R/etc/iot-fleet/image-release"
  assert_no_file "$R/etc/ssh/ssh_host_ed25519_key"
  assert_eq "$(stat -c %s "$R/etc/machine-id")" 0
  assert_no_file "$R/root/aprs-build"
  ! grep -rq "PRIVATE KEY" "$R" || fail "private key material in the image"
}

test_pigen_wrapper_uses_bundle_and_pins_ref() {
  host_env
  local W="$REPO/workstation/image/build-pi-gen.sh"
  run_fail "$W" --prepare-only
  assert_contains "$OUT" "set PIGEN_REF"
  local G="$T/pi-gen-src"; mkdir -p "$G/stage2"; echo x > "$G/stage2/00-run.sh"
  git -C "$G" init -q; git -C "$G" -c user.email=t@example -c user.name=t add -A
  git -C "$G" -c user.email=t@example -c user.name=t commit -qm init; git -C "$G" tag v-test
  # bundle as produced by `workstation/image.sh bundle`
  local B="$T/b/bundle"; mkdir -p "$B"
  cp "$HP" "$B/host-prep.sh"; cp "$T/in/station.conf" "$T/in/station-ca.pem" "$B/"; cp "$T/in/station-key.pub" "$B/"
  cp -r "$T/in/greengrass" "$B/"; rm -f "$B/greengrass/"*.key
  (cd "$B" && sha256sum host-prep.sh station.conf station-ca.pem station-key.pub greengrass/* > SHA256SUMS)
  tar -C "$T/b" -cf "$T/bundle.tar" bundle
  PIGEN_REF=v-test PIGEN_URL="$G" run_fail "$W" --prepare-only
  assert_contains "$OUT" "--bundle"
  PIGEN_REF=v-test PIGEN_URL="$G" run_ok "$W" --bundle "$T/bundle.tar" --prepare-only
  local D="$FLEET_STATE_DIR/build/image/pi-gen" m; m="$(tail -1 <<<"$OUT")"
  grep -qx "PIGEN_COMMIT=$(git -C "$G" rev-parse HEAD)" "$m"
  grep -qx "HOST_PREP_SHA256=$(sha256sum "$HP" | cut -c1-64)" "$m"
  grep -qx 'FIRST_USER_NAME="iot-admin"' "$D/config"
  grep -qx "PUBKEY_SSH_FIRST_USER=\"$(cut -d' ' -f1,2 "$T/in/station-key.pub")\"" "$D/config"
  ! grep -q '^FIRST_USER_PASS' "$D/config" || fail "image has a password user"
  assert_file "$D/stage2/SKIP_IMAGES"
  # a tampered bundle is refused
  echo x >> "$B/station.conf"; tar -C "$T/b" -cf "$T/bad.tar" bundle
  PIGEN_REF=v-test PIGEN_URL="$G" run_fail "$W" --bundle "$T/bad.tar" --prepare-only
  assert_contains "$OUT" "checksums do not match"
}

# The Pi account (iot-admin) and the station service account (iot-fleet) are
# named in several files; each side must agree, and the two must differ.
test_account_names_agree() {
  local pi svc
  pi="$(sed -n 's/^MGR=//p' "$HP")"
  [ "$pi" = iot-admin ] || fail "host-prep account: $pi"
  grep -qx "DEVICE_USER=$pi" "$REPO/mgt-station/lib/tunnel.sh" || fail "tunnel user differs from $pi"
  grep -qx "FIRST_USER_NAME=\"$pi\"" "$REPO/workstation/image/pi-gen/config.template" || fail "image user differs from $pi"
  svc="$(sed -n 's/^SVC=\([^ ]*\) .*/\1/p' "$REPO/mgt-station/install.sh")"
  [ "$svc" = iot-fleet ] || fail "station account: $svc"
  grep -q "SVC=$svc\$" "$REPO/mgt-station/renew-certs.sh" || fail "renew-certs account differs from $svc"
  grep -q "IOTCTL_SERVICE_USER:-$svc}" "$REPO/mgt-station/iotctl" || fail "iotctl account differs from $svc"
  grep -qx "User=$svc" "$REPO/mgt-station/lib/stationlib.py" || fail "systemd account differs from $svc"
  grep -q "ALL=($svc)" "$REPO/mgt-station/lib/stationlib.py" || fail "sudoers account differs from $svc"
  [ "$pi" != "$svc" ] || fail "Pi and station accounts share a name"
  ! grep -rnI -q "iot-manage[r]" "$REPO" --exclude-dir=.git || fail "the old account name is still present"
}

run_tests
