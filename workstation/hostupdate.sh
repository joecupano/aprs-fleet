#!/usr/bin/env bash
# HostUpdate package change sets, built on the ADMINISTRATOR WORKSTATION. Edge
# devices never fetch packages: every package added, upgraded or removed on a
# running device arrives in a change set inside the HostUpdate component,
# pushed by Greengrass (a Base release), and is installed from those files.
#
#   workstation/hostupdate.sh states list
#   workstation/hostupdate.sh states add <arm64|amd64> <dpkg status file>
#       Record a package state devices can be in: an image's dpkg database
#       (build-image.sh writes build/image/<image>.dpkg-status) is recorded
#       once per image build. Change-set builds record their resulting state.
#   workstation/hostupdate.sh states retire <arm64|amd64> <sha256>
#       Forget a state no device reports any more (iotctl device check
#       shows packages_sha256): change sets stop covering it.
#   workstation/hostupdate.sh plan  --snapshot <YYYYMMDDTHHMMSSZ> [--add PKG]... [--remove PKG]... [--arch A] [--from SHA]...
#   workstation/hostupdate.sh build --snapshot <YYYYMMDDTHHMMSSZ> [--add PKG]... [--remove PKG]... [--from SHA]...
#       (--add NAME=VERSION pins an exact version, also an older one: to undo a
#       bad package, build at a snapshot that still has the good version)
#       For each architecture and each recorded state (or the --from ones):
#       upgrade every package to the Ubuntu snapshot
#       (https://snapshot.ubuntu.com/ubuntu/<snapshot>, signatures checked
#       with Ubuntu's keyring), install the --add packages and remove the
#       --remove ones. Removals are explicit only: if apt would remove anything
#       else, it refuses and names it. Every state of an architecture must
#       reach the same result, which must hold every package host-prep.sh
#       requires and none it purges. plan prints the changes; build downloads
#       the .debs and writes changes-aarch64.zip and changes-x86_64.zip
#       (changes.lock, to.list, the .debs) into the HostUpdate component, and
#       records the resulting states. Then bump the component's
#       ComponentVersion, commit, update the station and release Base.
#
# States: mgt-station/services/base/components/com.ne2z.platform.HostUpdate/
# states/<aarch64|x86_64>/<sha256>.status.xz (dpkg status files; the sha256 is
# host-prep.sh package-state --sha of it). Commit them with the change set.
# Uses a private apt configuration under build/; needs apt, dpkg-deb, xz,
# python3 and ubuntu-keyring. No root.
set -euo pipefail
# shellcheck source=lib/common.sh
source "$(cd "$(dirname "$0")" && pwd)/lib/common.sh"
usage() { sed -n '2,36s/^# \{0,1\}//p' "$0"; exit 2; }
[ ! -e "${FLEET_STATION_ENV_MARKER:-/etc/iot-fleet/station.env}" ] \
  || die "this is a workstation step, not for the management station"

KEYRING="${FLEET_UBUNTU_ARCHIVE_KEYRING:-/usr/share/keyrings/ubuntu-archive-keyring.gpg}"
SNAPSHOT_URL="${FLEET_SNAPSHOT_URL:-https://snapshot.ubuntu.com/ubuntu}"
HU="$FLEET_SERVICES_DIR/base/components/com.ne2z.platform.HostUpdate"
HP="$HU/host-prep.sh"                                        # the baseline the component ships
GGLOCK="$FLEET_STATE_DIR/image/greengrass/artifacts.lock"     # names the nucleus package (left out of states)
WORK="$FLEET_STATE_DIR/build/hostupdate"
SUITE=noble
SHA_RE='^[0-9a-f]{64}$'

garch() { case "$1" in arm64) echo aarch64 ;; amd64) echo x86_64 ;; *) die "architecture must be arm64 or amd64" ;; esac; }
platform_of() { case "$1" in arm64) echo rpi ;; amd64) echo nuc ;; esac; }
sdir() { echo "$HU/states/$(garch "$1")"; }
pstate() { bash "$HP" package-state --admindir "$1" --lock "$GGLOCK" "${@:2}" 2>/dev/null; }
unpack_state() {   # unpack_state <arch> <sha> <dir>: dpkg admindir with the state's status
  local f; f="$(sdir "$1")/$2.status.xz"; [ -f "$f" ] || die "no recorded $1 state $2 (workstation/hostupdate.sh states list)"
  mkdir -p "$3"; xz -dc "$f" > "$3/status"
  [ "$(pstate "$3" --sha)" = "$2" ] || die "state file $f does not hash to its name"
}

