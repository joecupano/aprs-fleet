#!/usr/bin/env bash
# Self-contained per-architecture artifacts for a service's component, built on
# the ADMINISTRATOR WORKSTATION from pinned Ubuntu 24.04 packages. Devices
# install nothing at deploy time: a component ships its programs and the
# libraries they need, beyond what the device baseline guarantees.
#
#   workstation/components/build-artifact.sh lock <service> <component>
#       Resolve the component's TOP packages (artifact.lock) in the Ubuntu 24.04
#       archives for arm64 and amd64, drop what every device already has
#       (Priority required/important, and the baseline libraries), and write the
#       exact versions into artifact.lock. Review and commit the lock.
#   workstation/components/build-artifact.sh build <service> <component>
#       Download exactly the locked versions (apt verifies the archive
#       signatures and package hashes), extract them, and write, per arch,
#       <ZIP>-aarch64.zip and <ZIP>-x86_64.zip (bin/, lib/, share/, build-info)
#       plus <ZIP>-<arch>.build-info into the component directory. Commit them.
#
# artifact.lock (in mgt-station/services/<service>/components/<component>/):
#   TOP=<packages to bundle>   BIN=<programs from usr/bin>   ZIP=<zip base name>
#   ARM64=<pkg=version ...>    AMD64=<pkg=version ...>        (written by lock)
#
# Uses a private apt configuration under build/: the workstation's own apt
# setup and package state are never touched. Needs: apt, dpkg-deb, readelf
# (binutils), python3, ubuntu-keyring. No root.
set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(cd "$(dirname "$0")/.." && pwd)/lib/common.sh"
usage() { sed -n '2,24s/^# \{0,1\}//p' "$0"; exit 2; }
[ ! -e "${FLEET_STATION_ENV_MARKER:-/etc/iot-fleet/station.env}" ] \
  || die "this is a workstation step, not for the management station"

KEYRING="${FLEET_UBUNTU_ARCHIVE_KEYRING:-/usr/share/keyrings/ubuntu-archive-keyring.gpg}"
WORK="$FLEET_STATE_DIR/build/artifacts"
SUITE=noble
ARCHES="arm64 amd64"
# Libraries the device baseline guarantees (edge/host-prep.sh PACKAGES), never bundled
BASELINE_PKGS="libc6 libgcc-s1 libstdc++6 libusb-1.0-0 libudev1 python3 python3-minimal libpython3.12t64 libpython3.12-stdlib libpython3.12-minimal libdbus-1-3 libsystemd0"

triplet() { case "$1" in arm64) echo aarch64-linux-gnu ;; amd64) echo x86_64-linux-gnu ;; esac; }
gg_arch() { case "$1" in arm64) echo aarch64 ;; amd64) echo x86_64 ;; esac; }
elf_machine() { case "$1" in arm64) echo AArch64 ;; amd64) echo "Advanced Micro Devices X86-64" ;; esac; }
lock_val() { sed -n "s/^$1=//p" "$LOCK" | tail -1; }

need_component() {
  local svc="${1:-}" comp="${2:-}"
  [[ "$svc" =~ ^[a-z][a-z0-9]{1,15}$ && "$comp" =~ ^[A-Za-z0-9._-]+$ ]] || usage
  DIR="$FLEET_SERVICES_DIR/$svc/components/$comp"
  [ -f "$DIR/recipe.yaml" ] || die "no component $comp in service $svc ($DIR)"
  LOCK="$DIR/artifact.lock"
  [ -f "$LOCK" ] || die "$comp has no artifact.lock (write TOP=, BIN= and ZIP= first)"
  TOP="$(lock_val TOP)"; BIN="$(lock_val BIN)"; ZIP="$(lock_val ZIP)"
  [[ "$TOP" =~ ^[a-z0-9][a-z0-9+.\ -]*$ && "$BIN" =~ ^[A-Za-z0-9_.\ -]+$ && "$ZIP" =~ ^[a-z0-9][a-z0-9-]*$ ]] \
    || die "$LOCK needs TOP=<packages>, BIN=<programs> and ZIP=<name>"
}

