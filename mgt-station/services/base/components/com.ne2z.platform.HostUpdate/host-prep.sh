#!/usr/bin/env bash
# Host baseline for edge devices (Raspberry Pi 4/5 and Intel N100 NUC on Ubuntu
# 24.04 LTS Server): everything a device needs from the OS, in one file (one
# sha256), so component recipes never run as root. Service-neutral: services
# arrive as Greengrass components with self-contained artifacts.
# Identical copies: edge/host-prep.sh (built into images by workstation/) and
# mgt-station/services/base/components/com.ne2z.platform.HostUpdate/host-prep.sh
# (what the HostUpdate component applies to running devices; the station also
# publishes its sha256 for the image bundle check). tests/test_layout.sh checks
# they match.
#
#   sudo bash host-prep.sh check
#       NON-MUTATING. One line per difference from the baseline; exit 1 on drift.
#   sudo bash host-prep.sh apply [--platform rpi|nuc] [--station-conf F --station-ca F
#                                --station-key F] [--greengrass DIR] [--image]
#       Brings the host to the baseline (idempotent):
#         os         Ubuntu 24.04 only. cloud-init, snapd, unattended-upgrades,
#                    wpasupplicant, NetworkManager and ModemManager are purged
#                    and pinned out. No network package sources and no update
#                    timers (apt-daily, motd-news, ua, fwupd, update-notifier
#                    masked): the device never starts an update. Packages
#                    change only through HostUpdate change sets (Greengrass)
#         account    iot-admin is the ONLY login account: key-only (password
#                    locked), key = the management station's iot-fleet key,
#                    accepted only from localhost (i.e. through a secure tunnel),
#                    full sudo. Any other human account is locked and expired.
#         network    wired Ethernet only (DHCP, systemd-networkd); WiFi is never
#                    associated. nftables: all inbound dropped; outbound only to
#                    the station, by IP (DNS, NTP, enrollment MQTT/TLS, TLS
#                    pass-through to AWS). The station is the only DNS and NTP
#                    server; no DNS is ever sent anywhere else, not even at first boot.
#         ssh        sshd on localhost only, key-only, AllowUsers iot-admin
#         first boot iot-firstboot: key + CSR + SSH host key, enrollment over
#                    MQTT/TLS with the one-time token (boot partition, EFI
#                    partition or a USB stick labelled IOT-TOKEN); iot-growfs
#                    grows the root filesystem once
#         jobs       iot-jobs-agent (after enrollment): runs the fleet's own AWS
#                    IoT Jobs (check, reboot, restart-greengrass, certificate
#                    rotation) from an allow-list; no arbitrary commands
#         hardware   for components (ggc_user): USB devices (plugdev), USB serial
#                    (dialout), BlueZ (bluetooth), WiFi scan results through
#                    sudo iot-wifi scan; /var/lib/iot-services (ggc_user, 0750)
#                    for service data. DVB-T and Bluetooth networking blacklisted
#         greengrass Greengrass nucleus lite .deb pinned by artifacts.lock (sha256),
#                    Amazon Root CA 1; not started until enrollment succeeds
#       --platform is required on the first apply (image build: the chroot cannot
#       see the target hardware) and recorded in /etc/iot-fleet/platform.
#       --station-conf/--station-ca/--station-key and --greengrass are required on
#       the first apply; later applies keep what is installed.
#       --image   image-build chroot: no live-system actions
#   bash host-prep.sh package-state [--admindir DIR] [--lock FILE] [--sha]
#       The device's package state: sorted name=version of every installed
#       package (dpkg database DIR, default /var/lib/dpkg), leaving out the
#       Greengrass nucleus lite package named in FILE (default
#       /etc/iot-fleet/artifacts.lock; it changes only through the staged
#       upgrade). --sha prints its SHA-256: what HostUpdate change sets are
#       built from and verified against (device, jobs agent, workstation).
#   bash host-prep.sh show-file NAME     print an embedded file (tests, review)
#
# Applied at image build (workstation/image) and afterwards ONLY by the
# HostUpdate Greengrass component (Base releases, canary first).
# Installed copy: /usr/local/sbin/edge-host-prep
set -euo pipefail
umask 022

HOST_PREP_VERSION=6
ROOT="${FLEET_HOST_ROOT:-}"            # tests: fake filesystem root
SKIP_SYSTEM="${FLEET_SKIP_SYSTEM:-0}"  # tests: log system commands instead of running them
# The baseline contract for components: these libraries and tools are always present.
PACKAGES=(python3 python3-boto3 python3-paho-mqtt openssh-server nftables openssl sudo
          bluez iw wireless-regdb cloud-guest-utils libusb-1.0-0 libudev1)
PACKAGES_rpi=(linux-firmware-raspi)
PACKAGES_nuc=(linux-generic linux-firmware intel-microcode)
# Never on a device: they reconfigure it outside HostUpdate, read
# user-data from the boot partition, associate WiFi or probe USB serial devices.
PURGED=(cloud-init snapd unattended-upgrades wpasupplicant network-manager modemmanager)
# Ubuntu units that would start an update or contact Ubuntu by themselves: masked.
NO_SELF_UPDATE_UNITS=(apt-daily.timer apt-daily.service apt-daily-upgrade.timer apt-daily-upgrade.service
                      motd-news.timer motd-news.service fwupd-refresh.timer fwupd-refresh.service
                      update-notifier-download.timer update-notifier-download.service
                      update-notifier-motd.timer update-notifier-motd.service
                      ua-timer.timer ua-timer.service esm-cache.service apt-news.service)
GROUPS_GGC=(plugdev dialout bluetooth)
SERVICE_DATA=/var/lib/iot-services
MGR=iot-admin
MGR_HOME=/home/iot-admin
CONF_DIR=/etc/iot-fleet
GG_DIR=/etc/greengrass
SBIN=/usr/local/sbin
UNITS=/etc/systemd/system
IMAGE_MODE=0
APT_SOURCES_REMOVED=0
PLATFORM=""

die() { echo "ERROR: $*" >&2; exit 1; }
sysrun()  { if [ "$SKIP_SYSTEM" = 1 ]; then echo "$*" >> "${FLEET_SYSRUN_LOG:-/dev/null}"; else "$@"; fi; }
runtime() { [ "$IMAGE_MODE" = 1 ] || sysrun "$@"; }
kv() { sed -n "s/^$2=\\(.*\\)\$/\\1/p" "$1" 2>/dev/null | tail -1 | tr -d '"'"'"; }
passwd_file() { echo "$ROOT/etc/passwd"; }
user_exists() { grep -q "^$1:" "$(passwd_file)" 2>/dev/null; }

# =================================================================== embedded files
content_modprobe() {
  printf '%s\n' "# Managed by edge-host-prep" \
    "# keep the DVB-T TV driver off RTL-SDR dongles (components open them through libusb)" \
    "blacklist dvb_usb_rtl28xxu" "blacklist rtl2832" "blacklist rtl2830" \
    "# no networking over Bluetooth: the station is the only network peer" \
    "blacklist bnep" "install bnep /bin/false"
}

content_udev_usb() {
  printf '%s\n' "# Managed by edge-host-prep: components (ggc_user, group plugdev) open USB devices" \
    'SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_device", MODE="0660", GROUP="plugdev"'
}

content_sudoers_wifi() {
  printf '%s\n' "# Managed by edge-host-prep: components may read WiFi scan results, nothing else" \
    "ggc_user ALL=(root) NOPASSWD: $SBIN/iot-wifi scan"
}

content_apt_offline() {
  printf '%s\n' "// Managed by edge-host-prep: no network package sources and no periodic apt." \
    "// Packages change only through HostUpdate change sets pushed by Greengrass." \
    'APT::Periodic::Enable "0";' 'APT::Periodic::Update-Package-Lists "0";' \
    'APT::Periodic::Download-Upgradeable-Packages "0";' 'APT::Periodic::Unattended-Upgrade "0";' \
    'Acquire::Languages "none";'
}

content_apt_sources() {
  printf '%s\n' "# Managed by edge-host-prep: no network package sources on an edge device." \
    "# Packages change only through HostUpdate change sets pushed by Greengrass."
}

content_motd_news() {
  printf '%s\n' "# Managed by edge-host-prep: the device never contacts motd.ubuntu.com" "ENABLED=0"
}

content_apt_pin() {
  printf '%s\n' "# Managed by edge-host-prep: never (re)installed on a device" \
    "Package: ${PURGED[*]}" "Pin: version *" "Pin-Priority: -1"
}

# Wired Ethernet only. WiFi interfaces get no entry, so they are never associated.
content_netplan() {
  cat <<'EOF'
# Managed by edge-host-prep: wired Ethernet only; DNS comes from the station
network:
  version: 2
  renderer: networkd
  ethernets:
    wired:
      match:
        name: "e*"
      dhcp4: true
      dhcp6: true
      dhcp4-overrides:
        use-dns: false
        use-ntp: false
      dhcp6-overrides:
        use-dns: false
        use-ntp: false
EOF
}

