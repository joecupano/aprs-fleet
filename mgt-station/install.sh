#!/usr/bin/env bash
# Install or update the IoT management station (run as root from a checkout).
#
#   sudo mgt-station/install.sh --env station.env [--sudo-nopasswd]
#
# Creates
#   group   iot-management   people allowed to administer the fleet
#   user    iot-fleet      service account; owns every secret; no login
#   /opt/iot-fleet           a copy of mgt-station/ (only), root-owned,
#                            read-only to everyone else
#   /var/lib/iot-fleet       state + secrets (iot-fleet, 0700): device SSH key,
#                            Roles Anywhere client key, enrollment tokens/queue, releases ...
#   /var/log/iot-fleet/audit.log   per-person audit trail (iotctl)
#   /etc/iot-fleet           station.env, MQTT broker files, station-ca.pem and
#                            rolesanywhere-ca.pem (public)
#   /etc/iot-fleet/public    what Pi images need from the station, all public:
#                            station-ca.pem, station-key.pub, station.conf,
#                            host-prep.sha256 (fetched by workstation/image.sh)
#   /etc/iot-fleet/private   the two CA keys (root only, 0700)
#   /usr/local/bin/iotctl    what people run: sudo -u iot-fleet .../iotctl
# Installs AWS CLI v2 if missing. Configures mosquitto (enrollment, MQTT/TLS),
# nginx stream (TLS pass-through to AWS, and the apt cache, for the edge devices),
# apt-cacher-ng (Ubuntu archives only), dnsmasq (DNS) and chrony (NTP) for the
# edge devices, iot-enrolld, and AWS credentials for iot-fleet: EC2 instance profile or
# IAM Roles Anywhere. No AWS access keys are stored, ever.
#
# Certificates are issued and renewed by renew-certs.sh, here and daily by
# iot-fleet-renew-certs.timer (root).
# Re-running is safe: existing keys, CAs, tokens and state are kept.
# Add people:    usermod -aG iot-management <user>
# Remove people: gpasswd -d <user> iot-management    (one step; nothing on the Pis changes)
set -euo pipefail
umask 022
SRC="$(cd "$(dirname "$0")" && pwd)"        # mgt-station/ in the checkout
ROOT="${STATION_ROOT:-}"              # tests: fake filesystem root
SKIP_SYSTEM="${FLEET_SKIP_SYSTEM:-0}"  # tests: log system commands instead of running them
FLEET=/opt/iot-fleet STATE=/var/lib/iot-fleet ETC=/etc/iot-fleet LOGDIR=/var/log/iot-fleet
SVC=iot-fleet GROUP=iot-management
die() { echo "ERROR: $*" >&2; exit 1; }
log() { echo "==> $*" >&2; }
warn() { echo "WARNING: $*" >&2; }
sysrun() { if [ "$SKIP_SYSTEM" = 1 ]; then echo "$*" >> "${FLEET_SYSRUN_LOG:-/dev/null}"; else "$@"; fi; }
own() { [ "$SKIP_SYSTEM" = 1 ] || chown "$@"; }
slib() { python3 -I "$SRC/lib/stationlib.py" "$@"; }

envfile="" nopw=0
while [ $# -gt 0 ]; do
  case "$1" in --env) envfile="$2"; shift 2 ;; --sudo-nopasswd) nopw=1; shift ;; *) die "unknown option $1" ;; esac
done
[ "$SKIP_SYSTEM" = 1 ] || [ "$(id -u)" = 0 ] || die "run as root"
[ -n "$envfile" ] || die "usage: mgt-station/install.sh --env station.env"
[ -f "$envfile" ] || die "$envfile not found. Create it first: cp mgt-station/station.env.example station.env, then edit it (docs/FIRST-TIME-SETUP.md, step S4)"
slib check-env "$envfile" --allow-missing-ra >/dev/null
kv() { sed -n "s/^\(export \)\{0,1\}$1=\(.*\)$/\2/p" "$envfile" | tail -1 | tr -d '"'"'"; }
MODE="$(kv CRED_MODE)"; HOST="$(kv STATION_HOST)"; EDGE_IP="$(kv STATION_EDGE_IP)"
# Roles Anywhere: the RA_* ARNs come from bootstrap step 8, which needs the CA this script
# creates. So the first run may lack them: install everything else, and finish on re-run.
RA_PENDING=0
if [ "$MODE" = rolesanywhere ]; then
  for k in RA_TRUST_ANCHOR_ARN RA_PROFILE_ARN RA_ROLE_ARN; do [ -n "$(kv $k)" ] || RA_PENDING=1; done
