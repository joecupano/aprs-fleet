#!/bin/bash
# HostUpdate (com.ne2z.platform.HostUpdate), run by Greengrass as root:
#   apply-host-update.sh <artifacts dir> <nucleus zip> <snapshot> <release>
#
#   1. host baseline   host-prep.sh apply (it installs itself as edge-host-prep)
#   2. packages        upgrade to exactly the Ubuntu snapshot <snapshot>
#                      (https://snapshot.ubuntu.com/ubuntu/<snapshot>, signed by
#                      Ubuntu, reached through the station's TLS pass-through):
#                      every device of a release converges to the same versions
#                      the canary was verified with
#   3. nucleus lite    if the zip pins another version than the installed one,
#                      stage it; iot-staged-upgrade installs it at the next boot
#                      (nucleus lite cannot replace itself during a deployment)
#
# Writes /var/lib/iot-fleet-device/host-update.state (read by the jobs agent's
# check). Never reboots. Skips the work when this release, snapshot and
# baseline were already applied (Greengrass runs it again at every start).
set -euo pipefail
umask 022
A="${1:-}"; Z="${2:-}"; SNAP="${3:-}"; REL="${4:-}"
STATE="${FLEET_DEVICE_STATE:-/var/lib/iot-fleet-device}"
SKIP_SYSTEM="${FLEET_SKIP_SYSTEM:-0}"           # tests: log system commands instead
REBOOT_FLAG="${FLEET_REBOOT_FLAG:-/var/run/reboot-required}"
ST="$STATE/host-update.state"
STAGED=none

log() { echo "==> $*" >&2; }
kv() { [ -f "$1" ] || return 0; sed -n "s/^$2=\(.*\)\$/\1/p" "$1" | tail -1; }
sysrun() { if [ "$SKIP_SYSTEM" = 1 ]; then echo "$*" >> "${FLEET_SYSRUN_LOG:-/dev/null}"; else "$@"; fi; }
record() {   # record <result> [detail]
  install -d -m 0700 "$STATE"
  local reboot=no prev_nucleus
  { [ -e "$REBOOT_FLAG" ] || [ "$STAGED" != none ]; } && reboot=yes
  prev_nucleus="$(kv "$ST" NUCLEUS_RESULT)"
  { echo "RELEASE=$REL"; echo "SNAPSHOT=$SNAP"; echo "RESULT=$1"
    printf 'DETAIL=%s\n' "$(printf '%s' "${2:-}" | tr -c '[:alnum:] ._:/=+-' ' ' | cut -c1-200)"
    echo "HOST_PREP_SHA256=$(sha256sum "$A/host-prep.sh" 2>/dev/null | cut -c1-64)"
    echo "NUCLEUS_STAGED=$STAGED"; echo "NUCLEUS_RESULT=${prev_nucleus:-none}"
    echo "REBOOT_REQUIRED=$reboot"; echo "UPDATED_AT=$(date -u +%FT%TZ)"
  } > "$ST.tmp"
  mv -f "$ST.tmp" "$ST"
}
die() { echo "ERROR: $*" >&2; record failed "$*"; exit 1; }

[[ "$SNAP" =~ ^[0-9]{8}T[0-9]{6}Z$ ]] || die "invalid or missing Snapshot '$SNAP' (set CONFIG_SNAPSHOT in the Base release)"
[[ "$REL" =~ ^[a-z0-9][a-z0-9._-]{0,31}$ ]] || die "invalid or missing Release '$REL'"
[ -f "$A/host-prep.sh" ] && [ -f "$Z" ] || die "artifacts missing in $A"

hp_sha="$(sha256sum "$A/host-prep.sh" | cut -c1-64)"
if [ "$(kv "$ST" RESULT)" = ok ] && [ "$(kv "$ST" RELEASE)" = "$REL" ] && [ "$(kv "$ST" SNAPSHOT)" = "$SNAP" ] \
   && [ "$(kv "$ST" HOST_PREP_SHA256)" = "$hp_sha" ]; then
  log "release $REL (snapshot $SNAP) already applied"; exit 0
fi

