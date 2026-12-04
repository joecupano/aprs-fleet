#!/usr/bin/env bash
# Issue and renew the management station's own certificates. Both CAs and their
# keys live on this station, root-only, so renewal needs no AWS change and no
# administrator: AWS (Roles Anywhere) and the Pis (enrollment) trust the CAs,
# not the individual certificates.
#
#   renew-certs.sh status            any user; lists each certificate and its expiry
#   renew-certs.sh warn              prints a warning only for certificates due soon
#   renew-certs.sh renew [--force]   root; renews what is missing or due
#
# Run by: install.sh (every install), the daily systemd timer
# iot-fleet-renew-certs.timer (as root), and `iotctl station renew-certs`
# (through one exact sudo rule).
#
# Certificates
#   enrollment broker   /etc/iot-fleet/mqtt/server.{crt,key}, signed by the station CA,
#                       825 days. Renewed when missing, due, or the station address
#                       changed; mosquitto is then restarted (if running).
#   Roles Anywhere      /var/lib/iot-fleet/rolesanywhere/current/{cert,key}.pem, signed
#   client              by the Roles Anywhere CA, 365 days (CRED_MODE=rolesanywhere).
#                       A new key every time. The new pair is tried against AWS
#                       (sts get-caller-identity as iot-manager) before `current` is
#                       switched to it in one step; the previous pair is kept.
# CA keys (root-only): /etc/iot-fleet/private/{station-ca,rolesanywhere-ca}.key
#
#   RENEW_DAYS   renew when fewer days than this remain (default 30)
#   WARN_DAYS    `warn` threshold (default 21: the timer has failed for 9 days)
set -euo pipefail
umask 077
ROOT="${STATION_ROOT:-}"              # tests: fake filesystem root
SKIP_SYSTEM="${APRS_SKIP_SYSTEM:-0}"  # tests: no root, chown, runuser or systemctl
STATE=/var/lib/iot-fleet ETC=/etc/iot-fleet LOGDIR=/var/log/iot-fleet SVC=iot-manager
PRIV="$ROOT$ETC/private" MQ="$ROOT$ETC/mqtt" RA="$ROOT$STATE/rolesanywhere"
RENEW_DAYS="${RENEW_DAYS:-30}" WARN_DAYS="${WARN_DAYS:-21}"
BROKER_DAYS=825 RA_DAYS=365

die()  { echo "renew-certs: ERROR: $*" >&2; exit 1; }
log()  { echo "renew-certs: $*" >&2; }
own()  { [ "$SKIP_SYSTEM" = 1 ] || chown "$@"; }
sysrun() { if [ "$SKIP_SYSTEM" = 1 ]; then echo "$*" >> "${APRS_SYSRUN_LOG:-/dev/null}"; else "$@"; fi; }
as_svc() {
  if [ "$SKIP_SYSTEM" = 1 ]; then "$@"
  else runuser -u "$SVC" -- env -i HOME="$STATE" PATH=/usr/local/bin:/usr/bin:/bin "$@"; fi
}
record() {   # audit trail: same log as iotctl; actor is whoever started this
  local line; line="$(date -u +%Y-%m-%dT%H:%M:%SZ) actor=${SUDO_USER:-root} pid=$$ renew-certs $*"
  printf '%s\n' "$line" >> "$ROOT$LOGDIR/audit.log" 2>/dev/null || true
  [ "$SKIP_SYSTEM" = 1 ] || logger -t iot-fleet-renew-certs -p authpriv.notice -- "$line" 2>/dev/null || true
  log "$*"
}
envval() { sed -n "s/^\(export \)\{0,1\}$1=\(.*\)$/\2/p" "$ROOT$ETC/station.env" 2>/dev/null | tail -1 | tr -d '"'"'"; }
due()  { [ -s "$1" ] && openssl x509 -in "$1" -noout -checkend $(( $2 * 86400 )) >/dev/null 2>&1 && return 1; return 0; }
enddate() { openssl x509 -in "$1" -noout -enddate 2>/dev/null | sed 's/^notAfter=//'; }
days_left() { local e; e="$(enddate "$1")"; [ -n "$e" ] || return 1; echo $(( ( $(date -d "$e" +%s) - $(date +%s) ) / 86400 )); }
no_link() { local p; for p in "$@"; do [ ! -L "$p" ] || die "$p is a symbolic link; refusing to continue"; done; }

broker_san() {
  local host pi san; host="$(envval STATION_HOST)"; pi="$(envval STATION_PI_IP)"
  [ -n "$host" ] || die "STATION_HOST missing from $ETC/station.env"
  san="DNS:$host"; [[ "$host" =~ ^[0-9.]+$|: ]] && san="IP:$host"
  [[ -n "$pi" && "$pi" != "$host" ]] && san="$san,IP:$pi"
  echo "$san"
}