fi

# ---- packages (Debian/Ubuntu)
if [ "$SKIP_SYSTEM" != 1 ]; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -q
  apt-get install -y -q mosquitto nginx libnginx-mod-stream dnsmasq chrony apt-cacher-ng python3 python3-paho-mqtt openssl openssh-client curl unzip git
  # AWS CLI v2 (the official installer; --update makes re-runs safe)
  if ! command -v aws >/dev/null; then
    case "$(uname -m)" in x86_64|aarch64) ;; *) die "AWS CLI v2 has no Linux installer for $(uname -m)" ;; esac
    awsdir="$(mktemp -d)"
    curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-$(uname -m).zip" -o "$awsdir/awscliv2.zip"
    unzip -q "$awsdir/awscliv2.zip" -d "$awsdir"
    "$awsdir/aws/install" --update >/dev/null
    rm -rf "$awsdir"
  fi
  aws --version >/dev/null || die "the AWS CLI does not run"
  [ -x "$SRC/bin/localproxy" ] || die "mgt-station/bin/localproxy is missing from the repository checkout. The repository includes a prebuilt binary for Ubuntu 24.04 x86-64. For other platforms, build it from source (https://github.com/aws-samples/aws-iot-securetunneling-localproxy/blob/main/docs/BUILD.md) and place it at mgt-station/bin/localproxy before running install.sh."
  install -m 0755 "$SRC/bin/localproxy" /usr/local/bin/localproxy
  if ldd /usr/local/bin/localproxy 2>&1 | grep -q 'not found'; then
    die "localproxy is missing shared libraries. Install the runtime packages that provide them (for example libssl3, zlib1g, libstdc++6; these are normally present on Ubuntu Server 24.04)."
  fi
  if [ "$MODE" = rolesanywhere ]; then
    [ -x "$SRC/bin/aws_signing_helper" ] || die "mgt-station/bin/aws_signing_helper is missing from the repository checkout. The repository includes a prebuilt binary for Ubuntu 24.04 x86-64. For other platforms, download it from https://docs.aws.amazon.com/rolesanywhere/latest/userguide/credential-helper.html and place it at mgt-station/bin/aws_signing_helper before running install.sh."
    install -m 0755 "$SRC/bin/aws_signing_helper" /usr/local/bin/aws_signing_helper
  fi
fi

# ---- accounts
getent_group() { if [ "$SKIP_SYSTEM" = 1 ]; then grep -q "^$1:" "$ROOT/etc/group" 2>/dev/null; else getent group "$1" >/dev/null 2>&1; fi; }
getent_user()  { if [ "$SKIP_SYSTEM" = 1 ]; then grep -q "^$1:" "$ROOT/etc/passwd" 2>/dev/null; else getent passwd "$1" >/dev/null 2>&1; fi; }
getent_group "$GROUP" || sysrun groupadd "$GROUP"
getent_user "$SVC" || sysrun useradd --system --home-dir "$STATE" --no-create-home --shell /usr/sbin/nologin --user-group "$SVC"
[ "$SKIP_SYSTEM" = 1 ] || usermod -aG mosquitto "$SVC" 2>/dev/null || true

# ---- code (read-only)
# Replaced as a whole, so files removed or moved in the checkout don't linger.
[ "$SRC" != "$FLEET" ] || die "run install.sh from the repository checkout (mgt-station/install.sh), not from $FLEET"
rm -rf "$ROOT$FLEET"; install -d -m 0755 "$ROOT$FLEET"
( cd "$SRC" && git ls-files -z -co --exclude-standard 2>/dev/null || find . -type f -not -path './.git/*' -printf '%P\0' ) |
  while IFS= read -r -d '' f; do
    case "$f" in .git*|station.env) continue ;; esac
    [ -f "$SRC/$f" ] || continue
    install -D -m "$( [ -x "$SRC/$f" ] && echo 0755 || echo 0644 )" "$SRC/$f" "$ROOT$FLEET/$f"
  done
own -R root:root "$ROOT$FLEET"