# ---------------------------------------------------------------- states
cmd_states() {
  local sub="${1:-list}"; shift || true
  case "$sub" in
    list)
      local a f; for a in arm64 amd64; do
        for f in "$(sdir "$a")"/*.status.xz; do [ -e "$f" ] && printf '%s\t%s\n' "$a" "$(basename "$f" .status.xz)"; done
      done; return 0 ;;
    add)
      local a="${1:-}" src="${2:-}" t sha; garch "$a" >/dev/null; [ -f "$src" ] || usage
      t="$(mktemp -d)"; cp "$src" "$t/status"
      sha="$(pstate "$t" --sha)" || die "$src is not a dpkg status file"
      grep -q '^Architecture: '"$a"'$' "$t/status" || die "$src has no $a packages"
      local n; n="$(pstate "$t" | grep -c . || true)"
      mkdir -p "$(sdir "$a")"; xz -c -6 -T1 "$t/status" > "$(sdir "$a")/$sha.status.xz"; rm -rf "$t"
      log "recorded $a state $sha ($n packages)"
      echo "$sha" ;;
    retire)
      local a="${1:-}" sha="${2:-}"; garch "$a" >/dev/null; [[ "$sha" =~ $SHA_RE ]] || usage
      [ -f "$(sdir "$a")/$sha.status.xz" ] || die "no recorded $a state $sha"
      rm -f "$(sdir "$a")/$sha.status.xz"; log "retired $a state $sha" ;;
    *) usage ;;
  esac
}

# ---------------------------------------------------------------- private apt at the snapshot
aptroot() {   # aptroot <arch>: created and updated once per snapshot
  local a="$1" r="$WORK/apt-$1-$SNAP"
  [ -s "$KEYRING" ] || die "Ubuntu archive keyring $KEYRING missing (sudo apt install ubuntu-keyring)"
  if [ ! -f "$r/.updated" ]; then
    mkdir -p "$r/etc/apt/apt.conf.d" "$r/etc/apt/preferences.d" "$r/var/lib/apt/lists/partial" "$r/var/cache/apt/archives/partial" "$r/var/lib/dpkg"
    : > "$r/var/lib/dpkg/status"
    { local s; for s in "$SUITE" "$SUITE-updates" "$SUITE-security"; do
        echo "deb [arch=$a signed-by=$KEYRING] $SNAPSHOT_URL/$SNAP $s main restricted universe multiverse"; done; } > "$r/etc/apt/sources.list"
    apt_ "$a" "$r/var/lib/dpkg/status" update -qq >/dev/null || die "apt update from snapshot $SNAP failed for $a (network, or a signature that does not verify)"
    touch "$r/.updated"
  fi
}
apt_opts() {   # apt_opts <arch> <dpkg status file>
  local r="$WORK/apt-$1-$SNAP"
  echo "-o Dir=$r -o Dir::State::status=$2 -o Dir::Bin::methods=/usr/lib/apt/methods \
-o Dir::Etc::trusted=/dev/null -o Dir::Etc::trustedparts=$r/etc/apt/trusted.gpg.d -o APT::Architecture=$1 \
-o APT::Architectures=$1 -o Debug::NoLocking=1 -o APT::Sandbox::User=$(id -un) -o Acquire::Languages=none \
-o Acquire::Check-Valid-Until=false -o APT::Get::Always-Include-Phased-Updates=true"
}
apt_()  { local a="$1" st="$2"; shift 2; # shellcheck disable=SC2046
          apt-get $(apt_opts "$a" "$st") "$@"; }
aptc_() { local a="$1" st="$2"; shift 2; # shellcheck disable=SC2046
          apt-cache $(apt_opts "$a" "$st") "$@"; }

# ---------------------------------------------------------------- plan / build
# simulate <arch> <sha> <dir>: writes <dir>/{from.list,inst,to.list}; dies on an
# implicit removal
simulate() {
  local a="$1" sha="$2" d="$3" up
  unpack_state "$a" "$sha" "$d/adm"
  pstate "$d/adm" > "$d/from.list"
  apt_ "$a" "$d/adm/status" -s dist-upgrade > "$d/sim1" 2>&1 || die "apt dist-upgrade simulation failed for $a state ${sha:0:12}: $(tail -3 "$d/sim1")"
  up="$(sed -n 's/^Inst \([^ :]*\)\(:[^ ]*\)\{0,1\} \(\[[^]]*\] \)\{0,1\}(\([^ ]*\) .*/\1=\4/p' "$d/sim1" | tr '\n' ' ')"
  # shellcheck disable=SC2086
  apt_ "$a" "$d/adm/status" -s install $up "${ADD[@]}" $(printf '%s- ' "${REMOVE[@]}") > "$d/sim" 2>&1 \
    || die "apt simulation failed for $a state ${sha:0:12}: $(grep -E '^E:' "$d/sim" | head -3)"
  python3 -I - "$d/from.list" "$d/sim" "$d" "${REMOVE[*]:-}" <<'PY' || die "$a state ${sha:0:12}: refused (above)"