# Read-only WiFi scan for components: one line per access point.
content_wifi() {
  cat <<'EOF'
#!/bin/bash
# Managed by edge-host-prep. WiFi scan for components (ggc_user, via sudo).
#   sudo /usr/local/sbin/iot-wifi scan
# Prints one line per access point: bssid=<mac> freq=<MHz> signal=<dBm> ssid=<text>
# Scanning only: WiFi is never associated (no supplicant is installed).
set -euo pipefail
# sudo resets the environment, so the IOT_WIFI_* overrides only reach it in tests
export PATH="${IOT_WIFI_PATH:-/usr/sbin:/usr/bin:/sbin:/bin}"
[ "$#" = 1 ] && [ "$1" = scan ] || { echo "usage: iot-wifi scan" >&2; exit 2; }
NET="${IOT_WIFI_SYS:-/sys/class/net}"
for w in "$NET"/*/wireless; do
  [ -e "$w" ] || continue
  dev="$(basename "$(dirname "$w")")"
  [[ "$dev" =~ ^[A-Za-z0-9_.-]{1,15}$ ]] || continue
  ip link set dev "$dev" up 2>/dev/null || true
  iw dev "$dev" scan 2>/dev/null | awk '
    function out() { if (b != "") printf "bssid=%s freq=%s signal=%s ssid=%s\n", b, f, s, n }
    /^BSS / { out(); b = substr($2, 1, 17); f = ""; s = ""; n = "" }
    /^[ \t]+freq:/ { f = $2 }
    /^[ \t]+signal:/ { s = $2 }
    /^[ \t]+SSID:/ { n = $0; sub(/^[ \t]+SSID: ?/, "", n) }
    END { out() }' | LC_ALL=C tr -cd '[:print:]\n' \
    | grep -E '^bssid=[0-9a-f:]{17} freq=[0-9.]* signal=-?[0-9.]* ssid=' || true
done
EOF
}

# Grow the root partition and filesystem to the whole disk, once.
content_growfs() {
  cat <<'EOF'
#!/bin/bash
# Managed by edge-host-prep. Grows the root partition and filesystem once (first boot).
set -euo pipefail
part="$(findmnt -no SOURCE /)"
disk="/dev/$(lsblk -no PKNAME "$part" | head -1)"
num="$(cat "/sys/class/block/$(basename "$part")/partition")"
growpart "$disk" "$num" || [ $? = 1 ]     # 1 = already the full size
resize2fs "$part"
install -d -m 0700 /var/lib/iot-fleet-device
date -u +%FT%TZ > /var/lib/iot-fleet-device/grown
EOF
}

content_unit_growfs() {
  cat <<'EOF'
[Unit]
Description=Grow the root filesystem to the whole disk (once)
ConditionPathExists=!/var/lib/iot-fleet-device/grown
After=local-fs.target
Before=iot-firstboot.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/iot-growfs

[Install]
WantedBy=multi-user.target
EOF
}

# SSH host key before sshd starts (the image ships none). iot-firstboot reports it.
content_unit_hostkey() {
  cat <<'EOF'
[Unit]
Description=Generate the SSH host key (first boot)
ConditionPathExists=!/etc/ssh/ssh_host_ed25519_key
Before=ssh.service iot-firstboot.service

[Service]
Type=oneshot
ExecStart=/usr/bin/ssh-keygen -q -t ed25519 -N "" -C "" -f /etc/ssh/ssh_host_ed25519_key

[Install]
WantedBy=multi-user.target
EOF
}

content_sudoers() {
  printf '%s\n' "# Managed by edge-host-prep: the only account; key-only, so no password prompt" \
    "$MGR ALL=(ALL) NOPASSWD: ALL"
}

content_sshd() {
  cat <<EOF
# Managed by edge-host-prep. Reachable only through an AWS IoT secure tunnel.
ListenAddress 127.0.0.1
ListenAddress ::1
HostKey /etc/ssh/ssh_host_ed25519_key
AllowUsers $MGR
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
AllowAgentForwarding no
AllowTcpForwarding no
AllowStreamLocalForwarding no
PermitTunnel no
X11Forwarding no
EOF
}

# All inbound dropped; outbound only to the station. Sets are filled by
# iot-firewall-refresh once the station address is known.
content_firewall() {
  cat <<'EOF'
#!/usr/sbin/nft -f
# Managed by edge-host-prep
table inet iotfw
delete table inet iotfw
table inet iotfw {
  set station4 { type ipv4_addr; }
  set station6 { type ipv6_addr; }

  chain input {
    type filter hook input priority filter; policy drop;
    iif "lo" accept
    ct state established,related accept
    ct state invalid drop
    udp sport 67 udp dport 68 accept
    icmp type { destination-unreachable, time-exceeded } accept
    icmpv6 type { destination-unreachable, packet-too-big, time-exceeded, nd-neighbor-solicit, nd-neighbor-advert, nd-router-advert } accept
  }
  chain forward {
    type filter hook forward priority filter; policy drop;
  }
  chain output {
    type filter hook output priority filter; policy drop;
    oif "lo" accept
    ct state established,related accept
    udp sport 68 udp dport 67 accept
    icmpv6 type { nd-neighbor-solicit, nd-neighbor-advert, nd-router-solicit } accept
    ip daddr @station4 tcp dport { 443, 8443, 8883, 8884 } accept
    ip daddr @station4 udp dport { 53, 123 } accept
    ip6 daddr @station6 tcp dport { 443, 8443, 8883, 8884 } accept
    ip6 daddr @station6 udp dport { 53, 123 } accept
    limit rate 6/minute log prefix "iotfw-drop " level info
  }
}
EOF
}

content_firewall_refresh() {
  cat <<'EOF'
#!/bin/bash
# Managed by edge-host-prep. Loads the firewall and points the station set,
# resolv.conf and timesyncd at the management station, named by IP in
# station.conf (no DNS lookup, ever, to anyone but the station).
#   iot-firewall-refresh --base   load rules only (early boot, sets empty)
#   iot-firewall-refresh          also fill the station set
set -euo pipefail
CONF=/etc/iot-fleet/station.conf
kv() { sed -n "s/^$1=\(.*\)$/\1/p" "$CONF" | tail -1 | tr -d '"'"'"; }
nft -f /etc/iot-fleet/firewall.nft
[ "${1:-}" = "--base" ] && exit 0
ip="$(kv STATION_HOST)"
[[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ || ( "$ip" =~ ^[0-9A-Fa-f:]+$ && "$ip" == *:* ) ]] \
  || { echo "station.conf: STATION_HOST must be the station's IP address, not '$ip'" >&2; exit 1; }
if [[ "$ip" == *:* ]]; then nft add element inet iotfw station6 "{ $ip }"; else nft add element inet iotfw station4 "{ $ip }"; fi
printf '# Managed by iot-firewall-refresh: the station is the only resolver\nnameserver %s\n' "$ip" > /etc/resolv.conf
install -d /etc/systemd/timesyncd.conf.d
printf '[Time]\nNTP=%s\nFallbackNTP=\n' "$ip" > /etc/systemd/timesyncd.conf.d/iot-fleet.conf
systemctl try-restart systemd-timesyncd.service || true
EOF
}

content_unit_firewall() {
  cat <<'EOF'
[Unit]
Description=IoT fleet firewall (inbound dropped, outbound to station only)
DefaultDependencies=no
Before=network-pre.target
Wants=network-pre.target
After=nftables.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/iot-firewall-refresh --base

[Install]
WantedBy=sysinit.target
EOF
}

content_unit_refresh() {
  cat <<'EOF'
[Unit]
Description=Resolve the management station and allow traffic to it
After=network-online.target iot-firewall.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/iot-firewall-refresh
EOF
}

content_timer_refresh() {
  cat <<'EOF'
[Unit]
Description=Re-resolve the management station periodically

[Timer]
OnBootSec=30s
OnUnitActiveSec=10min

[Install]
WantedBy=timers.target
EOF
}

content_unit_firstboot() {
  cat <<'EOF'
[Unit]
Description=First-boot enrollment with the management station
After=network-online.target iot-firewall-refresh.service time-sync.target iot-hostkey.service
Wants=network-online.target iot-firewall-refresh.service
ConditionPathExists=!/var/lib/iot-fleet-device/enrolled
ConditionPathExists=!/var/lib/iot-fleet-device/rejected

[Service]
Type=simple
ExecStart=/usr/local/sbin/iot-firstboot
Restart=on-failure
RestartSec=60
RestartPreventExitStatus=3

[Install]
WantedBy=multi-user.target
EOF
}

# First-boot enrollment agent. Never talks to anything but the station.
content_firstboot() {
  cat <<'EOF'
#!/usr/bin/python3
"""iot-firstboot (managed by edge-host-prep): enroll this device with the management station.

Generates the device key + CSR and the SSH host key locally (keys never leave
the device), authenticates to the station's MQTT/TLS endpoint with the one-time
token (station CA pinned), and waits for an
iot-management member to approve the request. On approval it installs the
certificate, configures Greengrass nucleus lite and starts it.
Exit codes: 0 enrolled, 1 retry later, 3 rejected (do not retry).
"""
import hashlib, ipaddress, json, os, re, subprocess, sys, time

R = os.environ.get("IOT_DEVICE_ROOT", "")
CONF = R + "/etc/iot-fleet/station.conf"
STATE = R + "/var/lib/iot-fleet-device"
PLATFORM_FILE = R + "/etc/iot-fleet/platform"
# Token locations, in order: Pi boot partition (system-boot), NUC EFI partition,
# then a removable vfat partition labelled IOT-TOKEN.
BOOT_TOKENS = [R + "/boot/firmware/iot-enroll.token", R + "/boot/efi/iot-enroll.token"]
STICK, STICK_MNT, TOKEN_FILE = R + "/dev/disk/by-label/IOT-TOKEN", R + "/run/iot-token", "iot-enroll.token"
DT = R + "/sys/firmware/devicetree/base"
DMI = R + "/sys/class/dmi/id"
NET = R + "/sys/class/net"
THING_RE = re.compile(r"^edge-(rpi|nuc)-[0-9a-f]{8}$")
GG = R + "/etc/greengrass"
KEY, CERT, CA, GGCONF = GG + "/device.key", GG + "/device.pem.crt", GG + "/AmazonRootCA1.pem", GG + "/config.yaml"
HOSTKEY = R + "/etc/ssh/ssh_host_ed25519_key"
TOKEN_RE = re.compile(r"^([0-9a-f]{16})\.([A-Za-z0-9_-]{43})$")
SAFE = re.compile(r"^[A-Za-z0-9._ -]{0,64}$")


def log(msg):
    print(msg, flush=True)


def conf():
    out = {}
    for line in open(CONF, encoding="utf-8"):
        m = re.match(r"^([A-Z_]+)=(.*)$", line.strip())
        if m:
            out[m.group(1)] = m.group(2).strip().strip("'\"")
    try:                                   # the station by IP: no DNS lookup
        ipaddress.ip_address(out.get("STATION_HOST", ""))
    except ValueError:
        raise SystemExit("station.conf: STATION_HOST must be the station's IP address")
    return out


def run(*cmd, data=None):
    return subprocess.run(cmd, input=data, capture_output=True, check=True).stdout


def read_text(path):
    try:
        return open(path, "rb").read().replace(b"\0", b"").decode(errors="replace").strip()
    except OSError:
        return ""


def platform_family():
    fam = read_text(PLATFORM_FILE)
    if fam not in ("rpi", "nuc"):
        raise SystemExit(f"{PLATFORM_FILE}: unknown platform {fam!r} (apply the host baseline)")
    return fam


def platform():
    """rpi4, rpi5 or nuc: the exact device type, reported to the station."""
    if platform_family() == "nuc":
        return "nuc"
    model = read_text(DT + "/model")
    m = re.match(r"^Raspberry Pi (?:Compute Module )?([45])\b", model)
    if not m:
        raise SystemExit(f"unsupported Raspberry Pi model {model!r}")
    return "rpi" + m.group(1)


def first_wired_mac():
    """MAC of the first built-in wired NIC (USB adapters come and go)."""
    for name in sorted(os.listdir(NET)) if os.path.isdir(NET) else []:
        d = f"{NET}/{name}"
        if (name == "lo" or not os.path.exists(d + "/device") or os.path.exists(d + "/wireless")
                or read_text(d + "/type") != "1" or "/usb" in os.path.realpath(d + "/device")):
            continue
        mac = read_text(d + "/address").lower()
        if re.match(r"^[0-9a-f]{2}(:[0-9a-f]{2}){5}$", mac) and mac != "00:00:00:00:00:00":
            return mac
    return ""


def nuc_id():
    # Cheap N100 boards often share an SMBIOS UUID (or have none): the NIC MAC makes it unique.
    uuid, board, mac = read_text(DMI + "/product_uuid").lower(), read_text(DMI + "/board_serial"), first_wired_mac()
    if not mac:
        raise SystemExit("no built-in wired network interface found")
    return hashlib.sha256(f"{uuid}|{board}|{mac}".encode()).hexdigest()[:8]


def thing_name():
    """Derived once from the hardware, then kept (a NIC change cannot rename a pending device)."""
    saved = STATE + "/thing"
    if os.path.exists(saved):
        t = read_text(saved)
        if THING_RE.match(t):
            return t
    if platform_family() == "rpi":
        serial = read_text(DT + "/serial-number").lower()
        t = "edge-rpi-" + serial[-8:]
    else:
        t = "edge-nuc-" + nuc_id()
    if not THING_RE.match(t):
        raise SystemExit(f"cannot derive a thing name (got {t!r})")
    os.makedirs(STATE, mode=0o700, exist_ok=True)
    open(saved, "w").write(t + "\n")
    return t


def _mount(*args):
    if not R:                                      # tests: the stick is a plain directory
        subprocess.run(["mount", *args], check=True, capture_output=True)


def _capture(path, saved):
    """Copy a token into private state, then overwrite and remove the original."""
    tok = open(path, encoding="utf-8").read().strip()
    if not TOKEN_RE.match(tok):
        raise SystemExit(f"enrollment token in {path} is malformed")
    fd = os.open(saved, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as fh:
        fh.write(tok + "\n")
    return lambda: _wipe(path)


def _wipe(path):
    with open(path, "r+b") as fh:                  # best effort overwrite, then remove
        fh.write(b"\0" * os.path.getsize(path))
    os.unlink(path)


def take_token():
    """Move the token off the boot/EFI partition or USB stick into private state."""
    os.makedirs(STATE, mode=0o700, exist_ok=True)
    saved = STATE + "/token"
    for path in BOOT_TOKENS:
        if os.path.exists(path):
            _capture(path, saved)()
            break
    else:
        if os.path.exists(STICK):
            os.makedirs(STICK_MNT, mode=0o700, exist_ok=True)
            _mount("-t", "vfat", "-o", "ro,nosuid,nodev,noexec,umask=077", STICK, STICK_MNT)
            try:
                path = f"{STICK_MNT}/{TOKEN_FILE}"
                if os.path.exists(path):
                    wipe = _capture(path, saved)
                    _mount("-o", "remount,rw,nosuid,nodev,noexec", STICK_MNT)
                    wipe()
            finally:
                if not R:
                    subprocess.run(["umount", STICK_MNT], check=False)
    if not os.path.exists(saved):
        raise FileNotFoundError("no enrollment token (looked in " + ", ".join(BOOT_TOKENS) + " and a USB stick labelled IOT-TOKEN)")
    m = TOKEN_RE.match(open(saved, encoding="utf-8").read().strip())
    if not m:
        raise SystemExit("stored token is malformed")
    return m.group(1), m.group(2)


def pub_sha(pem_bytes, kind):
    if kind == "key":
        der = run("openssl", "pkey", "-pubout", "-outform", "DER", data=pem_bytes)
    else:
        pub = run("openssl", kind, "-noout", "-pubkey", data=pem_bytes)
        der = run("openssl", "pkey", "-pubin", "-outform", "DER", data=pub)
    return hashlib.sha256(der).hexdigest()


def ensure_keys(thing):
    os.makedirs(GG, mode=0o755, exist_ok=True)
    if not os.path.exists(KEY):
        tmp = KEY + ".tmp"
        run("openssl", "genpkey", "-algorithm", "EC", "-pkeyopt", "ec_paramgen_curve:P-256", "-out", tmp)
        os.chmod(tmp, 0o600)
        os.replace(tmp, KEY)
        log("generated device key (stays on this device)")
    if not os.path.exists(HOSTKEY):
        run("ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", HOSTKEY)
    csr = run("openssl", "req", "-new", "-key", KEY, "-subj", "/CN=" + thing).decode()
    hk = " ".join(open(HOSTKEY + ".pub", encoding="utf-8").read().split()[:2])
    return csr, hk


def os_info():
    info = {}
    for line in open(R + "/etc/os-release", encoding="utf-8"):
        k, _, v = line.strip().partition("=")
        if k in ("ID", "VERSION_ID"):
            info[k.lower()] = v.strip('"')
    info["arch"] = os.environ.get("IOT_DEVICE_ARCH") or os.uname().machine
    info["platform"] = platform()
    info["agent"] = "iot-firstboot/4"
    return {k: v for k, v in info.items() if SAFE.match(v)}


def build_request(thing, csr, hk):
    return {"v": 1, "thing": thing, "csr": csr, "ssh_host_key": hk, "os": os_info()}


def gg_config(resp, c):
    for k, rx in (("aws_region", r"^[a-z]{2}(-gov)?-[a-z]+-[0-9]$"), ("iot_data_endpoint", r"^[a-z0-9.-]+\.amazonaws\.com$"),
                  ("iot_cred_endpoint", r"^[a-z0-9.-]+\.amazonaws\.com$"), ("iot_role_alias", r"^[A-Za-z0-9=,@-]+$"),
                  ("thing", THING_RE.pattern)):
        if not re.match(rx, str(resp.get(k, ""))):
            raise ValueError(f"approved response has invalid {k}")
    return f"""system:
  privateKeyPath: "{KEY[len(R):]}"
  certificateFilePath: "{CERT[len(R):]}"
  rootCaPath: "{CA[len(R):]}"
  rootpath: "/var/lib/greengrass"
  thingName: "{resp['thing']}"
services:
  aws.greengrass.NucleusLite:
    componentType: "NUCLEUS"
    configuration:
      awsRegion: "{resp['aws_region']}"
      iotCredEndpoint: "{resp['iot_cred_endpoint']}"
      iotDataEndpoint: "{resp['iot_data_endpoint']}"
      iotRoleAlias: "{resp['iot_role_alias']}"
      runWithDefault:
        posixUser: "ggc_user:ggc_group"
      greengrassDataPlanePort: "8443"
"""


def apply_response(resp, thing, c):
    status = resp.get("status") if isinstance(resp, dict) else None
    if status == "pending":
        return "pending"
    if status == "rejected":
        open(STATE + "/rejected", "w").write(str(resp.get("reason", ""))[:200] + "\n")
        return "rejected"
    if status != "approved":
        return "pending"
    cert = resp.get("certificate_pem", "")
    if resp.get("thing") != thing:
        raise ValueError("approval is for another thing")
    if hashlib.sha256(cert.encode()).hexdigest() != resp.get("cert_sha256"):
        raise ValueError("certificate checksum mismatch")
    if pub_sha(cert.encode(), "x509") != pub_sha(open(KEY, "rb").read(), "key"):
        raise ValueError("certificate does not match this device's key")
    with open(CERT + ".tmp", "w") as fh:
        fh.write(cert)
    os.chmod(CERT + ".tmp", 0o644)
    os.replace(CERT + ".tmp", CERT)
    with open(GGCONF + ".tmp", "w") as fh:
        fh.write(gg_config(resp, c))
    os.replace(GGCONF + ".tmp", GGCONF)
    return "approved"


def finish(c):
    svc = c.get("GG_SERVICE", "greengrass-lite.target")
    if not R:
        subprocess.run(["chown", "-R", "ggcore:ggcore", GG], check=False)
        subprocess.run(["systemctl", "enable", "--now", svc], check=True)
    open(STATE + "/enrolled", "w").write(time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()) + "\n")
    if not R:
        # the jobs agent needs the enrolled marker (unit condition)
        subprocess.run(["systemctl", "enable", "--now", "iot-jobs-agent.service"], check=False)
    tok = STATE + "/token"
    if os.path.exists(tok):
        with open(tok, "r+b") as fh:
            fh.write(b"\0" * os.path.getsize(tok))
        os.unlink(tok)
    log("enrolled; Greengrass started")


class MqttTransport:
    def __init__(self, c, tid, secret):
        import paho.mqtt.client as mqtt
        import ssl
        self.mqtt, self.tid = mqtt, tid
        try:
            self.cl = mqtt.Client(mqtt.CallbackAPIVersion.VERSION2, client_id=tid)
        except AttributeError:
            self.cl = mqtt.Client(client_id=tid)
        self.cl.username_pw_set(tid, secret)
        self.cl.tls_set(ca_certs=R + "/etc/iot-fleet/station-ca.pem", cert_reqs=ssl.CERT_REQUIRED,
                        tls_version=ssl.PROTOCOL_TLS_CLIENT)
        self.host, self.port = c["STATION_HOST"], int(c.get("STATION_ENROLL_PORT", "8884"))

    def exchange(self, payload, wait=True):
        got = []
        self.cl.on_message = lambda _c, _u, m: got.append(m.payload)
        self.cl.connect(self.host, self.port, keepalive=30)
        self.cl.loop_start()
        try:
            self.cl.subscribe(f"iotfleet/enroll/{self.tid}/response", qos=1)
            time.sleep(1)
            self.cl.publish(f"iotfleet/enroll/{self.tid}/request", json.dumps(payload), qos=1).wait_for_publish(15)
            deadline = time.time() + (20 if wait else 2)
            while wait and not got and time.time() < deadline:
                time.sleep(0.5)
        finally:
            self.cl.loop_stop()
            self.cl.disconnect()
        return json.loads(got[0]) if got else None


def enroll(transport_factory=MqttTransport, sleep=time.sleep, max_rounds=None):
    c = conf()
    thing = thing_name()
    tid, secret = take_token()
    csr, hk = ensure_keys(thing)
    req = build_request(thing, csr, hk)
    t = transport_factory(c, tid, secret)
    delay, rounds = 30, 0
    while True:
        rounds += 1
        try:
            resp = t.exchange(req)
        except (OSError, ValueError) as e:
            log(f"station not reachable yet: {type(e).__name__}")
            resp = None
        status = apply_response(resp, thing, c) if resp else "pending"
        if status == "approved":
            t.exchange({"type": "ack", "cert_sha256": resp["cert_sha256"]}, wait=False)
            finish(c)
            return 0
        if status == "rejected":
            log("enrollment rejected by the station: " + str(resp.get("reason", "")))
            return 3
        log(f"{thing}: waiting for approval (token {tid})")
        if max_rounds and rounds >= max_rounds:
            return 1
        sleep(delay)
        delay = min(delay * 2, 600)


if __name__ == "__main__":
    if os.path.exists(STATE + "/enrolled"):
        sys.exit(0)
    try:
        sys.exit(enroll())
    except FileNotFoundError as e:
        log(str(e))
        sys.exit(1)
EOF
}

# One-off device actions (reboot, check, certificate rotation) through AWS IoT Jobs.
content_jobs_agent() {
  cat <<'EOF'
#!/usr/bin/python3
"""iot-jobs-agent (managed by edge-host-prep): one-off device actions through AWS IoT Jobs.

Connects to AWS IoT Core with the device certificate (client <thing>#jobs, a
second connection next to Greengrass) and runs the fleet's own jobs: job IDs
start with "iotfleet-" and the job document is {"action": <one of ACTIONS>, ...}.
Anything else is left alone (Greengrass deployments use their own job
namespace) or answered REJECTED. There is no way to run an arbitrary command.

  check               host baseline drift, host update state, pending reboot,
                      nucleus version, OS and arch, reported in statusDetails
  reboot              IN_PROGRESS, reboot; SUCCEEDED after the next boot
  restart-greengrass  restart Greengrass nucleus lite
  rotate-csr          new key (stays here); the CSR goes back in statusDetails
  rotate-activate     switch to {"certificate": PEM}; restores the previous pair
                      by itself if Greengrass does not reconnect
  rotate-rollback     put the previous certificate back
  rotate-finalize     destroy the previous key

Jobs reach the device only from AWS IoT Core over mutual TLS, and only the
management station's role may create them (service control policy).
"""
import json, os, re, subprocess, sys, time

R = os.environ.get("IOT_DEVICE_ROOT", "")
GGCONF = os.environ.get("FLEET_GG_CONFIG", R + "/etc/greengrass/config.yaml")
STATE = R + "/var/lib/iot-fleet-device/jobs"
HOST_UPDATE_STATE = R + "/var/lib/iot-fleet-device/host-update.state"
LOCK = R + "/etc/iot-fleet/artifacts.lock"
BOOT_ID = os.environ.get("IOT_BOOT_ID_FILE", "/proc/sys/kernel/random/boot_id")
REBOOT_REQUIRED = R + "/var/run/reboot-required"
HOST_PREP = R + "/usr/local/sbin/edge-host-prep"
ROTATE = R + "/usr/local/sbin/iot-rotate-device"
GG_SERVICE = os.environ.get("FLEET_GG_SERVICE", "greengrass-lite.target")
THING_RE = re.compile(r"^edge-(rpi|nuc)-[0-9a-f]{8}$")
JOB_RE = re.compile(r"^iotfleet-[A-Za-z0-9_-]{1,55}$")
ACTIONS = ("check", "reboot", "restart-greengrass", "rotate-csr", "rotate-activate", "rotate-rollback", "rotate-finalize")
CERT_RE = re.compile(r"^-----BEGIN CERTIFICATE-----\n[A-Za-z0-9+/=\n]{100,4000}-----END CERTIFICATE-----\n?$")
DETAIL_MAX = 1000          # AWS IoT Jobs: statusDetails values are short strings


def log(msg):
    print(msg, flush=True)


def gg_conf(path=GGCONF):
    """thingName, certificate, key, CA and data endpoint from the Greengrass config."""
    out = {}
    for line in open(path, encoding="utf-8"):
        m = re.match(r'^\s*(thingName|certificateFilePath|privateKeyPath|rootCaPath|iotDataEndpoint):\s*"?([^"\s]+)"?\s*$', line)
        if m:
            out[m.group(1)] = m.group(2)
    if not THING_RE.match(out.get("thingName", "")):
        raise SystemExit("greengrass config: invalid thingName")
    if not re.match(r"^[a-z0-9.-]+\.amazonaws\.com$", out.get("iotDataEndpoint", "")):
        raise SystemExit("greengrass config: invalid iotDataEndpoint")
    return out


def short(text):
    text = "".join(ch for ch in str(text) if ch.isprintable() or ch == "\n")
    return text if len(text) <= DETAIL_MAX else text[:DETAIL_MAX - 3] + "..."


def kv_file(path):
    out = {}
    try:
        for line in open(path, encoding="utf-8"):
            m = re.match(r"^([A-Z_]+)=(.*)$", line.strip())
            if m:
                out[m.group(1)] = m.group(2).strip().strip("'\"")
    except OSError:
        pass
    return out


class System:
    """Everything that touches the host; replaced in tests."""

    def run(self, *cmd, data=None):
        p = subprocess.run(cmd, input=data, capture_output=True, text=True)
        return p.returncode, p.stdout, p.stderr

    def boot_id(self):
        return open(BOOT_ID, encoding="utf-8").read().strip()

    def reboot(self):
        # one minute: time to report IN_PROGRESS before the connection drops
        self.run("shutdown", "-r", "+1", "IoT fleet reboot job")

    def os_release(self):
        return kv_file(R + "/etc/os-release")

    def arch(self):
        return os.uname().machine


class Agent:
    def __init__(self, thing, publish, system=None, state=STATE):
        self.thing, self.publish, self.sys, self.state = thing, publish, system or System(), state
        self.base = f"$aws/things/{thing}/jobs"
        self.done = set()          # handled this session: a late duplicate get/accepted is ignored
        os.makedirs(state, mode=0o700, exist_ok=True)

    # ---- MQTT plumbing
    def subscriptions(self):
        b = self.base
        return [f"{b}/notify", f"{b}/get/accepted", f"{b}/+/get/accepted", f"{b}/+/update/rejected"]

    def on_connect(self):
        self.finish_reboot()
        self.publish(f"{self.base}/get", {})

    def update(self, job, status, details=None):
        body = {"status": status}
        if details:
            body["statusDetails"] = {k: short(v) for k, v in details.items()}
        self.publish(f"{self.base}/{job}/update", body)
        log(f"{job}: {status}")

    def on_message(self, topic, payload):
        try:
            msg = json.loads(payload or b"{}")
        except ValueError:
            return
        b = self.base
        if topic in (f"{b}/notify", f"{b}/get/accepted"):
            # notify: {"jobs": {"IN_PROGRESS": [...], "QUEUED": [...]}}
            # get/accepted: {"inProgressJobs": [...], "queuedJobs": [...]}
            jobs = msg.get("jobs") if isinstance(msg.get("jobs"), dict) else msg
            for key in ("IN_PROGRESS", "QUEUED", "inProgressJobs", "queuedJobs"):
                for j in jobs.get(key, []) or []:
                    jid = str(j.get("jobId", ""))
                    if JOB_RE.match(jid) and jid not in self.done:
                        self.publish(f"{b}/{jid}/get", {})
        elif topic.startswith(b + "/") and topic.endswith("/get/accepted"):
            ex = msg.get("execution") or {}
            jid = str(ex.get("jobId", ""))
            if JOB_RE.match(jid) and ex.get("status") in ("QUEUED", "IN_PROGRESS") and jid not in self.done:
                self.done.add(jid)
                self.handle(jid, ex.get("status"), ex.get("jobDocument") or {})
        elif topic.endswith("/update/rejected"):
            log(f"job update rejected: {short(msg)}")

    # ---- jobs
    def handle(self, job, status, doc):
        action = doc.get("action") if isinstance(doc, dict) else None
        if action not in ACTIONS:
            self.update(job, "REJECTED", {"reason": f"unknown action {action!r}"})
            return
        if status == "IN_PROGRESS" and action == "reboot":
            return            # finished by finish_reboot() after the next boot
        try:
            getattr(self, "do_" + action.replace("-", "_"))(job, doc)
        except Exception as e:          # report, never die: the next job must still run
            self.update(job, "FAILED", {"reason": f"{type(e).__name__}: {e}"})

    def do_check(self, job, doc):
        rc, out, err = self.sys.run(HOST_PREP, "check")
        hu = kv_file(HOST_UPDATE_STATE)
        lock = kv_file(LOCK)
        pkg = lock.get("GREENGRASS_LITE_PACKAGE", "")
        _, nucleus, _ = self.sys.run("dpkg-query", "-W", "-f=${Version}", pkg) if pkg else (1, "", "")
        osr = self.sys.os_release()
        _, sha, _ = self.sys.run("sha256sum", HOST_PREP)
        _, pstate, _ = self.sys.run(HOST_PREP, "package-state", "--sha")
        self.update(job, "SUCCEEDED", {
            "drift": "none" if rc == 0 else (out + err).strip() or "unknown",
            "host_prep_sha256": sha[:64] or "none",
            "host_update_release": hu.get("RELEASE", "none"),
            "packages_sha256": pstate.strip()[:64] or "unknown",
            "host_update_packages_to": hu.get("PACKAGES_TO", "none"),
            "host_update_result": hu.get("RESULT", "none"),
            "host_update_detail": hu.get("DETAIL") or "none",
            "reboot_required": "yes" if os.path.exists(REBOOT_REQUIRED) or hu.get("NUCLEUS_STAGED", "none") != "none" else "no",
            "nucleus_version": nucleus.strip() or "unknown",
            "nucleus_staged": hu.get("NUCLEUS_STAGED", "none"),
            "nucleus_result": hu.get("NUCLEUS_RESULT", "none"),
            "os": f"{osr.get('ID', '')}:{osr.get('VERSION_ID', '')}",
            "arch": self.sys.arch(),
            "boot_id": self.sys.boot_id(),
        })

    def do_reboot(self, job, doc):
        boot = self.sys.boot_id()
        with open(f"{self.state}/reboot", "w") as fh:
            json.dump({"job": job, "boot_id": boot}, fh)
        self.update(job, "IN_PROGRESS", {"step": "rebooting", "boot_id": boot})
        self.sys.reboot()

    def finish_reboot(self):
        path = f"{self.state}/reboot"
        try:
            p = json.load(open(path, encoding="utf-8"))
        except (OSError, ValueError):
            return
        now = self.sys.boot_id()
        if now != p.get("boot_id"):
            self.update(p["job"], "SUCCEEDED", {"boot_id": now, "previous_boot_id": p.get("boot_id", "")})
        else:
            self.update(p["job"], "FAILED", {"reason": "the device did not reboot", "boot_id": now})
        os.unlink(path)

    def do_restart_greengrass(self, job, doc):
        rc, out, err = self.sys.run("systemctl", "restart", GG_SERVICE)
        self.update(job, "SUCCEEDED" if rc == 0 else "FAILED", {"output": (out + err).strip() or "ok"})

    def rotate(self, job, verb, data=None, details=None):
        rc, out, err = self.sys.run(ROTATE, verb, data=data)
        d = dict(details or {})
        if rc == 0:
            if verb == "csr":
                d["csr"] = out.strip()
            self.update(job, "SUCCEEDED", d or {"output": err.strip() or "ok"})
        else:
            self.update(job, "FAILED", {"reason": (err or out).strip() or f"exit {rc}"})

    def do_rotate_csr(self, job, doc):
        self.rotate(job, "csr")

    def do_rotate_activate(self, job, doc):
        cert = doc.get("certificate", "")
        if not isinstance(cert, str) or not CERT_RE.match(cert):
            self.update(job, "REJECTED", {"reason": "certificate missing or malformed"})
            return
        self.rotate(job, "activate", data=cert)

    def do_rotate_rollback(self, job, doc):
        self.rotate(job, "rollback")

    def do_rotate_finalize(self, job, doc):
        self.rotate(job, "finalize")


def main():
    import queue, ssl, threading
    import paho.mqtt.client as mqtt
    c = gg_conf()
    thing = c["thingName"]
    while True:
        try:
            cl = mqtt.Client(mqtt.CallbackAPIVersion.VERSION2, client_id=thing + "#jobs")
        except AttributeError:
            cl = mqtt.Client(client_id=thing + "#jobs")
        # the certificate may have been rotated: read the current pair on every connect
        c = gg_conf()
        cl.tls_set(ca_certs=c["rootCaPath"], certfile=c["certificateFilePath"], keyfile=c["privateKeyPath"],
                   cert_reqs=ssl.CERT_REQUIRED, tls_version=ssl.PROTOCOL_TLS_CLIENT)
        agent = Agent(thing, lambda t, body: cl.publish(t, json.dumps(body), qos=1))
        # Jobs run on one worker thread, in order: a rotation waits minutes for
        # Greengrass and must not block the MQTT network loop (keepalive).
        work = queue.Queue()

        def worker():
            while True:
                item = work.get()
                if item is None:
                    return
                item()

        threading.Thread(target=worker, daemon=True).start()

        def connected(client, _u, _f, rc, _p=None):
            if rc == 0 or getattr(rc, "value", 1) == 0:
                for t in agent.subscriptions():
                    client.subscribe(t, qos=1)
                work.put(agent.on_connect)

        cl.on_connect = connected
        cl.on_message = lambda _c, _u, m: work.put(lambda: agent.on_message(m.topic, m.payload))
        try:
            cl.connect(c["iotDataEndpoint"], 8883, keepalive=60)
            cl.loop_forever()
        except (OSError, ssl.SSLError) as e:
            log(f"IoT Core not reachable: {type(e).__name__}")
        work.put(None)
        time.sleep(30)


if __name__ == "__main__":
    sys.exit(main())
EOF
}

content_unit_jobs_agent() {
  cat <<'EOF'
[Unit]
Description=IoT fleet jobs agent (one-off actions through AWS IoT Jobs)
After=network-online.target iot-firewall-refresh.service time-sync.target
Wants=network-online.target
ConditionPathExists=/var/lib/iot-fleet-device/enrolled
ConditionPathExists=/etc/greengrass/config.yaml

[Service]
Type=simple
ExecStart=/usr/local/sbin/iot-jobs-agent
Restart=always
RestartSec=30

[Install]
WantedBy=multi-user.target
EOF
}

# Greengrass nucleus lite package staged by HostUpdate, installed at boot.
content_staged_upgrade() {
  cat <<'EOF'
#!/bin/bash
# Managed by edge-host-prep. Installs the Greengrass nucleus lite package that
# HostUpdate staged (nucleus lite cannot replace itself during a deployment).
# Runs at boot after Greengrass has started; if Greengrass does not reconnect
# with the new package, the previous one is reinstalled. The outcome goes to
# host-update.state (NUCLEUS_RESULT), reported by the jobs agent's check.
set -euo pipefail
D="${FLEET_NUCLEUS_DIR:-/var/lib/iot-fleet-device/nucleus}"
ST="${FLEET_HOST_UPDATE_STATE:-/var/lib/iot-fleet-device/host-update.state}"
HP="${FLEET_HOST_PREP:-/usr/local/sbin/edge-host-prep}"
SVC="${FLEET_GG_SERVICE:-greengrass-lite.target}"
SKIP_SYSTEM="${FLEET_SKIP_SYSTEM:-0}"
TIMEOUT="${FLEET_CONNECT_TIMEOUT:-300}"
PATTERN="${FLEET_CONNECT_PATTERN:-Connected to IoT core|Successfully connected|MQTT connection established}"
S="$D/staged"; C="$D/current"; P="$D/previous"
kv() { [ -f "$1" ] || return 0; sed -n "s/^$2=\(.*\)\$/\1/p" "$1" | tail -1; }
setkv() {
  touch "$ST"; { grep -v "^$1=" "$ST" || true; echo "$1=$2"; } > "$ST.tmp"; mv -f "$ST.tmp" "$ST"
}
connected() {
  if [ -n "${FLEET_CONNECT_CHECK:-}" ]; then eval "$FLEET_CONNECT_CHECK"; return; fi
  local since="$1" i
  for i in $(seq 1 "$TIMEOUT"); do
    journalctl --since "@$since" -u 'ggl.*' -q 2>/dev/null | grep -qE "$PATTERN" && return 0
    sleep 1
  done
  return 1
}
install_dir() { "$HP" apply --greengrass "$1" >/dev/null && { [ "$SKIP_SYSTEM" = 1 ] || systemctl restart "$SVC"; }; }
[ -s "$S/artifacts.lock" ] || exit 0
ver="$(kv "$S/artifacts.lock" GREENGRASS_LITE_VERSION)"
rm -rf "$P"; [ ! -d "$C" ] || cp -a "$C" "$P"
since="$(date +%s)"
if install_dir "$S" && connected "$since"; then
  result="ok $ver"; echo "nucleus lite $ver installed"
else
  echo "nucleus lite $ver failed; reinstalling the previous package" >&2
  if [ -s "$P/artifacts.lock" ]; then install_dir "$P" || echo "previous package could not be reinstalled" >&2; fi
  result="rolled-back $ver"
fi
rm -rf "$S"
setkv NUCLEUS_STAGED none; setkv NUCLEUS_RESULT "$result"
[ ! -e "${FLEET_REBOOT_FLAG:-/var/run/reboot-required}" ] && setkv REBOOT_REQUIRED no || true
EOF
}

content_unit_staged_upgrade() {
  cat <<'EOF'
[Unit]
Description=Install the Greengrass nucleus lite package staged by HostUpdate
After=greengrass-lite.target network-online.target iot-firewall-refresh.service
ConditionPathExists=/var/lib/iot-fleet-device/nucleus/staged/artifacts.lock

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/iot-staged-upgrade
TimeoutStartSec=900

[Install]
WantedBy=multi-user.target
EOF
}

# Device half of certificate rotation (Greengrass nucleus lite).
content_rotate() {
  cat <<'EOF'
#!/usr/bin/env bash
# Managed by edge-host-prep. Device half of certificate rotation (iotctl rotate).
#   sudo iot-rotate-device csr                 new key (stays here) + CSR on stdout
#   sudo iot-rotate-device activate < new.crt  switch, restart, auto-restore on failure
#   sudo iot-rotate-device rollback | finalize
set -euo pipefail
umask 077
CFG="${FLEET_GG_CONFIG:-/etc/greengrass/config.yaml}"
ROT="${FLEET_ROT_DIR:-/var/lib/iot-fleet-device/rotation}"
SVC="${FLEET_GG_SERVICE:-greengrass-lite.target}"
SKIP_SYSTEM="${FLEET_SKIP_SYSTEM:-0}"
TIMEOUT="${FLEET_CONNECT_TIMEOUT:-180}"
PATTERN="${FLEET_CONNECT_PATTERN:-Connected to IoT core|Successfully connected|MQTT connection established}"
die() { echo "ERROR: $*" >&2; exit 1; }
log() { echo "==> $*" >&2; }
cfg() { sed -n "s/^ *$1: *\"\\{0,1\\}\\([^\"]*\\)\"\\{0,1\\} *\$/\\1/p" "$CFG" | head -1; }
pub_key()  { openssl pkey -in "$1" -pubout -outform DER | sha256sum | cut -c1-64; }
pub_cert() { openssl x509 -in "$1" -noout -pubkey | openssl pkey -pubin -outform DER | sha256sum | cut -c1-64; }
[ -f "$CFG" ] || die "Greengrass is not configured ($CFG)"
THING="$(cfg thingName)"; CERT="$(cfg certificateFilePath)"; KEY="$(cfg privateKeyPath)"
[[ "$THING" =~ ^edge-(rpi|nuc)-[0-9a-f]{8}$ ]] || die "unexpected thingName"
restart() { [ "$SKIP_SYSTEM" = 1 ] || systemctl restart "$SVC"; }
connected() {
  if [ -n "${FLEET_CONNECT_CHECK:-}" ]; then eval "$FLEET_CONNECT_CHECK"; return; fi
  local since="$1" i
  for i in $(seq 1 "$TIMEOUT"); do
    journalctl --since "@$since" -u 'ggl.*' -q 2>/dev/null | grep -qE "$PATTERN" && return 0
    sleep 1
  done
  return 1
}
pair() { install -m 0644 "$1" "$CERT.new" && mv -f "$CERT.new" "$CERT"; install -m 0600 "$2" "$KEY.new" && mv -f "$KEY.new" "$KEY"
         [ "$SKIP_SYSTEM" = 1 ] || chown ggcore:ggcore "$CERT" "$KEY"; }
case "${1:-}" in
  csr)
    install -d -m 0700 "$ROT"
    if [ ! -s "$ROT/next.key" ]; then
      openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$ROT/next.key.tmp" 2>/dev/null
      chmod 600 "$ROT/next.key.tmp"; mv "$ROT/next.key.tmp" "$ROT/next.key"
    fi
    openssl req -new -key "$ROT/next.key" -subj "/CN=$THING" ;;
  activate)
    [ -s "$ROT/next.key" ] || die "no pending key; run csr first"
    new="$ROT/new.crt"; cat > "$new"
    [ "$(pub_cert "$new")" = "$(pub_key "$ROT/next.key")" ] || die "certificate does not match the pending key"
    if cmp -s "$new" "$CERT"; then log "already active"; exit 0; fi
    install -d -m 0700 "$ROT/prev"
    [ -s "$ROT/prev/key" ] || { install -m 0644 "$CERT" "$ROT/prev/cert"; install -m 0600 "$KEY" "$ROT/prev/key"; }
    since="$(date +%s)"
    pair "$new" "$ROT/next.key"; restart
    if connected "$since"; then log "reconnected with the new certificate"
    else pair "$ROT/prev/cert" "$ROT/prev/key"; restart; die "no connection with the new certificate; previous pair restored"; fi ;;
  rollback)
    [ -s "$ROT/prev/key" ] || die "no previous certificate saved"
    pair "$ROT/prev/cert" "$ROT/prev/key"; restart; log "previous certificate restored" ;;
  finalize)
    [ -d "$ROT" ] || exit 0
    for f in "$ROT/prev/key" "$ROT/next.key"; do [ -s "$f" ] && shred -u "$f"; done
    rm -rf "$ROT"; log "previous key destroyed" ;;
  *) die "usage: iot-rotate-device csr|activate|rollback|finalize" ;;
esac
EOF
}

SELF="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
content_self() { cat "$SELF"; }

# path|mode|owner|generator
managed_files() {
  cat <<EOF
/etc/modprobe.d/iot-fleet.conf|644|root:root|content_modprobe
/etc/udev/rules.d/60-iot-fleet-usb.rules|644|root:root|content_udev_usb
/etc/sudoers.d/iot-admin|440|root:root|content_sudoers
/etc/sudoers.d/iot-wifi|440|root:root|content_sudoers_wifi
/etc/apt/preferences.d/iot-fleet|644|root:root|content_apt_pin
/etc/apt/apt.conf.d/99iot-fleet-offline|644|root:root|content_apt_offline
/etc/default/motd-news|644|root:root|content_motd_news
/etc/netplan/90-iot-fleet.yaml|600|root:root|content_netplan
/etc/ssh/sshd_config.d/10-iot-fleet.conf|644|root:root|content_sshd
$CONF_DIR/firewall.nft|644|root:root|content_firewall
$SBIN/iot-firewall-refresh|755|root:root|content_firewall_refresh
$UNITS/iot-firewall.service|644|root:root|content_unit_firewall
$UNITS/iot-firewall-refresh.service|644|root:root|content_unit_refresh
$UNITS/iot-firewall-refresh.timer|644|root:root|content_timer_refresh
$UNITS/iot-firstboot.service|644|root:root|content_unit_firstboot
$UNITS/iot-growfs.service|644|root:root|content_unit_growfs
$UNITS/iot-hostkey.service|644|root:root|content_unit_hostkey
$UNITS/iot-jobs-agent.service|644|root:root|content_unit_jobs_agent
$UNITS/iot-staged-upgrade.service|644|root:root|content_unit_staged_upgrade
$SBIN/iot-growfs|755|root:root|content_growfs
$SBIN/iot-wifi|755|root:root|content_wifi
$SBIN/iot-firstboot|755|root:root|content_firstboot
$SBIN/iot-jobs-agent|755|root:root|content_jobs_agent
$SBIN/iot-staged-upgrade|755|root:root|content_staged_upgrade
$SBIN/iot-rotate-device|755|root:root|content_rotate
$SBIN/edge-host-prep|755|root:root|content_self
EOF
}

mode_of() { stat -c %a "$1" 2>/dev/null || echo none; }
network_sources() {   # apt source files other than the managed empty sources.list
  local f; for f in "$ROOT"/etc/apt/sources.list.d/*; do [ -e "$f" ] && echo "${f#"$ROOT"}"; done; return 0
}
other_humans() {   # login-capable accounts other than iot-admin
  awk -F: -v m="$MGR" '$3>=1000 && $3<65534 && $1!=m && $7!~/(nologin|false)$/ {print $1}' "$(passwd_file)" 2>/dev/null
}
os_key() { echo "$(kv "$ROOT/etc/os-release" ID):$(kv "$ROOT/etc/os-release" VERSION_ID)"; }
stored_platform() { cat "$ROOT$CONF_DIR/platform" 2>/dev/null || true; }
platform_packages() { local v="PACKAGES_$1[@]"; printf '%s\n' "${!v}"; }
pkg_installed() { dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q 'install ok installed'; }
other_netplan() { local f; for f in "$ROOT"/etc/netplan/*.yaml; do [ -e "$f" ] && [ "${f##*/}" != 90-iot-fleet.yaml ] && echo "${f#"$ROOT"}"; done; return 0; }
HOSTKEY_LINE_RE='^from="127\.0\.0\.1,::1",no-agent-forwarding,no-port-forwarding,no-X11-forwarding ssh-ed25519 [A-Za-z0-9+/]{68}( [^[:space:]]+)?$'

# =================================================================== check
cmd_check() {
  local drift=0 path mode owner gen plat
  [ "$(os_key)" = ubuntu:24.04 ] || { echo "OS is $(os_key), not ubuntu:24.04"; drift=1; }
  plat="$(stored_platform)"
  [[ "$plat" =~ ^(rpi|nuc)$ ]] || { echo "platform missing or invalid in $CONF_DIR/platform"; drift=1; }
  while IFS='|' read -r path mode owner gen; do
    if ! cmp -s <("$gen") "$ROOT$path" 2>/dev/null; then echo "file $path differs or is missing"; drift=1
    elif [ "$(mode_of "$ROOT$path")" != "$mode" ]; then echo "file $path mode $(mode_of "$ROOT$path"), want $mode"; drift=1; fi
  done < <(managed_files)
  [ -s "$ROOT$CONF_DIR/station.conf" ] || { echo "station.conf missing"; drift=1; }
  [ -s "$ROOT$CONF_DIR/station-ca.pem" ] || { echo "station-ca.pem missing"; drift=1; }
  local ak="$ROOT$MGR_HOME/.ssh/authorized_keys"
  if [ ! -s "$ak" ]; then echo "$MGR authorized_keys missing"; drift=1
  elif [ "$(grep -c . "$ak")" != 1 ] || ! grep -qE "$HOSTKEY_LINE_RE" "$ak"; then
    echo "$MGR authorized_keys must hold exactly the station key, localhost-only"; drift=1
  fi
  [ "$(mode_of "$ROOT$SERVICE_DATA")" = 750 ] || { echo "dir $SERVICE_DATA missing or mode not 750"; drift=1; }
  [ ! -L "$ROOT/etc/resolv.conf" ] || { echo "/etc/resolv.conf is a symlink (systemd-resolved): the station must be the only resolver"; drift=1; }
  for path in $(other_netplan); do echo "netplan file $path (only 90-iot-fleet.yaml is allowed)"; drift=1; done
  if [ "$IMAGE_MODE" != 1 ] || [ "$APT_SOURCES_REMOVED" = 1 ]; then
    for path in $(network_sources); do echo "network package source $path (packages arrive only in HostUpdate change sets)"; drift=1; done
    cmp -s <(content_apt_sources) "$ROOT/etc/apt/sources.list" 2>/dev/null || { echo "/etc/apt/sources.list must hold no sources"; drift=1; }
  fi
  for u in "${NO_SELF_UPDATE_UNITS[@]}"; do
    [ "$(readlink "$ROOT$UNITS/$u" 2>/dev/null)" = /dev/null ] || { echo "$u not masked (the device must never start an update)"; drift=1; }
  done
  local lock="$ROOT$CONF_DIR/artifacts.lock" u
  if [ ! -s "$lock" ]; then echo "artifacts.lock missing"; drift=1
  elif [ "$(sha256sum "$ROOT$GG_DIR/AmazonRootCA1.pem" 2>/dev/null | cut -c1-64)" != "$(kv "$lock" AMAZON_ROOT_CA1_SHA256)" ]; then
    echo "Amazon Root CA 1 missing or not the pinned file"; drift=1
  fi
  for u in $(other_humans); do echo "login-capable account $u (only $MGR is allowed)"; drift=1; done
  user_exists "$MGR" || { echo "user $MGR missing"; drift=1; }
  if [ "$SKIP_SYSTEM" != 1 ]; then
    local p
    for p in "${PACKAGES[@]}" $( [ -z "$plat" ] || platform_packages "$plat"); do
      pkg_installed "$p" || { echo "package $p not installed"; drift=1; }
    done
    for p in "${PURGED[@]}"; do ! pkg_installed "$p" || { echo "package $p must not be installed"; drift=1; }; done
    case "$plat:$(uname -m)" in rpi:aarch64|nuc:x86_64|:*) ;; *) echo "platform $plat does not match architecture $(uname -m)"; drift=1 ;; esac
    local pkg ver; pkg="$(kv "$lock" GREENGRASS_LITE_PACKAGE)"; ver="$(kv "$lock" GREENGRASS_LITE_VERSION)"
    [ "$(dpkg-query -W -f='${Version}' "$pkg" 2>/dev/null)" = "$ver" ] || { echo "Greengrass nucleus lite $ver not installed"; drift=1; }
    [ "$(passwd -S "$MGR" 2>/dev/null | awk '{print $2}')" = L ] || { echo "$MGR password not locked"; drift=1; }
    for g in "${GROUPS_GGC[@]}"; do id -nG ggc_user 2>/dev/null | grep -qw "$g" || { echo "ggc_user missing or not in $g"; drift=1; }; done
    [ "$(stat -c %U:%G "$SERVICE_DATA" 2>/dev/null)" = ggc_user:ggc_group ] || { echo "$SERVICE_DATA not owned by ggc_user:ggc_group"; drift=1; }
    for u in iot-firewall.service iot-firewall-refresh.timer iot-hostkey.service ssh.service iot-staged-upgrade.service; do
      systemctl is-enabled --quiet "$u" 2>/dev/null || { echo "$u not enabled"; drift=1; }
    done
    if [ -e "$ROOT/var/lib/iot-fleet-device/enrolled" ]; then
      systemctl is-enabled --quiet iot-jobs-agent.service 2>/dev/null || { echo "iot-jobs-agent.service not enabled"; drift=1; }
    fi
    for u in ssh.socket systemd-resolved.service; do
      ! systemctl is-enabled --quiet "$u" 2>/dev/null || { echo "$u is enabled"; drift=1; }
    done
    [ "$IMAGE_MODE" = 1 ] || nft list table inet iotfw >/dev/null 2>&1 || { echo "firewall table inet iotfw not loaded"; drift=1; }
  fi
  [ "$drift" = 0 ] && echo "host baseline v$HOST_PREP_VERSION: no drift"
  return "$drift"
}