# ---- state, logs, config
install -d -m 0700 "$ROOT$STATE" "$ROOT$STATE/ssh" "$ROOT$STATE/mqtt" "$ROOT$STATE/.aws" "$ROOT$STATE/enroll"
install -d -m 0750 "$ROOT$LOGDIR"; touch "$ROOT$LOGDIR/audit.log"; chmod 0640 "$ROOT$LOGDIR/audit.log"
install -d -m 0755 "$ROOT$ETC"; install -d -m 0750 "$ROOT$ETC/mqtt"
install -m 0640 "$envfile" "$ROOT$ETC/station.env"
own -R "$SVC:$SVC" "$ROOT$STATE"; own "$SVC:$GROUP" "$ROOT$LOGDIR" "$ROOT$LOGDIR/audit.log"
own "root:$SVC" "$ROOT$ETC/station.env"; own "$SVC:mosquitto" "$ROOT$ETC/mqtt"

# ---- CA keys: root only. iot-fleet never reads them; renew-certs.sh (root) signs.
PRIV="$ROOT$ETC/private" RA="$ROOT$STATE/rolesanywhere"
no_link() { local p; for p in "$@"; do [ ! -L "$p" ] || die "$p is a symbolic link; refusing to continue"; done; }
no_link "$PRIV" "$ROOT$STATE/ca" "$ROOT$STATE/ca/ca.key" "$RA" "$RA/ca.key" "$RA/cert.pem" "$RA/key.pem" "$RA/certs"
install -d -m 0700 "$PRIV"; own root:root "$PRIV"
# Migrate an older install, which kept the CA keys in iot-fleet's state directory.
if [ -s "$ROOT$STATE/ca/ca.key" ] && [ ! -e "$PRIV/station-ca.key" ]; then
  install -m 0644 "$ROOT$STATE/ca/ca.pem" "$ROOT$ETC/station-ca.pem"
  mv "$ROOT$STATE/ca/ca.key" "$PRIV/station-ca.key"
  rm -f "$ROOT$STATE/ca/ca.pem" "$ROOT$STATE/ca/ca.srl"; rmdir "$ROOT$STATE/ca" 2>/dev/null || true
  log "moved the station CA key to $ETC/private (root only)"
fi
if [ -s "$RA/ca.key" ] && [ ! -e "$PRIV/rolesanywhere-ca.key" ]; then
  install -m 0644 "$RA/ca.pem" "$ROOT$ETC/rolesanywhere-ca.pem"
  mv "$RA/ca.key" "$PRIV/rolesanywhere-ca.key"
  rm -f "$RA/ca.pem" "$RA/ca.srl" "$RA/ext" "$RA/station.csr"
  log "moved the Roles Anywhere CA key to $ETC/private (root only)"
fi
if [ -s "$RA/cert.pem" ] && [ -s "$RA/key.pem" ] && [ ! -e "$RA/current" ]; then
  ts="$(date -u -d "$(openssl x509 -in "$RA/cert.pem" -noout -startdate | sed 's/^notBefore=//')" +%Y%m%dT%H%M%SZ)"
  install -d -m 0700 "$RA/certs" "$RA/certs/$ts"
  mv "$RA/cert.pem" "$RA/key.pem" "$RA/certs/$ts/"
  ln -s "certs/$ts" "$RA/current"
  log "moved the Roles Anywhere client certificate to $STATE/rolesanywhere/current"
fi

# Station CA: Pis pin it from their image; it signs the enrollment broker's certificate.
if [ ! -s "$PRIV/station-ca.key" ]; then
  [ ! -s "$ROOT$ETC/station-ca.pem" ] || die "the station CA key is missing but $ETC/station-ca.pem exists. Restore $ETC/private from backup: a new CA would not match the images in use (docs/DEVICE-MANAGEMENT.md, 'Backup and recovery')"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 3650 \
    -subj "/CN=IoT fleet station CA" -keyout "$PRIV/station-ca.key" -out "$ROOT$ETC/station-ca.pem" 2>/dev/null
  log "created station CA"
fi
chmod 0600 "$PRIV/station-ca.key"; chmod 0644 "$ROOT$ETC/station-ca.pem"; own root:root "$PRIV/station-ca.key"

# ---- device access key (iot-admin on every Pi trusts only this key)
[ -s "$ROOT$STATE/ssh/id_ed25519" ] || ssh-keygen -q -t ed25519 -N '' -C "iot-fleet@station" -f "$ROOT$STATE/ssh/id_ed25519"