# apt with a private root for one architecture
aptroot() {   # aptroot <arch>: prints the root, created and updated once per run
  local a="$1" r="$WORK/apt-$1" mirror sec
  [ -s "$KEYRING" ] || die "Ubuntu archive keyring $KEYRING missing (sudo apt install ubuntu-keyring)"
  if [ ! -f "$r/.updated" ]; then
    mkdir -p "$r/etc/apt/apt.conf.d" "$r/etc/apt/preferences.d" "$r/var/lib/apt/lists/partial" "$r/var/cache/apt/archives/partial" "$r/var/lib/dpkg"
    : > "$r/var/lib/dpkg/status"
    if [ "$a" = amd64 ]; then mirror=http://archive.ubuntu.com/ubuntu; sec=http://security.ubuntu.com/ubuntu
    else mirror=http://ports.ubuntu.com/ubuntu-ports; sec=$mirror; fi
    { for s in "$SUITE" "$SUITE-updates"; do echo "deb [arch=$a signed-by=$KEYRING] $mirror $s main universe"; done
      echo "deb [arch=$a signed-by=$KEYRING] $sec $SUITE-security main universe"; } > "$r/etc/apt/sources.list"
    apt_ "$a" update -qq >/dev/null || die "apt update failed for $a (network, or a signature that does not verify)"
    touch "$r/.updated"
  fi
  echo "$r"
}
apt_opts() {   # apt_opts <arch>
  local r="$WORK/apt-$1"
  echo "-o Dir=$r -o Dir::State::status=$r/var/lib/dpkg/status -o Dir::Bin::methods=/usr/lib/apt/methods \
-o Dir::Etc::trusted=/dev/null -o Dir::Etc::trustedparts=$r/etc/apt/trusted.gpg.d -o APT::Architecture=$1 \
-o APT::Architectures=$1 -o Debug::NoLocking=1 -o APT::Sandbox::User=$(id -un) -o Acquire::Languages=none"
}
apt_()  { local a="$1"; shift; # shellcheck disable=SC2046
          apt-get $(apt_opts "$a") "$@"; }
aptc_() { local a="$1"; shift; # shellcheck disable=SC2046
          apt-cache $(apt_opts "$a") "$@"; }

cmd_lock() {
  need_component "$@"
  local a r inst p v pr keep out=""
  for a in $ARCHES; do
    r="$(aptroot "$a")"
    # shellcheck disable=SC2086
    inst="$(apt_ "$a" -s install --no-install-recommends $TOP 2>&1)" || die "cannot resolve $TOP for $a: $inst"
    keep=""
    while read -r p v; do
      [ -n "$p" ] || continue
      grep -qw -- "$p" <<<"$BASELINE_PKGS" && continue
      pr="$(aptc_ "$a" show "$p=$v" 2>/dev/null | sed -n 's/^Priority: //p' | head -1)"
      case "$pr" in required|important) continue ;; esac
      keep+="$p=$v "
    done < <(awk '/^Inst /{gsub(/[()]/,""); print $2, $3}' <<<"$inst" | sed 's/:[a-z0-9]*$//' | sort)
    [ -n "$keep" ] || die "nothing left to bundle for $a"
    out+="$(tr a-z A-Z <<<"$a")=${keep% }"$'\n'
  done
  { grep -vE '^(ARM64|AMD64)=' "$LOCK"; printf '%s' "$out"; } > "$LOCK.tmp" && mv -f "$LOCK.tmp" "$LOCK"
  cat "$LOCK"
  log "Locked. Review the package list, then: workstation/components/build-artifact.sh build $1 $2"
}

# zipdir <dir> <zip>: deterministic zip (sorted, fixed timestamps, explicit modes)
zipdir() {
  python3 -I - "$1" "$2" <<'PY'
import os, sys, zipfile
src, out = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(out + ".tmp", "w", zipfile.ZIP_DEFLATED, compresslevel=9) as z:
    for root, dirs, files in os.walk(src):
        dirs.sort()
        for f in sorted(files):
            p = os.path.join(root, f); rel = os.path.relpath(p, src)
            zi = zipfile.ZipInfo(rel, date_time=(1980, 1, 1, 0, 0, 0))
            zi.external_attr = ((0o755 if os.access(p, os.X_OK) else 0o644) | 0o100000) << 16
            zi.compress_type = zipfile.ZIP_DEFLATED
            z.writestr(zi, open(p, "rb").read())
os.replace(out + ".tmp", out)
PY
}

