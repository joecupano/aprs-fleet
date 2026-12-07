#!/usr/bin/env bash
# Edge host baseline (edge/host-prep.sh, Ubuntu 24.04 on Pi and NUC): single
# iot-admin account, station-only firewall, wired-only network, localhost-only
# sshd, pinned Greengrass nucleus lite, hardware access for components, purged
# packages, first-boot units, the jobs agent and the staged nucleus upgrade.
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
  printf 'STATION_HOST=192.0.2.10\nSTATION_ENROLL_PORT=8884\n' > "$T/in/station.conf"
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
  grep -q 'ip daddr @station4 tcp dport { 443, 8443, 8883, 8884 } accept' "$fw"
  grep -q 'ip daddr @station4 udp dport { 53, 123 } accept' "$fw"
  ! grep -E 'accept' "$fw" | grep -vE '@station|lo"|established|dport 67|dport 68|icmp' | grep -q . || fail "unexpected accept rule"
  # network: wired only, DNS never from DHCP, resolv.conf a plain file (no resolved stub)
  local np; np="$(f /etc/netplan/90-iot-fleet.yaml)"
  assert_eq "$(stat -c %a "$np")" 600
  ! grep -qE 'wifis|access-points' "$np" || fail "netplan configures WiFi"
  grep -q 'use-dns: false' "$np"
  [ -f "$(f /etc/resolv.conf)" ] && [ ! -L "$(f /etc/resolv.conf)" ] || fail "resolv.conf is not a plain file"
  grep -qx 'systemctl disable ssh.socket systemd-resolved.service' "$FLEET_SYSRUN_LOG"
  grep -qx 'systemctl mask systemd-resolved.service' "$FLEET_SYSRUN_LOG"
  # nothing that reconfigures the device behind HostUpdate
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
  grep -qx 'STATION_HOST=192.0.2.10' "$(f /etc/iot-fleet/station.conf)"
  cmp -s "$(f /etc/greengrass/AmazonRootCA1.pem)" "$T/in/greengrass/AmazonRootCA1.pem"
  grep -qx "apt-get install -y -q --allow-downgrades $T/in/greengrass/aws-greengrass-lite_2.2.0_arm64.deb" "$FLEET_SYSRUN_LOG"
  grep -qx 'systemctl enable iot-firstboot.service' "$FLEET_SYSRUN_LOG"
  grep -qx 'systemctl disable greengrass-lite.target iot-jobs-agent.service' "$FLEET_SYSRUN_LOG"
  # the jobs agent starts only once enrolled (iot-firstboot enables it)
  grep -qx 'ConditionPathExists=/var/lib/iot-fleet-device/enrolled' "$(f /etc/systemd/system/iot-jobs-agent.service)"
  cmp -s "$(f /usr/local/sbin/iot-jobs-agent)" <(bash "$HP" show-file iot-jobs-agent) || fail "jobs agent not installed"
  grep -qx 'systemctl enable iot-firewall.service iot-firewall-refresh.timer iot-hostkey.service iot-growfs.service ssh.service iot-staged-upgrade.service' "$FLEET_SYSRUN_LOG"
  grep -qx 'HostKey /etc/ssh/ssh_host_ed25519_key' "$(f /etc/ssh/sshd_config.d/10-iot-fleet.conf)"
  grep -qx 'ConditionPathExists=!/var/lib/iot-fleet-device/enrolled' "$(f /etc/systemd/system/iot-firstboot.service)"
  grep -qx 'RestartPreventExitStatus=3' "$(f /etc/systemd/system/iot-firstboot.service)"
  cmp -s "$(f /usr/local/sbin/edge-host-prep)" "$HP" || fail "installed host-prep differs"
  run_ok bash "$HP" check
  # later applies (HostUpdate) keep everything without the inputs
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

# iot-staged-upgrade (embedded): installs a nucleus package staged by HostUpdate at
# boot, and puts the previous one back if Greengrass does not reconnect.
staged_env() {
  host_env
  export FLEET_SKIP_SYSTEM=1 FLEET_NUCLEUS_DIR="$T/nuc" FLEET_HOST_UPDATE_STATE="$T/hu.state"
  export FLEET_HOST_PREP="$T/fake-hp" FLEET_REBOOT_FLAG="$T/reboot-required"
  bash "$HP" show-file iot-staged-upgrade > "$T/staged"; chmod +x "$T/staged"
  # fake edge-host-prep: records which package directory it installed
  printf '#!/bin/bash\n[ "$1 $2" = "apply --greengrass" ] || exit 9\necho "$(sed -n s/^GREENGRASS_LITE_VERSION=//p "$3/artifacts.lock")" >> "%s/installed"\n' "$T" > "$T/fake-hp"
  chmod +x "$T/fake-hp"
  mkdir -p "$T/nuc/current" "$T/nuc/staged"
  echo GREENGRASS_LITE_VERSION=2.2.0 > "$T/nuc/current/artifacts.lock"
  echo GREENGRASS_LITE_VERSION=2.3.0 > "$T/nuc/staged/artifacts.lock"
  printf 'RELEASE=b2\nNUCLEUS_STAGED=2.3.0\nREBOOT_REQUIRED=yes\n' > "$T/hu.state"
}

test_staged_nucleus_is_installed_at_boot() {
  staged_env
  FLEET_CONNECT_CHECK=true run_ok "$T/staged"
  assert_eq "$(cat "$T/installed")" "2.3.0"
  assert_no_file "$T/nuc/staged"
  grep -qx 'NUCLEUS_RESULT=ok 2.3.0' "$T/hu.state"; grep -qx 'NUCLEUS_STAGED=none' "$T/hu.state"
  grep -qx 'REBOOT_REQUIRED=no' "$T/hu.state"; grep -qx 'RELEASE=b2' "$T/hu.state"
  run_ok "$T/staged"                                          # nothing staged: nothing to do
  assert_eq "$(wc -l < "$T/installed")" 1
}