# =================================================================== apply
install_content() {  # install_content <path> <mode> <owner> <generator>
  local dst="$ROOT$1" tmp
  mkdir -p "$(dirname "$dst")"
  tmp="$(mktemp "$(dirname "$dst")/.edge.XXXXXX")"
  "$4" > "$tmp"; chmod "$2" "$tmp"
  [ "$SKIP_SYSTEM" = 1 ] || chown "$3" "$tmp"
  case "$1" in /etc/sudoers.d/*) [ "$SKIP_SYSTEM" = 1 ] || visudo -cqf "$tmp" || { rm -f "$tmp"; die "$1 failed validation"; } ;; esac
  mv -f "$tmp" "$dst"
}

check_station_conf() {
  local f="$1" host port
  [ -f "$f" ] || die "--station-conf $f not found"
  ! grep -vE '^(#.*|[A-Z_]+=[A-Za-z0-9.:_-]*|)$' "$f" | grep -q . || die "station.conf: only KEY=VALUE lines with simple values are allowed"
  host="$(kv "$f" STATION_HOST)"; port="$(kv "$f" STATION_ENROLL_PORT)"
  [[ "$host" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ || ( "$host" =~ ^[0-9A-Fa-f:]+$ && "$host" == *:* ) ]] \
    || die "station.conf: STATION_HOST must be the station's IP address (devices never use DNS for it)"
  [[ "${port:-8884}" =~ ^[0-9]{2,5}$ ]] || die "station.conf: invalid STATION_ENROLL_PORT"
}

install_greengrass() {   # install_greengrass <dir with artifacts.lock, .deb, AmazonRootCA1.pem>
  local d="$1" lock deb sha pkg ver
  lock="$d/artifacts.lock"; [ -f "$lock" ] || die "--greengrass: $lock missing"
  deb="$(kv "$lock" GREENGRASS_LITE_DEB)"; sha="$(kv "$lock" GREENGRASS_LITE_SHA256)"
  pkg="$(kv "$lock" GREENGRASS_LITE_PACKAGE)"; ver="$(kv "$lock" GREENGRASS_LITE_VERSION)"
  [[ "$ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$pkg" =~ ^[a-z0-9][a-z0-9+.-]+$ && "$sha" =~ ^[0-9a-f]{64}$ && "$deb" =~ ^[A-Za-z0-9._+-]+\.deb$ ]] \
    || die "artifacts.lock is not pinned (run on the workstation: workstation/image.sh pin-greengrass)"
  [ "$(sha256sum "$d/$deb" | cut -c1-64)" = "$sha" ] || die "sha256 mismatch for $deb"
  [ "$(sha256sum "$d/AmazonRootCA1.pem" | cut -c1-64)" = "$(kv "$lock" AMAZON_ROOT_CA1_SHA256)" ] || die "sha256 mismatch for AmazonRootCA1.pem"
  install -d -m 0755 "$ROOT$GG_DIR" "$ROOT$CONF_DIR"
  install -m 0644 "$d/AmazonRootCA1.pem" "$ROOT$GG_DIR/AmazonRootCA1.pem"
  install -m 0644 "$lock" "$ROOT$CONF_DIR/artifacts.lock"
  if [ "$SKIP_SYSTEM" = 1 ] || [ "$(dpkg-query -W -f='${Version}' "$pkg" 2>/dev/null)" != "$ver" ]; then
    # --allow-downgrades: iot-staged-upgrade reinstalls the previous package if a new one fails
    sysrun apt-get install -y -q --allow-downgrades "$d/$deb"
  fi
  # keep the installed package: the fallback for the next staged upgrade
  local keep="$ROOT/var/lib/iot-fleet-device/nucleus/current"
  if [ "$(cd "$d" && pwd -P)" != "$(cd "$keep" 2>/dev/null && pwd -P)" ]; then
    rm -rf "$keep"; install -d -m 0700 "$keep"
    cp "$lock" "$d/$deb" "$d/AmazonRootCA1.pem" "$keep/"
  fi
}

remove_network_sources() {
  local f; for f in $(network_sources); do rm -f "$ROOT$f"; done
  install -d "$ROOT/etc/apt"; content_apt_sources > "$ROOT/etc/apt/sources.list"
  # drop the downloaded indexes too: apt has nothing to fetch from and nothing to pick from
  find "$ROOT/var/lib/apt/lists" -mindepth 1 -maxdepth 1 -type f ! -name lock -delete 2>/dev/null || true
  APT_SOURCES_REMOVED=1
}

cmd_apply() {
  local sconf="" sca="" skey="" ggdir=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --station-conf) sconf="$2"; shift 2 ;; --station-ca) sca="$2"; shift 2 ;;
      --station-key) skey="$2"; shift 2 ;; --greengrass) ggdir="$2"; shift 2 ;;
      --image) IMAGE_MODE=1; shift ;; --platform) PLATFORM="${2:-}"; shift 2 ;;
      *) die "unknown option $1" ;;
    esac
  done
  # ---- validate before changing anything
  [ "$(os_key)" = ubuntu:24.04 ] || die "this baseline is for Ubuntu 24.04 LTS Server; this host runs $(os_key)"
  local cur; cur="$(stored_platform)"
  if [ -z "$PLATFORM" ]; then
    PLATFORM="$cur"; [ -n "$PLATFORM" ] || die "first apply needs --platform rpi|nuc"
  fi
  [[ "$PLATFORM" =~ ^(rpi|nuc)$ ]] || die "--platform must be rpi or nuc"
  [ -z "$cur" ] || [ "$cur" = "$PLATFORM" ] || die "this host is recorded as platform $cur, not $PLATFORM"
  if [ "$IMAGE_MODE" != 1 ] && [ "$SKIP_SYSTEM" != 1 ]; then
    case "$PLATFORM:$(uname -m)" in rpi:aarch64|nuc:x86_64) ;; *) die "platform $PLATFORM does not match architecture $(uname -m)" ;; esac
  fi
  [ -z "$sconf" ] || check_station_conf "$sconf"
  [ -n "$sconf" ] || [ -s "$ROOT$CONF_DIR/station.conf" ] || die "first apply needs --station-conf"
  if [ -n "$sca" ]; then openssl x509 -in "$sca" -noout 2>/dev/null || die "--station-ca is not a PEM certificate"; fi
  [ -n "$sca" ] || [ -s "$ROOT$CONF_DIR/station-ca.pem" ] || die "first apply needs --station-ca"
  if [ -n "$skey" ]; then
    [ "$(grep -c . "$skey")" = 1 ] && grep -qE '^ssh-ed25519 [A-Za-z0-9+/]{68}( [^[:space:]]+)?$' "$skey" \
      || die "--station-key must be the station's ssh-ed25519 public key (one line)"
  fi
  [ -n "$skey" ] || [ -s "$ROOT$MGR_HOME/.ssh/authorized_keys" ] || die "first apply needs --station-key"
  [ -n "$ggdir" ] || [ -s "$ROOT$CONF_DIR/artifacts.lock" ] || die "first apply needs --greengrass <dir>"

  # ---- packages, Greengrass nucleus lite, accounts
  install -d -m 0755 "$ROOT$CONF_DIR"
  echo "$PLATFORM" > "$ROOT$CONF_DIR/platform"
  install_content /etc/apt/preferences.d/iot-fleet 644 root:root content_apt_pin
  if [ "$SKIP_SYSTEM" != 1 ]; then
    export DEBIAN_FRONTEND=noninteractive
    local missing=() purge=() p
    for p in "${PURGED[@]}"; do ! pkg_installed "$p" || purge+=("$p"); done
    if [ "${#purge[@]}" -gt 0 ]; then apt-get purge -y -q "${purge[@]}" && apt-get autoremove -y -q --purge; fi
    for p in "${PACKAGES[@]}" $(platform_packages "$PLATFORM"); do pkg_installed "$p" || missing+=("$p"); done
    if [ "${#missing[@]}" -gt 0 ]; then
      # only the image build (on the workstation) reaches Ubuntu; a device gets
      # packages only in HostUpdate change sets
      [ "$IMAGE_MODE" = 1 ] || die "package(s) ${missing[*]} missing: add them in a HostUpdate change set (workstation/hostupdate.sh)"
      apt-get update -q && apt-get install -y -q "${missing[@]}"
    fi
    getent group ggc_group >/dev/null || groupadd --system ggc_group
    id ggc_user >/dev/null 2>&1 || useradd --system --gid ggc_group --no-create-home --shell /usr/sbin/nologin ggc_user
    usermod -aG "$(IFS=,; echo "${GROUPS_GGC[*]}")" ggc_user
    rm -rf /etc/cloud /var/lib/cloud
  else
    echo "purge ${PURGED[*]}" >> "${FLEET_SYSRUN_LOG:-/dev/null}"
  fi
  [ -z "$ggdir" ] || install_greengrass "$ggdir"
  if ! user_exists "$MGR"; then
    sysrun useradd --create-home --home-dir "$MGR_HOME" --shell /bin/bash --comment "IoT fleet management" "$MGR"
    # test mode: mirror the new account in the fake root
    [ "$SKIP_SYSTEM" != 1 ] || echo "$MGR:x:1000:1000:IoT fleet management:$MGR_HOME:/bin/bash" >> "$(passwd_file)"
  fi
  sysrun passwd -l "$MGR"
  local u
  for u in $(other_humans); do       # the only login account is iot-admin
    sysrun usermod --lock --expiredate 1 --shell /usr/sbin/nologin "$u"
    sysrun gpasswd -d "$u" sudo
    # test mode: mirror the shell change in the fake root so check sees it
    [ "$SKIP_SYSTEM" != 1 ] || sed -i "s#^\($u:\([^:]*:\)\{5\}\)[^:]*\$#\1/usr/sbin/nologin#" "$(passwd_file)"
    echo "Locked account '$u': only $MGR may log in."
  done

  # ---- no network package sources (after the image build's last install)
  remove_network_sources
  local u; for u in "${NO_SELF_UPDATE_UNITS[@]}"; do
    install -d "$ROOT$UNITS"; ln -sfn /dev/null "$ROOT$UNITS/$u"      # = systemctl mask, offline
  done

  # ---- files
  local path mode owner gen
  while IFS='|' read -r path mode owner gen; do install_content "$path" "$mode" "$owner" "$gen"; done < <(managed_files)
  install -d -m 0750 "$ROOT$SERVICE_DATA"
  local f; for f in $(other_netplan); do rm -f "$ROOT$f"; done       # e.g. cloud-init's 50-cloud-init.yaml
  # the station is the only resolver: a plain resolv.conf (filled by iot-firewall-refresh), no resolved stub
  if [ -L "$ROOT/etc/resolv.conf" ] || [ ! -e "$ROOT/etc/resolv.conf" ]; then
    rm -f "$ROOT/etc/resolv.conf"
    printf '# Managed by iot-firewall-refresh: the station is the only resolver\n' > "$ROOT/etc/resolv.conf"
  fi
  install -d -m 0700 "$ROOT/var/lib/iot-fleet-device" "$ROOT$MGR_HOME/.ssh"
  [ -z "$sconf" ] || install -m 0644 "$sconf" "$ROOT$CONF_DIR/station.conf"
  [ -z "$sca" ] || install -m 0644 "$sca" "$ROOT$CONF_DIR/station-ca.pem"
  if [ -n "$skey" ]; then
    printf 'from="127.0.0.1,::1",no-agent-forwarding,no-port-forwarding,no-X11-forwarding %s\n' "$(cat "$skey")" \
      > "$ROOT$MGR_HOME/.ssh/authorized_keys.new"
    chmod 600 "$ROOT$MGR_HOME/.ssh/authorized_keys.new"
    mv -f "$ROOT$MGR_HOME/.ssh/authorized_keys.new" "$ROOT$MGR_HOME/.ssh/authorized_keys"
  fi
  if [ "$SKIP_SYSTEM" != 1 ]; then
    chown ggc_user:ggc_group "$SERVICE_DATA"
    chown -R "$MGR:$MGR" "$MGR_HOME/.ssh"
  fi

  # ---- services
  local gg_svc; gg_svc="$(kv "$ROOT$CONF_DIR/station.conf" GG_SERVICE)"; gg_svc="${gg_svc:-greengrass-lite.target}"
  sysrun systemctl enable iot-firewall.service iot-firewall-refresh.timer iot-hostkey.service iot-growfs.service ssh.service iot-staged-upgrade.service
  sysrun systemctl disable ssh.socket systemd-resolved.service
  sysrun systemctl mask systemd-resolved.service
  if [ -e "$ROOT/var/lib/iot-fleet-device/enrolled" ]; then
    sysrun systemctl disable iot-firstboot.service
    sysrun systemctl enable iot-jobs-agent.service
  else
    sysrun systemctl enable iot-firstboot.service
    sysrun systemctl disable "$gg_svc" iot-jobs-agent.service   # start only after enrollment
  fi
  runtime modprobe -r dvb_usb_rtl28xxu || true
  runtime udevadm control --reload-rules
  runtime udevadm trigger
  runtime netplan generate                 # takes effect at the next boot
  runtime /usr/local/sbin/iot-firewall-refresh
  if [ "$IMAGE_MODE" != 1 ]; then
    sysrun sshd -t || die "sshd configuration invalid"
    sysrun systemctl reload ssh
    sysrun systemctl daemon-reload
  fi
  cmd_check
}

cmd_package_state() {
  local adm="$ROOT/var/lib/dpkg" lock="$ROOT$CONF_DIR/artifacts.lock" sha=0 skip list
  while [ $# -gt 0 ]; do
    case "$1" in
      --admindir) adm="$2"; shift 2 ;; --lock) lock="$2"; shift 2 ;; --sha) sha=1; shift ;;
      *) die "package-state: unknown option $1" ;;
    esac
  done
  [ -f "$adm/status" ] || die "package-state: no dpkg database in $adm"
  skip="$(kv "$lock" GREENGRASS_LITE_PACKAGE)"
  list="$("${FLEET_DPKG_QUERY:-dpkg-query}" --admindir="$adm" -W -f='${Status}|${Package}=${Version}\n' \
          | sed -n 's/^install ok installed|//p' | { if [ -n "$skip" ]; then grep -v -- "^$skip=" || true; else cat; fi; } \
          | LC_ALL=C sort -u)"
  if [ "$sha" = 1 ]; then printf '%s\n' "$list" | sha256sum | cut -c1-64; else printf '%s\n' "$list"; fi
}

case "${1:-}" in
  package-state) shift; cmd_package_state "$@" ;;
  check) [ "$SKIP_SYSTEM" = 1 ] || [ "$(id -u)" = 0 ] || die "run with sudo"; cmd_check ;;
  apply) [ "$SKIP_SYSTEM" = 1 ] || [ "$(id -u)" = 0 ] || die "run with sudo"; shift; cmd_apply "$@" ;;
  show-file)
    case "${2:-}" in
      iot-firstboot) content_firstboot ;; iot-rotate-device) content_rotate ;; iot-staged-upgrade) content_staged_upgrade ;;
      iot-jobs-agent) content_jobs_agent ;;
      firewall.nft) content_firewall ;; iot-firewall-refresh) content_firewall_refresh ;; sshd) content_sshd ;;
      iot-wifi) content_wifi ;; iot-growfs) content_growfs ;; netplan) content_netplan ;;
      *) die "show-file: iot-firstboot|iot-jobs-agent|iot-rotate-device|iot-staged-upgrade|firewall.nft|iot-firewall-refresh|sshd|iot-wifi|iot-growfs|netplan" ;;
    esac ;;
  *) n=$(grep -n '^# Installed copy' "$0" | cut -d: -f1); sed -n "2,${n}s/^# \{0,1\}//p" "$0"; exit 2 ;;
esac
