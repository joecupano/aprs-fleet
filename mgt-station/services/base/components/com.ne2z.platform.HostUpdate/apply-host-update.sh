#!/bin/bash
# HostUpdate (com.ne2z.platform.HostUpdate), run by Greengrass as root:
#   apply-host-update.sh <artifacts dir> <nucleus zip> <changes zip> <release>
#
#   1. packages        the change set built on the workstation
#                      (workstation/hostupdate.sh build): the .debs to add or
#                      upgrade and the packages to remove, pushed in this
#                      component. Installed with apt from these local files
#                      only: the device has no network package source and
#                      never starts an update itself. Applied only if the
#                      device's package state is one the change set was built
#                      from, and only if apt's simulation reaches exactly the
#                      change set's resulting state; nothing changes otherwise.
#   2. host baseline   host-prep.sh apply (it installs itself as edge-host-prep)
#   3. nucleus lite    if the nucleus zip pins another version than the
#                      installed one, stage it; iot-staged-upgrade installs it at
#                      the next boot (nucleus lite cannot replace itself during
#                      a deployment)
#
# Writes /var/lib/iot-fleet-device/host-update.state (read by the jobs agent's
# check). Never reboots. Skips the work when this release, change set and
# baseline were already applied (Greengrass runs it again at every start).
set -euo pipefail
umask 022
A="${1:-}"; Z="${2:-}"; C="${3:-}"; REL="${4:-}"
STATE="${FLEET_DEVICE_STATE:-/var/lib/iot-fleet-device}"
SKIP_SYSTEM="${FLEET_SKIP_SYSTEM:-0}"           # tests: log system commands instead
REBOOT_FLAG="${FLEET_REBOOT_FLAG:-/var/run/reboot-required}"
ADMINDIR="${FLEET_DPKG_ADMINDIR:-/var/lib/dpkg}" # tests: a synthetic dpkg database
ST="$STATE/host-update.state"
STAGED=none PKG_NOW="" PKG_TO=""

log() { echo "==> $*" >&2; }
kv() { [ -f "$1" ] || return 0; sed -n "s/^$2=\(.*\)\$/\1/p" "$1" | tail -1; }
sysrun() { if [ "$SKIP_SYSTEM" = 1 ]; then echo "$*" >> "${FLEET_SYSRUN_LOG:-/dev/null}"; else "$@"; fi; }
record() {   # record <result> [detail]
  install -d -m 0700 "$STATE"
  local reboot=no prev_nucleus
  { [ -e "$REBOOT_FLAG" ] || [ "$STAGED" != none ]; } && reboot=yes
  prev_nucleus="$(kv "$ST" NUCLEUS_RESULT)"
  { echo "RELEASE=$REL"; echo "RESULT=$1"
    printf 'DETAIL=%s\n' "$(printf '%s' "${2:-}" | tr -c '[:alnum:] ._:/=+-' ' ' | cut -c1-200)"
    echo "HOST_PREP_SHA256=$(sha256sum "$A/host-prep.sh" 2>/dev/null | cut -c1-64)"
    echo "CHANGES_SHA256=$(sha256sum "$C" 2>/dev/null | cut -c1-64)"
    echo "PACKAGES_SHA256=${PKG_NOW:-unknown}"; echo "PACKAGES_TO=${PKG_TO:-none}"
    echo "NUCLEUS_STAGED=$STAGED"; echo "NUCLEUS_RESULT=${prev_nucleus:-none}"
    echo "REBOOT_REQUIRED=$reboot"; echo "UPDATED_AT=$(date -u +%FT%TZ)"
  } > "$ST.tmp"
  mv -f "$ST.tmp" "$ST"
}
die() { echo "ERROR: $*" >&2; record failed "$*"; exit 1; }