import re, sys
cur = dict(l.split("=", 1) for l in open(sys.argv[1]).read().split() if "=" in l)
allowed = set(sys.argv[4].split())
inst, removed = [], []
for line in open(sys.argv[2]):
    m = re.match(r"^Inst (\S+?)(?::\S+)? (?:\[[^\]]*\] )?\((\S+)", line)
    if m:
        cur[m.group(1)] = m.group(2); inst.append(f"{m.group(1)}={m.group(2)}"); continue
    m = re.match(r"^(?:Remv|Purg) (\S+?)(?::\S+)?(?: |$)", line)
    if m:
        removed.append(m.group(1)); cur.pop(m.group(1), None)
extra = sorted(set(removed) - allowed)
if extra:
    sys.exit("apt would also remove: " + " ".join(extra) + " (removals are explicit: add --remove for each, or change the request)")
open(f"{sys.argv[3]}/inst", "w").write("".join(f"{x}\n" for x in sorted(set(inst))))
open(f"{sys.argv[3]}/removed", "w").write("".join(f"{x}\n" for x in sorted(set(removed))))
open(f"{sys.argv[3]}/to.list", "w").write("".join(f"{k}={v}\n" for k, v in sorted(cur.items())))
PY
}

# policy <arch> <to.list>: the result holds what host-prep.sh requires, nothing it purges
policy() {
  local a="$1" l="$2" p bad=""
  # shellcheck disable=SC1090
  source <(sed -n '/^PACKAGES=(/,/)$/p; /^PACKAGES_rpi=/p; /^PACKAGES_nuc=/p; /^PURGED=/p' "$HP")
  local plat; plat="$(platform_of "$a")"; local v="PACKAGES_$plat[@]"
  for p in "${PACKAGES[@]}" "${!v}"; do grep -q "^$p=" "$l" || bad="$bad missing:$p"; done
  for p in "${PURGED[@]}"; do ! grep -q "^$p=" "$l" || bad="$bad present:$p"; done
  [ -z "$bad" ] || die "$a result breaks the host baseline (host-prep.sh PACKAGES/PURGED):$bad"
}