# ---- the nucleus zip: exactly artifacts.lock, AmazonRootCA1.pem and the pinned .deb
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
python3 -I - "$Z" "$TMP" <<'PY' || die "nucleus zip rejected"
import re, sys, zipfile
z = zipfile.ZipFile(sys.argv[1])
names = z.namelist()
ok = re.compile(r"^(artifacts\.lock|AmazonRootCA1\.pem|[A-Za-z0-9._+-]+\.deb)$")
bad = [n for n in names if not ok.match(n)]
if bad or not {"artifacts.lock", "AmazonRootCA1.pem"} <= set(names) or sum(n.endswith(".deb") for n in names) != 1:
    sys.exit(f"unexpected contents {names}")
z.extractall(sys.argv[2])
PY
L="$TMP/artifacts.lock"
deb="$(kv "$L" GREENGRASS_LITE_DEB)"; want="$(kv "$L" GREENGRASS_LITE_VERSION)"; pkg="$(kv "$L" GREENGRASS_LITE_PACKAGE)"
[[ "$deb" =~ ^[A-Za-z0-9._+-]+\.deb$ && "$want" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$pkg" =~ ^[a-z0-9][a-z0-9+.-]+$ ]] || die "nucleus artifacts.lock is not pinned"
[ "$(sha256sum "$TMP/$deb" | cut -c1-64)" = "$(kv "$L" GREENGRASS_LITE_SHA256)" ] || die "sha256 mismatch for $deb"
case "$(kv "$L" GREENGRASS_LITE_ARCH):$(uname -m)" in arm64:aarch64|amd64:x86_64) ;; *) [ "$SKIP_SYSTEM" = 1 ] || die "nucleus package is not for $(uname -m)" ;; esac

export DEBIAN_FRONTEND=noninteractive
# ---- 1. host baseline
log "host baseline $(sed -n 's/^HOST_PREP_VERSION=//p' "$A/host-prep.sh") (${hp_sha:0:12})"
sysrun bash "$A/host-prep.sh" apply >&2 || die "host-prep.sh apply failed"

# ---- 2. packages from the Ubuntu snapshot (its own source list and indexes;
# the device's normal sources are untouched)
SRC="$TMP/snapshot.list"
printf 'deb https://snapshot.ubuntu.com/ubuntu/%s noble noble-updates noble-security main restricted universe multiverse\n' "$SNAP" > "$SRC"
APT=(-o "Dir::Etc::SourceList=$SRC" -o "Dir::Etc::SourceParts=/nonexistent" -o "Dir::State::Lists=$STATE/apt-snapshot-lists"
     -o "Acquire::https::Proxy=DIRECT" -o "Acquire::Check-Valid-Until=false")
install -d -m 0755 "$STATE/apt-snapshot-lists/partial"
log "packages: Ubuntu snapshot $SNAP"
sysrun apt-get "${APT[@]}" -q update >&2 || die "apt-get update from snapshot $SNAP failed"
sysrun apt-get "${APT[@]}" -y -q -o Dpkg::Options::=--force-confold -o Dpkg::Options::=--force-confdef \
  upgrade --with-new-pkgs >&2 || die "upgrade to snapshot $SNAP failed"

# ---- 3. nucleus lite: stage a different version for the next boot
have="${FLEET_FAKE_NUCLEUS_VERSION:-}"
[ "$SKIP_SYSTEM" = 1 ] || have="$(dpkg-query -W -f='${Version}' "$pkg" 2>/dev/null || true)"
S="$STATE/nucleus/staged"
if [ "$have" = "$want" ]; then
  rm -rf "$S"
elif [ "$(kv "$ST" NUCLEUS_RESULT)" = "rolled-back $want" ]; then
  log "nucleus lite $want was rolled back on this device before; not staging it again"
else
  rm -rf "$S"; install -d -m 0700 "$S"
  cp "$L" "$TMP/$deb" "$TMP/AmazonRootCA1.pem" "$S/"
  STAGED="$want"
  log "nucleus lite $want staged (installed: ${have:-none}); it is installed at the next reboot"
fi
record ok
log "release $REL applied (snapshot $SNAP)$( [ "$(kv "$ST" REBOOT_REQUIRED)" = yes ] && echo '; reboot required: iotctl device reboot')"