[[ "$REL" =~ ^[a-z0-9][a-z0-9._-]{0,31}$ ]] || die "invalid or missing Release '$REL'"
[ -f "$A/host-prep.sh" ] && [ -f "$Z" ] && [ -f "$C" ] || die "artifacts missing in $A"

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
# ---- the nucleus zip: exactly artifacts.lock, AmazonRootCA1.pem and the pinned .deb
install -d "$TMP/nucleus" "$TMP/changes"
python3 -I - "$Z" "$TMP/nucleus" <<'PY' || die "nucleus zip rejected"
import re, sys, zipfile
z = zipfile.ZipFile(sys.argv[1])
names = z.namelist()
ok = re.compile(r"^(artifacts\.lock|AmazonRootCA1\.pem|[A-Za-z0-9._+-]+\.deb)$")
bad = [n for n in names if not ok.match(n)]
if bad or not {"artifacts.lock", "AmazonRootCA1.pem"} <= set(names) or sum(n.endswith(".deb") for n in names) != 1:
    sys.exit(f"unexpected contents {names}")
z.extractall(sys.argv[2])
PY
L="$TMP/nucleus/artifacts.lock"
deb="$(kv "$L" GREENGRASS_LITE_DEB)"; want="$(kv "$L" GREENGRASS_LITE_VERSION)"; pkg="$(kv "$L" GREENGRASS_LITE_PACKAGE)"
[[ "$deb" =~ ^[A-Za-z0-9._+-]+\.deb$ && "$want" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$pkg" =~ ^[a-z0-9][a-z0-9+.-]+$ ]] || die "nucleus artifacts.lock is not pinned"
[ "$(sha256sum "$TMP/nucleus/$deb" | cut -c1-64)" = "$(kv "$L" GREENGRASS_LITE_SHA256)" ] || die "sha256 mismatch for $deb"
case "$(kv "$L" GREENGRASS_LITE_ARCH):$(uname -m)" in arm64:aarch64|amd64:x86_64) ;; *) [ "$SKIP_SYSTEM" = 1 ] || die "nucleus package is not for $(uname -m)" ;; esac

# ---- the change set: changes.lock, to.list and exactly the .debs it lists (sha256 each)
python3 -I - "$C" "$TMP/changes" <<'PY' || die "change set rejected"
import hashlib, re, sys, zipfile
z = zipfile.ZipFile(sys.argv[1])
names = set(z.namelist())
lock = z.read("changes.lock").decode() if "changes.lock" in names else sys.exit("no changes.lock")
debs = {}
for line in lock.splitlines():
    if line.startswith("DEB="):
        f, sha, pv = line[4:].split(" ")
        if not re.match(r"^[A-Za-z0-9._+~-]+\.deb$", f) or not re.match(r"^[0-9a-f]{64}$", sha) or "=" not in pv:
            sys.exit(f"bad DEB line {line!r}")
        debs[f] = sha
if names != {"changes.lock", "to.list"} | set(debs):
    sys.exit(f"unexpected contents: {sorted(names ^ ({'changes.lock', 'to.list'} | set(debs)))}")
for f, sha in debs.items():
    if hashlib.sha256(z.read(f)).hexdigest() != sha:
        sys.exit(f"sha256 mismatch for {f}")
z.extractall(sys.argv[2])
PY
CL="$TMP/changes/changes.lock"
PKG_TO="$(kv "$CL" TO)"; FROM="$(kv "$CL" FROM)"; REMOVE="$(kv "$CL" REMOVE)"
[[ "$PKG_TO" =~ ^[0-9a-f]{64}$ ]] || die "changes.lock has no valid TO"
[ "$(LC_ALL=C sort -u "$TMP/changes/to.list" | sha256sum | cut -c1-64)" = "$PKG_TO" ] || die "to.list does not match TO in changes.lock"
case "$(kv "$CL" ARCH):$(uname -m)" in arm64:aarch64|amd64:x86_64) ;; *) [ "$SKIP_SYSTEM" = 1 ] || die "change set is not for $(uname -m)" ;; esac

state() { bash "$A/host-prep.sh" package-state --admindir "$ADMINDIR" --lock "$L" "$@"; }
PKG_NOW="$(state --sha)" || die "cannot read the package state"
hp_sha="$(sha256sum "$A/host-prep.sh" | cut -c1-64)"
if [ "$(kv "$ST" RESULT)" = ok ] && [ "$(kv "$ST" RELEASE)" = "$REL" ] && [ "$PKG_NOW" = "$PKG_TO" ] \
   && [ "$(kv "$ST" HOST_PREP_SHA256)" = "$hp_sha" ] && [ "$(kv "$ST" CHANGES_SHA256)" = "$(sha256sum "$C" | cut -c1-64)" ]; then
  log "release $REL already applied"; exit 0