cmd_plan_build() {
  local mode="$1"; shift
  SNAP=""; ADD=(); REMOVE=(); local froms=() arches="arm64 amd64"
  while [ $# -gt 0 ]; do
    case "$1" in
      --snapshot) SNAP="${2:-}"; shift 2 ;; --add) ADD+=("${2:-}"); shift 2 ;; --remove) REMOVE+=("${2:-}"); shift 2 ;;
      --from) froms+=("${2:-}"); shift 2 ;; --arch) [ "$mode" = plan ] || die "build makes both architectures"; garch "${2:-}" >/dev/null; arches="$2"; shift 2 ;;
      *) usage ;;
    esac
  done
  [[ "$SNAP" =~ ^[0-9]{8}T[0-9]{6}Z$ ]] || die "--snapshot YYYYMMDDTHHMMSSZ (UTC) is required: pick a time from https://snapshot.ubuntu.com/"
  local p
  for p in "${ADD[@]}"; do [[ "$p" =~ ^[a-z0-9][a-z0-9+.-]+(=[A-Za-z0-9.+~:-]+)?$ ]] || die "invalid package '$p' (NAME or NAME=VERSION)"; done
  for p in "${REMOVE[@]}"; do [[ "$p" =~ ^[a-z0-9][a-z0-9+.-]+$ ]] || die "invalid package name '$p'"; done
  for p in "${froms[@]}"; do [[ "$p" =~ $SHA_RE ]] || die "--from takes a state sha256"; done
  [ -f "$GGLOCK" ] || die "$GGLOCK missing: pin Greengrass first (workstation/image.sh pin-greengrass)"
  rm -rf "$WORK/run"; mkdir -p "$WORK/run"
  local a
  for a in $arches; do
    local shas=() sha to="" d
    if [ "${#froms[@]}" -gt 0 ]; then
      for sha in "${froms[@]}"; do [ -f "$(sdir "$a")/$sha.status.xz" ] && shas+=("$sha"); done
    else
      while IFS=$'\t' read -r _ sha; do shas+=("$sha"); done < <(cmd_states list | awk -v a="$a" '$1==a')
    fi
    [ "${#shas[@]}" -gt 0 ] || die "no recorded $a state: record the image's with workstation/hostupdate.sh states add $a build/image/<image>.dpkg-status"
    aptroot "$a"
    for sha in "${shas[@]}"; do
      d="$WORK/run/$a-$sha"; mkdir -p "$d"
      simulate "$a" "$sha" "$d"
      local t; t="$(LC_ALL=C sort -u "$d/to.list" | sha256sum | cut -c1-64)"
      if [ -z "$to" ]; then to="$t"
      elif [ "$t" != "$to" ]; then
        die "$a states reach different results (${shas[0]:0:12}: ${to:0:12}, ${sha:0:12}: ${t:0:12}): $(diff "$WORK/run/$a-${shas[0]}/to.list" "$d/to.list" | grep '^[<>]' | head -5 | tr '\n' ' ') -- build with --from for one of them, or retire the old state"
      fi
      log "$a ${sha:0:12} -> ${to:0:12}: $(wc -l < "$d/inst") to add or upgrade, $(wc -l < "$d/removed") to remove"
      [ "$mode" = build ] || { sed 's/^/    + /' "$d/inst"; sed 's/^/    - /' "$d/removed"; }
    done
    d="$WORK/run/$a-${shas[0]}"
    policy "$a" "$d/to.list"
    echo "$to" > "$WORK/run/$a.to"; printf '%s\n' "${shas[@]}" > "$WORK/run/$a.from"
    [ "$mode" = plan ] || build_arch "$a"
  done
  if [ "$mode" = plan ]; then log "plan only: nothing written. Build with the same arguments: workstation/hostupdate.sh build ..."
  else log "Bump ComponentVersion (and the artifact URIs) in $HU/recipe.yaml, commit $HU, update the station, then release Base canary first."; fi
}