test_staged_nucleus_falls_back_when_greengrass_does_not_reconnect() {
  staged_env
  FLEET_CONNECT_CHECK=false run_ok "$T/staged"
  assert_eq "$(tr '\n' ' ' < "$T/installed")" "2.3.0 2.2.0 "      # new, then the previous one again
  grep -qx 'NUCLEUS_RESULT=rolled-back 2.3.0' "$T/hu.state"
  assert_no_file "$T/nuc/staged"
}

test_staged_upgrade_unit_runs_after_greengrass_only_when_staged() {
  host_env
  first_apply
  local u; u="$(f /etc/systemd/system/iot-staged-upgrade.service)"
  grep -qx 'ConditionPathExists=/var/lib/iot-fleet-device/nucleus/staged/artifacts.lock' "$u"
  grep -q '^After=greengrass-lite.target' "$u"
  grep -q 'iot-staged-upgrade.service' <<<"$(grep '^systemctl enable iot-firewall' "$FLEET_SYSRUN_LOG")" || fail "unit not enabled"
  assert_no_file "$(f /usr/local/sbin/edge-patch)"
  # the installed nucleus package is kept as the fallback for the next upgrade
  assert_file "$(f /var/lib/iot-fleet-device/nucleus/current/artifacts.lock)"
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

# the device never starts an update and has no network package source: Ubuntu's
# sources and indexes are removed, periodic apt is off, update timers masked
test_no_network_package_sources_and_no_self_update() {
  host_env
  mkdir -p "$(f /etc/apt/sources.list.d)" "$(f /var/lib/apt/lists/partial)"
  echo 'Types: deb' > "$(f /etc/apt/sources.list.d/ubuntu.sources)"
  echo 'deb http://ports.ubuntu.com/ubuntu-ports noble main' > "$(f /etc/apt/sources.list)"
  echo x > "$(f /var/lib/apt/lists/ports.ubuntu.com_ubuntu-ports_dists_noble_InRelease)"
  PLATFORM=rpi first_apply --image
  assert_no_file "$(f /etc/apt/sources.list.d/ubuntu.sources)"
  assert_no_file "$(f /var/lib/apt/lists/ports.ubuntu.com_ubuntu-ports_dists_noble_InRelease)"
  ! grep -v '^#' "$(f /etc/apt/sources.list)" | grep -q . || fail "sources.list still lists a source"
  grep -qx 'APT::Periodic::Enable "0";' "$(f /etc/apt/apt.conf.d/99iot-fleet-offline)"
  grep -qx 'ENABLED=0' "$(f /etc/default/motd-news)"
  local u
  for u in apt-daily.timer apt-daily-upgrade.timer motd-news.timer fwupd-refresh.timer ua-timer.timer esm-cache.service apt-news.service update-notifier-download.timer; do
    assert_eq "$(readlink "$(f /etc/systemd/system/$u)")" /dev/null "($u masked)"
  done
  run_ok bash "$HP" check
  # drift: a source comes back, or a timer is unmasked
  echo 'Types: deb' > "$(f /etc/apt/sources.list.d/extra.sources)"
  rm "$(f /etc/systemd/system/apt-daily.timer)"
  run_fail bash "$HP" check
  assert_contains "$OUT" "network package source /etc/apt/sources.list.d/extra.sources"
  assert_contains "$OUT" "apt-daily.timer not masked"
}

test_station_must_be_named_by_ip() {
  host_env
  printf 'STATION_HOST=iot-mgmt.example.net\nSTATION_ENROLL_PORT=8884\n' > "$T/in/station.conf"
  run_fail bash "$HP" apply --platform rpi --station-conf "$T/in/station.conf" --station-ca "$T/in/station-ca.pem" \
    --station-key "$T/in/station-key.pub" --greengrass "$T/in/greengrass"
  assert_contains "$OUT" "STATION_HOST must be the station's IP address"
  printf 'STATION_HOST=fd00::10\nSTATION_ENROLL_PORT=8884\n' > "$T/in/station.conf"
  first_apply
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

# Service components never run as root; only the Base platform component
# HostUpdate does, because it applies this baseline. The registry enforces it too.
test_component_recipes_never_run_as_root() {
  local r
  for r in "$REPO"/mgt-station/services/*/components/*/recipe.yaml; do
    case "$r" in */services/base/components/com.ne2z.platform.HostUpdate/recipe.yaml) continue ;; esac
    ! grep -q 'RequiresPrivilege: true' "$r" || fail "$r requests root"
    ! grep -vE '^[[:space:]]*#' "$r" | grep -qE 'apt-get|usermod|modprobe|udevadm' || fail "$r changes the host"
  done
  local svc="$T/svc"; cp -r "$REPO/mgt-station/services" "$svc"
  sed -i 's/RequiresPrivilege: false/RequiresPrivilege: true/' "$svc/aprs/components/com.ne2z.aprs.Uploader/recipe.yaml"
  run_fail python3 -I "$REPO/mgt-station/lib/fleetlib.py" services --services "$svc"
  assert_contains "$OUT" "only Base platform components may run as root"
}

# The Pi account (iot-admin) and the station service account (iot-fleet) are
# named in several files; each side must agree, and the two must differ.
test_account_names_agree() {
  local pi svc
  pi="$(sed -n 's/^MGR=//p' "$HP")"
  [ "$pi" = iot-admin ] || fail "host-prep account: $pi"
  grep -qx "DEVICE_USER=$pi" "$REPO/mgt-station/lib/tunnel.sh" || fail "tunnel user differs from $pi"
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