fi

export DEBIAN_FRONTEND=noninteractive
# ---- 1. packages: only the change set's local files, never a network source
APT=(-o "Dir::Etc::SourceList=/dev/null" -o "Dir::Etc::SourceParts=/nonexistent" -o "Dir::State::status=$ADMINDIR/status"
     -o "APT::Get::List-Cleanup=false" --no-download)
if [ "$PKG_NOW" = "$PKG_TO" ]; then
  log "packages: already at the change set's state (${PKG_TO:0:12})"
else
  grep -qw -- "$PKG_NOW" <<<"$FROM" \
    || die "package state ${PKG_NOW:0:12} is not one this change set was built from (${FROM:0:80}); build one that covers it: workstation/hostupdate.sh"
  state > "$TMP/now.list"
  need=(); rm_=()
  while read -r f _ pv; do
    grep -qxF -- "$pv" "$TMP/changes/to.list" && ! grep -qxF -- "$pv" "$TMP/now.list" && need+=("$TMP/changes/$f")
  done < <(sed -n 's/^DEB=//p' "$CL")
  for p in $REMOVE; do grep -q -- "^$p=" "$TMP/now.list" && rm_+=("$p-"); done
  # simulate first: the result must be exactly the change set's state
  apt-get "${APT[@]}" -s install "${need[@]}" "${rm_[@]}" > "$TMP/sim" 2>&1 || die "apt simulation failed: $(tail -3 "$TMP/sim")"
  python3 -I - "$TMP/now.list" "$TMP/sim" "$TMP/predicted" <<'PY' || die "apt simulation refused"
import re, sys
cur = dict(l.split("=", 1) for l in open(sys.argv[1]).read().split() if "=" in l)
for line in open(sys.argv[2]):
    m = re.match(r"^Inst (\S+?)(?::\S+)? (?:\[[^\]]*\] )?\((\S+)", line)
    if m: cur[m.group(1)] = m.group(2); continue
    m = re.match(r"^(?:Remv|Purg) (\S+?)(?::\S+)?(?: |$)", line)
    if m: cur.pop(m.group(1), None)
open(sys.argv[3], "w").write("".join(f"{k}={v}\n" for k, v in sorted(cur.items())))
PY
  diff <(LC_ALL=C sort -u "$TMP/predicted") <(LC_ALL=C sort -u "$TMP/changes/to.list") > "$TMP/diff" \
    || die "apt would not reach the change set's state; nothing changed: $(grep '^[<>]' "$TMP/diff" | head -5 | tr '\n' ' ')"
  log "packages: ${#need[@]} to add or upgrade, ${#rm_[@]} to remove"
  # --allow-downgrades: a change set may pin an older version (undoing a bad one);
  # only what the verified change set lists is ever installed
  apt-get "${APT[@]}" -y -q --allow-downgrades -o Dpkg::Options::=--force-confold -o Dpkg::Options::=--force-confdef \
    install "${need[@]}" "${rm_[@]}" >&2 || die "package change failed"
  PKG_NOW="$(state --sha)"
  [ "$PKG_NOW" = "$PKG_TO" ] || die "package state after the change is ${PKG_NOW:0:12}, not ${PKG_TO:0:12}"
fi

# ---- 2. host baseline (after the packages: it installs nothing itself)
log "host baseline $(sed -n 's/^HOST_PREP_VERSION=//p' "$A/host-prep.sh") (${hp_sha:0:12})"
sysrun bash "$A/host-prep.sh" apply >&2 || die "host-prep.sh apply failed"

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
  cp "$L" "$TMP/nucleus/$deb" "$TMP/nucleus/AmazonRootCA1.pem" "$S/"
  STAGED="$want"
  log "nucleus lite $want staged (installed: ${have:-none}); it is installed at the next reboot"
fi
record ok
log "release $REL applied (packages ${PKG_TO:0:12})$( [ "$(kv "$ST" REBOOT_REQUIRED)" = yes ] && echo '; reboot required: iotctl device reboot')"