# build_arch <arch>: download the .debs, write changes-<garch>.zip and the resulting state
build_arch() {
  local a="$1" g; g="$(garch "$a")"
  local to; to="$(cat "$WORK/run/$a.to")"
  local first; first="$(head -1 "$WORK/run/$a.from")"
  local dl="$WORK/run/$a-debs"; mkdir -p "$dl"
  local inst; inst="$(cat "$WORK/run/$a"-*/inst | LC_ALL=C sort -u)"
  if [ -n "$inst" ]; then
    # shellcheck disable=SC2086
    (cd "$dl" && apt_ "$a" "$WORK/run/$a-$first/adm/status" download $inst >/dev/null) \
      || die "downloading the $a packages from snapshot $SNAP failed"
  fi
  # the synthetic status of the result: the first state's, with the changed stanzas
  # from the snapshot index (what a device's dpkg database becomes)
  local show="$WORK/run/$a-show"; : > "$show"
  local pv; for pv in $(cat "$WORK/run/$a-$first/inst"); do aptc_ "$a" "$WORK/run/$a-$first/adm/status" show "$pv" | awk 'BEGIN{RS="";ORS="\n\n"} NR==1' >> "$show"; done
  local out="$WORK/run/$a-out"; mkdir -p "$out/adm"
  python3 -I - "$WORK/run/$a-$first/adm/status" "$show" "$WORK/run/$a-$first/removed" "$out/adm/status" <<'PY'
import sys
def stanzas(text):
    for block in text.strip().split("\n\n"):
        if block.strip():
            yield block.strip("\n")
def name(block):
    for l in block.splitlines():
        if l.startswith("Package: "): return l[9:].strip()
drop = ("Filename:", "Size:", "MD5sum:", "SHA1:", "SHA256:", "SHA512:", "Description-md5:", "Task:",
        "Supported:", "Phased-Update-Percentage:", "Origin:", "Bugs:", "Status:")
new = {}
for b in stanzas(open(sys.argv[2]).read()):
    lines = [l for l in b.splitlines() if not l.startswith(drop)]
    lines.insert(1, "Status: install ok installed")
    new[name(b)] = "\n".join(lines)
removed = set(open(sys.argv[3]).read().split())
out = []
for b in stanzas(open(sys.argv[1]).read()):
    n = name(b)
    if n in removed or n in new: continue
    out.append(b)
out += [new[n] for n in sorted(new)]
open(sys.argv[4], "w").write("\n\n".join(out) + "\n")
PY
  [ "$(pstate "$out/adm" --sha)" = "$to" ] || die "$a: the synthesized resulting state does not hash to ${to:0:12} (apt-cache show and the simulation disagree)"
  # changes.lock + to.list + .debs, each .deb named by its own control fields
  local lock="$out/changes.lock" f
  { echo "# HostUpdate change set for $a (workstation/hostupdate.sh build): checked on the device"
    echo "ARCH=$a"; echo "SNAPSHOT=$SNAP"
    echo "FROM=$(tr '\n' ' ' < "$WORK/run/$a.from" | sed 's/ $//')"; echo "TO=$to"
    echo "ADD=${ADD[*]:-}"; echo "REMOVE=${REMOVE[*]:-}"
    for f in "$dl"/*.deb; do
      [ -e "$f" ] || continue
      echo "DEB=$(basename "$f") $(sha256_file "$f") $(dpkg-deb -f "$f" Package)=$(dpkg-deb -f "$f" Version)"
    done
  } > "$lock"
  local want have; want="$(cat "$WORK/run/$a"-*/inst | LC_ALL=C sort -u)"; have="$(sed -n 's/^DEB=[^ ]* [^ ]* //p' "$lock" | LC_ALL=C sort -u)"
  [ "$want" = "$have" ] || die "$a: downloaded packages differ from the plan: $(diff <(echo "$want") <(echo "$have") | grep '^[<>]' | head -5 | tr '\n' ' ')"
  LC_ALL=C sort -u "$WORK/run/$a-$first/to.list" > "$out/to.list"
  python3 -I - "$HU/changes-$g.zip" "$lock" "$out/to.list" "$dl" <<'PY'
import os, sys, zipfile
dst, lock, tol, dl = sys.argv[1:5]
files = [(os.path.basename(lock), lock), ("to.list", tol)] + sorted((f, os.path.join(dl, f)) for f in os.listdir(dl) if f.endswith(".deb"))
with zipfile.ZipFile(dst + ".tmp", "w", zipfile.ZIP_DEFLATED) as z:
    for n, p in files:
        i = zipfile.ZipInfo(n, date_time=(1980, 1, 1, 0, 0, 0)); i.external_attr = 0o644 << 16
        i.compress_type = zipfile.ZIP_STORED if n.endswith(".deb") else zipfile.ZIP_DEFLATED
        z.writestr(i, open(p, "rb").read())
os.replace(dst + ".tmp", dst)
PY
  mkdir -p "$(sdir "$a")"
  [ -f "$(sdir "$a")/$to.status.xz" ] || xz -c -6 -T1 "$out/adm/status" > "$(sdir "$a")/$to.status.xz"
  log "wrote $HU/changes-$g.zip ($(grep -c '^DEB=' "$lock") packages, $(du -h "$HU/changes-$g.zip" | cut -f1)); state $to recorded"
}

case "${1:-}" in
  states) shift; cmd_states "$@" ;;
  plan|build) m="$1"; shift; cmd_plan_build "$m" "$@" ;;
  *) usage ;;
esac