# ---- broker login for iot-enrolld (hash only in the password file)
if [ ! -s "$ROOT$STATE/mqtt/enrolld.secret" ]; then
  python3 -c 'import secrets;print(secrets.token_urlsafe(32))' > "$ROOT$STATE/mqtt/enrolld.secret"
  chmod 600 "$ROOT$STATE/mqtt/enrolld.secret"
fi
pw="$ROOT$ETC/mqtt/passwd"; touch "$pw"
if ! grep -q '^iot-enrolld:' "$pw"; then
  echo "iot-enrolld:$(python3 -I "$SRC/lib/enrollsvc.py" mosquitto-hash < "$ROOT$STATE/mqtt/enrolld.secret")" >> "$pw"
fi
chmod 0640 "$pw"; own "$SVC:mosquitto" "$pw"

# ---- Roles Anywhere CA (CRED_MODE=rolesanywhere): AWS trusts it as the trust anchor.
if [ "$MODE" = rolesanywhere ]; then
  install -d -m 0700 "$RA"
  if [ ! -s "$PRIV/rolesanywhere-ca.key" ]; then
    [ ! -s "$ROOT$ETC/rolesanywhere-ca.pem" ] || die "the Roles Anywhere CA key is missing but $ETC/rolesanywhere-ca.pem exists. Restore $ETC/private from backup: AWS trusts the existing CA (docs/DEVICE-MANAGEMENT.md, 'Backup and recovery')"
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 3650 \
      -subj "/CN=IoT fleet station Roles Anywhere CA" -addext "basicConstraints=critical,CA:TRUE" \
      -addext "keyUsage=critical,keyCertSign,cRLSign" -keyout "$PRIV/rolesanywhere-ca.key" -out "$ROOT$ETC/rolesanywhere-ca.pem" 2>/dev/null
    log "created Roles Anywhere CA"
  fi
  chmod 0600 "$PRIV/rolesanywhere-ca.key"; chmod 0644 "$ROOT$ETC/rolesanywhere-ca.pem"; own root:root "$PRIV/rolesanywhere-ca.key"
  log "Roles Anywhere CA for the trust anchor: $ETC/rolesanywhere-ca.pem (give it to the AWS admin for step 8)"
  log "Roles Anywhere CA fingerprint: $(openssl x509 -in "$ROOT$ETC/rolesanywhere-ca.pem" -noout -fingerprint -sha256 | sed 's/.*=//') (step 8 must report the same)"
fi
own -R "$SVC:$SVC" "$ROOT$STATE"

# ---- rendered configuration
render() { slib render "$1" --env "$ROOT$ETC/station.env" > "$2.tmp" && chmod "$3" "$2.tmp" && mv -f "$2.tmp" "$2"; }
if [ "$nopw" = 1 ] && ! grep -q '^SUDO_NOPASSWD=' "$ROOT$ETC/station.env"; then echo "SUDO_NOPASSWD=1" >> "$ROOT$ETC/station.env"; fi
install -d -m 0755 "$ROOT/etc/mosquitto/conf.d" "$ROOT/etc/nginx/streams-enabled" "$ROOT/etc/dnsmasq.d" \
  "$ROOT/etc/chrony/conf.d" "$ROOT/etc/apt-cacher-ng" "$ROOT/etc/sudoers.d" "$ROOT/etc/systemd/system" "$ROOT/usr/local/bin"

# ---- public identity for Pi images. The station builds no images: the
# administrator's workstation fetches these (public, read-only) files with
# workstation/image.sh bundle. Re-published on every run, so a changed key,
# CA or address shows up here after install.sh.
PUB="$ROOT$ETC/public"
no_link "$PUB"; install -d -m 0755 "$PUB"
install -m 0644 "$ROOT$ETC/station-ca.pem" "$PUB/station-ca.pem"
install -m 0644 "$ROOT$STATE/ssh/id_ed25519.pub" "$PUB/station-key.pub"
render edge-station-conf "$PUB/station.conf" 0644
(cd "$SRC/services/base/components/com.ne2z.platform.HostUpdate" && sha256sum host-prep.sh) > "$PUB/host-prep.sha256.tmp" && chmod 0644 "$PUB/host-prep.sha256.tmp" \
  && mv -f "$PUB/host-prep.sha256.tmp" "$PUB/host-prep.sha256"