# ------------------------------------------------------------------ broker
renew_broker() {
  local force="$1" san host t why=""
  [ -s "$PRIV/station-ca.key" ] || die "station CA key missing ($ETC/private/station-ca.key); run station/install.sh"
  no_link "$MQ" "$MQ/server.key" "$MQ/server.crt"
  san="$(broker_san)"; host="$(envval STATION_HOST)"
  if   [ "$force" = 1 ]; then why=forced
  elif [ ! -s "$MQ/server.key" ] || [ ! -s "$MQ/server.crt" ]; then why=missing
  elif [ "$(cat "$MQ/server.san" 2>/dev/null)" != "$san" ]; then why="address changed"
  elif due "$MQ/server.crt" "$RENEW_DAYS"; then why="expires $(enddate "$MQ/server.crt")"
  else return 0; fi
  t="$(mktemp -d "$MQ/.renew.XXXXXX")"
  openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=$host" \
    -keyout "$t/server.key" -out "$t/server.csr" 2>/dev/null
  printf 'subjectAltName=%s\nextendedKeyUsage=serverAuth\nbasicConstraints=CA:FALSE\n' "$san" > "$t/ext"
  openssl x509 -req -in "$t/server.csr" -CA "$ROOT$ETC/station-ca.pem" -CAkey "$PRIV/station-ca.key" \
    -set_serial "0x$(openssl rand -hex 16)" -days "$BROKER_DAYS" -extfile "$t/ext" -out "$t/server.crt" 2>/dev/null
  openssl verify -CAfile "$ROOT$ETC/station-ca.pem" "$t/server.crt" >/dev/null || { rm -rf "$t"; die "new broker certificate does not verify"; }
  echo "$san" > "$t/server.san"
  chmod 0640 "$t/server.key"; chmod 0644 "$t/server.crt" "$t/server.san"; own root:mosquitto "$t/server.key"
  mv -f "$t/server.key" "$MQ/server.key"; mv -f "$t/server.crt" "$MQ/server.crt"; mv -f "$t/server.san" "$MQ/server.san"
  rm -rf "$t"
  record "renewed broker certificate ($why); valid until $(enddate "$MQ/server.crt")"
  sysrun systemctl try-restart mosquitto.service
}

# ------------------------------------------------------------------ Roles Anywhere
ra_try() {   # ra_try <dir>: can iot-manager get AWS credentials with the pair in <dir>?
  local d="$1" cfg="$ROOT$STATE/.aws/config"
  [ -s "$cfg" ] || return 0                  # AWS not configured yet (RA_* pending)
  sed "s#$STATE/rolesanywhere/current/#$STATE/rolesanywhere/certs/$(basename "$d")/#g" "$cfg" > "$d/aws-config"
  own "$SVC:$SVC" "$d/aws-config"
  as_svc env AWS_CONFIG_FILE="$d/aws-config" AWS_SHARED_CREDENTIALS_FILE=/dev/null AWS_PROFILE=iot-fleet \
    aws sts get-caller-identity --query Arn --output text >/dev/null 2>&1
}