cmd_build() {
  need_component "$@"
  local a pkgs stage b f so t m
  for a in $ARCHES; do
    pkgs="$(lock_val "$(tr a-z A-Z <<<"$a")")"
    [ -n "$pkgs" ] || die "$LOCK has no $(tr a-z A-Z <<<"$a")= line: run lock first"
    for p in $pkgs; do [[ "$p" =~ ^[a-z0-9][a-z0-9+.-]*=[A-Za-z0-9.+~:-]+$ ]] || die "malformed package pin '$p' in $LOCK"; done
    aptroot "$a" >/dev/null
    stage="$WORK/$2-$a"; rm -rf "$stage"; mkdir -p "$stage/debs" "$stage/root" "$stage/out/bin" "$stage/out/lib"
    # shellcheck disable=SC2086
    (cd "$stage/debs" && apt_ "$a" download -qq $pkgs) || die "download failed for $a (a locked version may have left the archive: run lock again)"
    for f in "$stage"/debs/*.deb; do
      [ "$(dpkg-deb -f "$f" Architecture)" = "$a" ] || [ "$(dpkg-deb -f "$f" Architecture)" = all ] || die "$(basename "$f") is not $a"
      dpkg-deb -x "$f" "$stage/root"
    done
    t="$(triplet "$a")"; m="$(elf_machine "$a")"
    for b in $BIN; do
      [ -f "$stage/root/usr/bin/$b" ] || die "$b is not in the locked packages for $a"
      readelf -h "$stage/root/usr/bin/$b" 2>/dev/null | grep -q "Machine: *$m" || die "$b for $a is not a $m binary"
      install -m 0755 "$stage/root/usr/bin/$b" "$stage/out/bin/$b"
    done
    # shared libraries, once each, under the name the loader asks for (SONAME)
    while IFS= read -r f; do
      so="$(readelf -d "$f" 2>/dev/null | sed -n 's/.*Library soname: \[\(.*\)\]/\1/p')"
      [ -n "$so" ] && [ ! -e "$stage/out/lib/$so" ] || continue
      install -m 0644 "$f" "$stage/out/lib/$so"
    done < <(find "$stage/root/usr/lib/$t" "$stage/root/lib/$t" -maxdepth 1 -type f -name 'lib*.so*' 2>/dev/null | sort)
    for b in $BIN; do [ ! -d "$stage/root/usr/share/$b" ] || { mkdir -p "$stage/out/share"; cp -r "$stage/root/usr/share/$b" "$stage/out/share/"; }; done
    {
      echo "COMPONENT=$2"; echo "ARCH=$(gg_arch "$a")"; echo "UBUNTU=24.04 ($SUITE)"
      for f in "$stage"/debs/*.deb; do echo "DEB=$(basename "$f") $(sha256_file "$f")"; done
      for f in $(cd "$stage/out" && find bin lib -type f | sort); do echo "FILE=$f $(sha256_file "$stage/out/$f")"; done
    } > "$stage/out/build-info"
    zipdir "$stage/out" "$DIR/$ZIP-$(gg_arch "$a").zip"
    cp "$stage/out/build-info" "$DIR/$ZIP-$(gg_arch "$a").build-info"
    log "$DIR/$ZIP-$(gg_arch "$a").zip: $(grep -c '^FILE=' "$stage/out/build-info") files from $(grep -c '^DEB=' "$stage/out/build-info") packages, sha256 $(sha256_file "$DIR/$ZIP-$(gg_arch "$a").zip" | cut -c1-12)"
  done
  log "Commit the zips, the .build-info files and artifact.lock; bump the recipe's ComponentVersion when they change."
}

case "${1:-}" in
  lock) shift; cmd_lock "$@" ;;
  build) shift; cmd_build "$@" ;;
  *) usage ;;
esac