own -R root:root "$PUB"

render mosquitto     "$ROOT/etc/mosquitto/conf.d/iot-fleet.conf" 0644
render mosquitto-acl "$ROOT$ETC/mqtt/acl" 0644
render nginx         "$ROOT/etc/nginx/streams-enabled/iot-fleet.conf" 0644
render dnsmasq       "$ROOT/etc/dnsmasq.d/iot-fleet.conf" 0644
render chrony        "$ROOT/etc/chrony/conf.d/iot-fleet.conf" 0644
render apt-cacher-ng "$ROOT/etc/apt-cacher-ng/zz-iot-fleet.conf" 0644
render enrolld-unit  "$ROOT/etc/systemd/system/iot-enrolld.service" 0644
render renew-unit    "$ROOT/etc/systemd/system/iot-fleet-renew-certs.service" 0644
render renew-timer   "$ROOT/etc/systemd/system/iot-fleet-renew-certs.timer" 0644
if [ "$RA_PENDING" = 1 ]; then
  warn "Roles Anywhere ARNs (RA_*) not set yet: AWS access is not configured. This is expected on the first run. Next (docs/FIRST-TIME-SETUP.md, step S6): on the workstation, copy /etc/iot-fleet/rolesanywhere-ca.pem and run workstation/8_create_station-role.sh rolesanywhere ca.pem; add the printed RA_* lines to station.env here; run install.sh again."
else
  slib check-env "$envfile" >/dev/null   # full validation, RA_* now required
  render aws-config  "$ROOT$STATE/.aws/config" 0600
fi
render sudoers       "$ROOT/etc/sudoers.d/iot-fleet.tmp" 0440
if [ "$SKIP_SYSTEM" != 1 ]; then visudo -cqf /etc/sudoers.d/iot-fleet.tmp || die "sudoers rule failed validation"; fi
mv -f "$ROOT/etc/sudoers.d/iot-fleet.tmp" "$ROOT/etc/sudoers.d/iot-fleet"
[ "$RA_PENDING" = 1 ] || own "$SVC:$SVC" "$ROOT$STATE/.aws/config"
slib check-creds "$ROOT$STATE" >/dev/null

# ---- certificates: issue what is missing, renew what is due (the timer does this daily)
"$SRC/renew-certs.sh" renew || {
  [ -s "$ROOT$ETC/mqtt/server.crt" ] || die "could not issue the enrollment broker certificate"
  [ "$MODE" != rolesanywhere ] || [ -s "$RA/current/cert.pem" ] || die "could not issue the Roles Anywhere client certificate"
  warn "certificate renewal did not complete; the current certificates are kept. Check: iotctl station certs"
}
own -R "$SVC:$SVC" "$ROOT$STATE"
nginx_conf="$ROOT/etc/nginx/nginx.conf"
if [ -f "$nginx_conf" ] && ! grep -q 'streams-enabled' "$nginx_conf"; then
  printf '\n# iot-fleet: TLS pass-through and apt cache for the edge devices\ninclude /etc/nginx/streams-enabled/*.conf;\n' >> "$nginx_conf"
fi
cat > "$ROOT/usr/local/bin/iotctl" <<EOF
#!/bin/sh
# IoT fleet administration. Runs as the iot-fleet service account; every
# command is logged with your account name. Requires membership in $GROUP.
exec sudo -u $SVC $FLEET/iotctl "\$@"
EOF
chmod 0755 "$ROOT/usr/local/bin/iotctl"

# ---- services
sysrun systemctl daemon-reload
sysrun systemctl enable --now mosquitto.service dnsmasq.service chrony.service apt-cacher-ng.service iot-enrolld.service
sysrun systemctl restart apt-cacher-ng.service
sysrun systemctl enable --now iot-fleet-renew-certs.timer
sysrun nginx -t
sysrun systemctl enable --now nginx.service
sysrun systemctl reload nginx.service
# mosquitto must be restarted, not reloaded: a reload (SIGHUP) does not open new listeners,
# so a broker that was already running (installed earlier) would never serve 8884/1884.
sysrun systemctl restart mosquitto.service
sysrun systemctl restart iot-enrolld.service
log "Station installed. Add administrators with: usermod -aG $GROUP <user>"