renew_ra() {
  local force="$1" why="" cur prev ts t d
  [ "$(envval CRED_MODE)" = rolesanywhere ] || return 0
  [ -s "$PRIV/rolesanywhere-ca.key" ] || die "Roles Anywhere CA key missing ($ETC/private/rolesanywhere-ca.key); run station/install.sh"
  no_link "$RA" "$RA/certs"
  install -d -m 0700 "$RA/certs"; own "$SVC:$SVC" "$RA" "$RA/certs"
  cur="$RA/current/cert.pem"
  if   [ "$force" = 1 ]; then why=forced
  elif [ ! -s "$cur" ]; then why=missing
  elif due "$cur" "$RENEW_DAYS"; then why="expires $(enddate "$cur")"
  else return 0; fi
  ts="$(date -u +%Y%m%dT%H%M%SZ)"
  t="$(mktemp -d "$RA/certs/.new.XXXXXX")"
  openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=$(envval STATION_HOST)" \
    -keyout "$t/key.pem" -out "$t/station.csr" 2>/dev/null
  printf 'basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=clientAuth\n' > "$t/ext"
  openssl x509 -req -in "$t/station.csr" -CA "$ROOT$ETC/rolesanywhere-ca.pem" -CAkey "$PRIV/rolesanywhere-ca.key" \
    -set_serial "0x$(openssl rand -hex 16)" -days "$RA_DAYS" -extfile "$t/ext" -out "$t/cert.pem" 2>/dev/null
  rm -f "$t/station.csr" "$t/ext"
  openssl verify -CAfile "$ROOT$ETC/rolesanywhere-ca.pem" "$t/cert.pem" >/dev/null || { rm -rf "$t"; die "new Roles Anywhere certificate does not verify"; }
  chmod 0600 "$t/key.pem"; chmod 0644 "$t/cert.pem"; chmod 0700 "$t"
  d="$RA/certs/$ts"; [ ! -e "$d" ] || { rm -rf "$t"; die "$d already exists; try again in a second"; }
  mv -T "$t" "$d"; own -R "$SVC:$SVC" "$d"
  if [ -s "$cur" ] && ! ra_try "$d"; then
    rm -rf "$d"
    record "FAILED to renew Roles Anywhere certificate ($why): AWS refused the new certificate or was unreachable; keeping the current one"
    return 1
  fi
  rm -f "$d/aws-config"
  prev="$(readlink "$RA/current" 2>/dev/null || true)"
  ln -sfn "certs/$ts" "$RA/current.new"; own -h "$SVC:$SVC" "$RA/current.new"; mv -Tf "$RA/current.new" "$RA/current"
  # keep the new pair and the one before it; remove older ones
  local e
  for e in "$RA/certs"/*; do
    [ -d "$e" ] && [ ! -L "$e" ] || continue
    [[ "$(basename "$e")" =~ ^[0-9]{8}T[0-9]{6}Z$ ]] || continue
    [ "certs/$(basename "$e")" = "certs/$ts" ] || [ "certs/$(basename "$e")" = "$prev" ] || rm -rf "$e"
  done
  record "renewed Roles Anywhere certificate ($why); valid until $(enddate "$RA/current/cert.pem")"
}

# ------------------------------------------------------------------ status
rows() {   # name|path
  echo "station CA|$ROOT$ETC/station-ca.pem"
  echo "enrollment broker|$MQ/server.crt"
  if [ "$(envval CRED_MODE)" = rolesanywhere ]; then
    echo "Roles Anywhere CA|$ROOT$ETC/rolesanywhere-ca.pem"
    echo "Roles Anywhere client|$RA/current/cert.pem"
  fi
}
status() {
  local name p n st
  printf '%-22s %-26s %6s  %s\n' CERTIFICATE "EXPIRES (UTC)" DAYS STATE
  while IFS='|' read -r name p; do
    if [ ! -r "$p" ]; then printf '%-22s %-26s %6s  %s\n' "$name" - - "missing or unreadable"; continue; fi
    n="$(days_left "$p")" || { printf '%-22s %-26s %6s  %s\n' "$name" - - "not a certificate"; continue; }
    if   [ "$n" -lt 0 ]; then st=EXPIRED
    elif [ "$n" -lt "$WARN_DAYS" ]; then st="RENEWAL OVERDUE"
    elif [ "$n" -lt "$RENEW_DAYS" ]; then st="due for renewal"
    else st=ok; fi
    printf '%-22s %-26s %6s  %s\n' "$name" "$(date -u -d "$(enddate "$p")" '+%Y-%m-%d %H:%M')" "$n" "$st"
  done < <(rows)
}
warn() {   # quiet unless something is due; never fails
  local name p n
  while IFS='|' read -r name p; do
    [ -r "$p" ] || continue
    n="$(days_left "$p")" || continue
    if [ "$n" -lt 0 ]; then echo "WARNING: the $name certificate has EXPIRED. Run: iotctl station renew-certs" >&2
    elif [ "$n" -lt "$WARN_DAYS" ]; then echo "WARNING: the $name certificate expires in $n days and automatic renewal has not happened. Run: iotctl station certs" >&2
    fi
  done < <(rows)
  return 0
}

cmd="${1:-}"; shift || true
case "$cmd" in
  status) status ;;
  warn) warn ;;
  renew)
    force=0
    case "${1:-}" in "") ;; --force) force=1 ;; *) die "usage: renew-certs.sh renew [--force]" ;; esac
    [ "$SKIP_SYSTEM" = 1 ] || [ "$(id -u)" = 0 ] || die "renew must run as root (iotctl station renew-certs does this for you)"
    no_link "$ROOT$ETC" "$PRIV"
    [ -s "$ROOT$ETC/station.env" ] || die "$ETC/station.env missing; run station/install.sh"
    rc=0
    renew_broker "$force" || rc=1
    renew_ra "$force" || rc=1
    exit "$rc" ;;
  *) sed -n '2,27s/^# \{0,1\}//p' "$0" >&2; exit 2 ;;
esac
