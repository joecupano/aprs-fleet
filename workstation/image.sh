#!/usr/bin/env bash
# Edge image inputs. Run on the ADMINISTRATOR WORKSTATION, in its checkout; the
# management station takes no part in building images.
#
#   workstation/image.sh pin-base <rpi|nuc> <image-url> <sha256>
#       Pin the Canonical Ubuntu 24.04 base image for a platform: rpi = the
#       preinstalled server image for Raspberry Pi (arm64+raspi .img.xz, Pi 4
#       and Pi 5), nuc = the amd64 server cloud image (.img). Downloads the
#       release's SHA256SUMS and SHA256SUMS.gpg, checks the signature against
#       Ubuntu's keyring (cdimage: ubuntu-archive-keyring, cloud images:
#       ubuntu-cloudimage-keyring), checks the given sha256 is the signed one,
#       then downloads and checks the image. Writes workstation/image/base-images.lock.
#   workstation/image.sh pin-greengrass --arch <arm64|amd64> <version> <deb-or-zip-url> <sha256> [--package NAME]
#       Pin ONE explicit Greengrass nucleus lite .deb for one architecture:
#       checked against the sha256 published with that release and its
#       architecture (the Architecture field, or the ELF binaries inside when
#       the package is labelled "all"), plus the Amazon Root CA 1 fingerprint. The URL may
#       be the .deb itself or the release's .zip (aws-greengrass-lite-deb-<arch>.zip,
#       which holds one .deb); the sha256 is then the zip's. Writes
#       workstation/image/greengrass/artifacts.lock (the other arch's pin is kept).
#   workstation/image.sh bundle --platform <rpi|nuc> --station <user@host> [--out FILE] [--allow-baseline-mismatch]
#   workstation/image.sh bundle --platform <rpi|nuc> --from <dir> [--out FILE] [--allow-baseline-mismatch]
#       Assemble edge-image-bundle-<platform>.tar (default FILE) for
#       workstation/image/build-image.sh: this checkout's edge/host-prep.sh, the
#       platform's pinned Greengrass files, and the management station's PUBLIC
#       identity (station-ca.pem, station-key.pub, station.conf), copied with
#       scp from the station's /etc/iot-fleet/public (or read from <dir>).
#       Nothing in it is secret. The bundle is refused if this checkout's
#       host-prep.sh differs from the station's, because new devices would then
#       start on a different baseline from the one HostUpdate maintains.
#
#   workstation/image.sh hostupdate-artifact
#       Write nucleus-aarch64.zip and nucleus-x86_64.zip into the HostUpdate
#       component (mgt-station/services/base/components/com.ne2z.platform.HostUpdate)
#       from the same Greengrass pin the images use: running devices receive
#       the package with the next Base release. Commit them.
#
# Commit both lock files: they are what every image build uses.
set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(cd "$(dirname "$0")" && pwd)/lib/common.sh"
usage() { sed -n '2,34s/^# \{0,1\}//p' "$0"; exit 2; }

[ ! -e "${FLEET_STATION_ENV_MARKER:-/etc/iot-fleet/station.env}" ] \
  || die "this is a workstation step: edge images are built on the administrator workstation, not on the management station (docs/DEVICE-SETUP.md)"

AMAZON_ROOT_CA1_FP="8ECDE6884F3D87B1125BA31AC3FCB13D7016DE7F57CC904FE1CB97C6AE98196E"
LOCK="$FLEET_STATE_DIR/image/greengrass/artifacts.lock"     # committed
BASE_LOCK="$FLEET_STATE_DIR/image/base-images.lock"          # committed
HOST_PREP="$(cd "$FLEET_ROOT/.." && pwd)/edge/host-prep.sh"   # the device baseline, from edge/
CACHE="$FLEET_STATE_DIR/build/image/greengrass"              # downloads (not committed)
BASE_CACHE="$FLEET_STATE_DIR/build/image/base"
PUBLIC_DIR=/etc/iot-fleet/public
PUBLIC_FILES=(station-ca.pem station-key.pub station.conf host-prep.sha256)

kv_file() { sed -n "s/^$2=//p" "$1" 2>/dev/null | tail -1; }
lock_val() { kv_file "$LOCK" "$1"; }
platform_arch() { case "$1" in rpi) echo arm64 ;; nuc) echo amd64 ;; *) die "platform must be rpi or nuc" ;; esac; }
ARCH_UC() { tr a-z A-Z <<<"$1"; }

# replace_keys <file> <prefix> <header> <lines>: rewrite a lock, keeping other prefixes' keys
replace_keys() {
  local f="$1" prefix="$2" header="$3" lines="$4"
  install -d "$(dirname "$f")"
  { printf '%s\n' "$header"
    [ ! -f "$f" ] || grep -E '^[A-Z0-9_]+=' "$f" | grep -vE "^${prefix}" || true
    printf '%s\n' "$lines"
  } > "$f.tmp"
  mv -f "$f.tmp" "$f"
}

fetch() {   # fetch <url> <out>
  curl -fsSL "$1" -o "$2.part" || { rm -f "$2.part"; die "download failed: $1"; }
  mv -f "$2.part" "$2"
}
fetch_ca() {
  fetch https://www.amazontrust.com/repository/AmazonRootCA1.pem "$CACHE/AmazonRootCA1.pem.new"
  [ "$(openssl x509 -in "$CACHE/AmazonRootCA1.pem.new" -noout -fingerprint -sha256 | sed 's/.*=//; s/://g')" = "$AMAZON_ROOT_CA1_FP" ] \
    || { rm -f "$CACHE/AmazonRootCA1.pem.new"; die "Amazon Root CA 1 fingerprint mismatch"; }
  mv "$CACHE/AmazonRootCA1.pem.new" "$CACHE/AmazonRootCA1.pem"
}
fetch_checked() {   # fetch_checked <url> <sha256> <out>
  fetch "$1" "$3.new"
  [ "$(sha256_file "$3.new")" = "$2" ] || { rm -f "$3.new"; die "downloaded $(basename "$1") does not match sha256 $2"; }
  mv -f "$3.new" "$3"
}
deb_arch() { dpkg-deb -f "$1" Architecture 2>/dev/null || true; }
# deb_matches_arch <deb> <arm64|amd64>: the Architecture field says so; or, for a package
# labelled "all" (Greengrass lite 2.7.0 labels both architectures that way), every ELF
# binary inside is built for that architecture (and there is at least one).
deb_matches_arch() {
  local label; label="$(deb_arch "$1")"
  [ "$label" = "$2" ] && return 0
  [ "$label" = all ] || return 1
  local d; d="$(mktemp -d)"
  dpkg-deb -x "$1" "$d" 2>/dev/null || { rm -rf "$d"; return 1; }
  python3 -I - "$d" "$2" <<'PY'
import os, struct, sys
root, arch = sys.argv[1:3]
want = {"arm64": 183, "amd64": 62}[arch]    # ELF e_machine: AArch64, x86-64
seen = 0
for dp, _, names in os.walk(root):
    for n in names:
        p = os.path.join(dp, n)
        if os.path.islink(p) or not os.path.isfile(p):
            continue
        with open(p, "rb") as f:
            h = f.read(20)
        if h[:4] == b"\x7fELF":
            seen += 1
            if struct.unpack("<H", h[18:20])[0] != want:
                sys.exit(1)
sys.exit(0 if seen else 1)
PY
  local rc=$?; rm -rf "$d"; return $rc
}
# fetch_gg_deb <url> <download-sha256> <out.deb>: a .deb, or the one .deb inside a release .zip
fetch_gg_deb() {
  if [[ "$1" != *.zip ]]; then fetch_checked "$1" "$2" "$3"; return; fi
  local z; z="$(mktemp)"
  fetch_checked "$1" "$2" "$z"
  python3 -I - "$z" "$3.new" <<'PY' || { rm -f "$z" "$3.new"; die "$(basename "$1") must hold exactly one .deb"; }
import sys, zipfile
src, out = sys.argv[1:3]
zf = zipfile.ZipFile(src)
debs = [i for i in zf.infolist() if i.filename.endswith(".deb")]
if len(debs) != 1:
    sys.exit(1)
with open(out, "wb") as f:
    f.write(zf.read(debs[0]))
PY
  rm -f "$z"; mv -f "$3.new" "$3"
}

# ---------------------------------------------------------------- base images
base_keyring() {
  [ -z "${FLEET_UBUNTU_KEYRING:-}" ] || { echo "$FLEET_UBUNTU_KEYRING"; return; }
  case "$1" in rpi) echo /usr/share/keyrings/ubuntu-archive-keyring.gpg ;; nuc) echo /usr/share/keyrings/ubuntu-cloudimage-keyring.gpg ;; esac
}

cmd_pin_base() {
  local plat="${1:-}" url="${2:-}" sha="${3:-}"; [ $# -eq 3 ] || usage
  platform_arch "$plat" >/dev/null
  [[ "$url" =~ ^https://[A-Za-z0-9./_+-]+$ ]] || die "image-url must be an https URL"
  [[ "$sha" =~ ^[0-9a-f]{64}$ ]] || die "sha256 must be 64 lowercase hex characters (from the release's SHA256SUMS)"
  local file dir; file="$(basename "$url")"; dir="${url%/*}"
  case "$plat" in
    rpi) [[ "$file" =~ ^ubuntu-24\.04(\.[0-9]+)?-preinstalled-server-arm64\+raspi\.img\.xz$ ]] \
           || die "rpi needs the Ubuntu 24.04 preinstalled server image for Raspberry Pi (for example ubuntu-24.04.5-preinstalled-server-arm64+raspi.img.xz)" ;;
    nuc) [[ "$file" =~ ^(noble|ubuntu-24\.04)-server-cloudimg-amd64\.img$ ]] \
           || die "nuc needs the Ubuntu 24.04 amd64 server cloud image (ubuntu-24.04-server-cloudimg-amd64.img)" ;;
  esac
  local kr; kr="$(base_keyring "$plat")"; [ -s "$kr" ] || die "Ubuntu keyring $kr missing (sudo apt install ubuntu-keyring ubuntu-cloudimage-keyring)"
  install -d -m 0700 "$BASE_CACHE"
  local t; t="$(mktemp -d)"; trap 'rm -rf "$t"' RETURN
  fetch "$dir/SHA256SUMS" "$t/SHA256SUMS"; fetch "$dir/SHA256SUMS.gpg" "$t/SHA256SUMS.gpg"
  gpgv --keyring "$kr" "$t/SHA256SUMS.gpg" "$t/SHA256SUMS" 2>/dev/null \
    || die "SHA256SUMS signature does not verify against $kr; refusing"
  grep -qE "^$sha [ *]$(sed 's/[.+]/\\&/g' <<<"$file")$" "$t/SHA256SUMS" \
    || die "the signed SHA256SUMS does not list $file with sha256 $sha"
  [ -f "$BASE_CACHE/$file" ] && [ "$(sha256_file "$BASE_CACHE/$file")" = "$sha" ] || fetch_checked "$url" "$sha" "$BASE_CACHE/$file"
  local P; P="$(ARCH_UC "$plat")"
  replace_keys "$BASE_LOCK" "${P}_BASE_" "# Ubuntu 24.04 base images for edge images (workstation/image/build-image.sh).
# Written by: workstation/image.sh pin-base <rpi|nuc> <url> <sha256>. Commit this file." \
"${P}_BASE_URL=$url
${P}_BASE_FILE=$file
${P}_BASE_SHA256=$sha
${P}_BASE_SIGNED_BY=$(gpg --no-default-keyring --keyring "$kr" --list-keys --with-colons 2>/dev/null | awk -F: '/^pub/{print $5; exit}')
${P}_BASE_PINNED=$(date -u +%F) by $FLEET_ACTOR"
  grep "^${P}_BASE_" "$BASE_LOCK"
  log "Pinned the $plat base image. Commit ${BASE_LOCK#"$FLEET_ROOT"/}."
}

# ---------------------------------------------------------------- Greengrass
cmd_pin_gg() {
  [ "${1:-}" = --arch ] || die "pin-greengrass --arch <arm64|amd64> <version> <deb-url> <sha256> [--package NAME]"
  local arch="${2:-}" ver="${3:-}" url="${4:-}" sha="${5:-}" pkg=aws-greengrass-lite; shift 5 || usage
  [ "${1:-}" = "--package" ] && pkg="${2:-}"
  [[ "$arch" =~ ^(arm64|amd64)$ ]] || die "--arch must be arm64 (Pi) or amd64 (NUC)"
  [[ "$ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "version must be X.Y.Z"
  [[ "$url" =~ ^https://[A-Za-z0-9./_+-]+\.(deb|zip)$ ]] || die "the URL must be an https URL ending in .deb or .zip"
  [[ "$sha" =~ ^[0-9a-f]{64}$ ]] || die "sha256 must be 64 lowercase hex characters (from the release page)"
  [[ "$pkg" =~ ^[a-z0-9][a-z0-9+.-]+$ ]] || die "invalid package name"
  install -d -m 0700 "$CACHE"
  local deb zipsha="" debsha
  if [[ "$url" == *.zip ]]; then deb="${pkg}_${ver}_${arch}.deb"; zipsha="$sha"; else deb="$(basename "$url")"; fi
  fetch_gg_deb "$url" "$sha" "$CACHE/$deb"
  deb_matches_arch "$CACHE/$deb" "$arch" || { rm -f "$CACHE/$deb"; die "$deb is not an $arch package"; }
  debsha="$(sha256_file "$CACHE/$deb")"
  fetch_ca
  local A; A="$(ARCH_UC "$arch")"
  replace_keys "$LOCK" "(${A}_|AMAZON_ROOT_CA1_SHA256=)" "# Greengrass nucleus lite for edge images, per architecture (arm64: Pi, amd64: NUC).
# Written by: workstation/image.sh pin-greengrass --arch ... Commit this file." \
"AMAZON_ROOT_CA1_SHA256=$(sha256_file "$CACHE/AmazonRootCA1.pem")
${A}_GREENGRASS_LITE_VERSION=$ver
${A}_GREENGRASS_LITE_PACKAGE=$pkg
${A}_GREENGRASS_LITE_DEB=$deb
${A}_GREENGRASS_LITE_SHA256=$debsha
${A}_GREENGRASS_LITE_URL=$url${zipsha:+
${A}_GREENGRASS_LITE_ZIP_SHA256=$zipsha}"
  cat "$LOCK"
  log "Pinned Greengrass nucleus lite $ver for $arch. Commit ${LOCK#"$FLEET_ROOT"/}."
}

# greengrass_files <arch>: the pinned files, downloaded again if missing; always re-checked.
greengrass_files() {
  local A; A="$(ARCH_UC "$1")"
  [ -s "$LOCK" ] && [ -n "$(lock_val "${A}_GREENGRASS_LITE_DEB")" ] \
    || die "pin Greengrass nucleus lite for $1 first: workstation/image.sh pin-greengrass --arch $1 ..."
  local deb sha url zipsha dlsha
  deb="$(lock_val "${A}_GREENGRASS_LITE_DEB")"; sha="$(lock_val "${A}_GREENGRASS_LITE_SHA256")"; url="$(lock_val "${A}_GREENGRASS_LITE_URL")"
  zipsha="$(lock_val "${A}_GREENGRASS_LITE_ZIP_SHA256")"
  [[ "$url" == *.zip ]] && dlsha="$zipsha" || dlsha="$sha"
  [[ "$deb" =~ ^[A-Za-z0-9._+-]+\.deb$ && "$sha" =~ ^[0-9a-f]{64}$ && "$dlsha" =~ ^[0-9a-f]{64}$ && "$url" =~ ^https://[A-Za-z0-9./_+-]+\.(deb|zip)$ ]] \
    || die "$LOCK is incomplete for $1: pin again with workstation/image.sh pin-greengrass --arch $1"
  install -d -m 0700 "$CACHE"
  if [ ! -f "$CACHE/$deb" ] || [ "$(sha256_file "$CACHE/$deb")" != "$sha" ]; then
    log "downloading $deb"; fetch_gg_deb "$url" "$dlsha" "$CACHE/$deb"
    [ "$(sha256_file "$CACHE/$deb")" = "$sha" ] || { rm -f "$CACHE/$deb"; die "$deb does not match the sha256 in $LOCK"; }
  fi
  deb_matches_arch "$CACHE/$deb" "$1" || die "$deb is not an $1 package"
  if [ ! -f "$CACHE/AmazonRootCA1.pem" ] || [ "$(sha256_file "$CACHE/AmazonRootCA1.pem")" != "$(lock_val AMAZON_ROOT_CA1_SHA256)" ]; then
    fetch_ca
    [ "$(sha256_file "$CACHE/AmazonRootCA1.pem")" = "$(lock_val AMAZON_ROOT_CA1_SHA256)" ] || die "AmazonRootCA1.pem does not match $LOCK"
  fi
}

# device_lock <arch>: the device sees one architecture, so its lock carries the
# unprefixed keys host-prep.sh (and HostUpdate) read
device_lock() {
  local A; A="$(ARCH_UC "$1")"
  echo "# Greengrass nucleus lite for $1, from ${LOCK#"$FLEET_ROOT"/}"
  for k in VERSION PACKAGE DEB SHA256 URL; do echo "GREENGRASS_LITE_$k=$(lock_val "${A}_GREENGRASS_LITE_$k")"; done
  echo "GREENGRASS_LITE_ARCH=$1"
  echo "AMAZON_ROOT_CA1_SHA256=$(lock_val AMAZON_ROOT_CA1_SHA256)"
}

# ---------------------------------------------------------------- HostUpdate artifacts
HOSTUPDATE_DIR="$FLEET_SERVICES_DIR/base/components/com.ne2z.platform.HostUpdate"

# Both architectures' nucleus-<arch>.zip for the HostUpdate component: the
# pinned .deb, its lock and Amazon Root CA 1 (deterministic zip: same pin, same bytes).
cmd_hostupdate_artifact() {
  [ "$#" = 0 ] || usage
  [ -d "$HOSTUPDATE_DIR" ] || die "HostUpdate component not found ($HOSTUPDATE_DIR)"
  local arch gg deb t; t="$(mktemp -d)"; trap 'rm -rf "$t"' RETURN
  for arch in arm64 amd64; do
    greengrass_files "$arch"
    gg="$(case "$arch" in arm64) echo aarch64 ;; amd64) echo x86_64 ;; esac)"
    deb="$(lock_val "$(ARCH_UC "$arch")_GREENGRASS_LITE_DEB")"
    rm -rf "${t:?}"/*; device_lock "$arch" > "$t/artifacts.lock"
    cp "$CACHE/$deb" "$CACHE/AmazonRootCA1.pem" "$t/"
    python3 -I - "$t" "$HOSTUPDATE_DIR/nucleus-$gg.zip" <<'PY'
import os, sys, zipfile
src, out = sys.argv[1:]
with zipfile.ZipFile(out + ".tmp", "w", zipfile.ZIP_DEFLATED) as z:
    for name in sorted(os.listdir(src)):
        info = zipfile.ZipInfo(name, date_time=(1980, 1, 1, 0, 0, 0))
        info.external_attr = 0o100644 << 16
        info.compress_type = zipfile.ZIP_DEFLATED
        z.writestr(info, open(os.path.join(src, name), "rb").read())
os.replace(out + ".tmp", out)
PY
    log "wrote ${HOSTUPDATE_DIR#"$(cd "$FLEET_ROOT/.." && pwd)"/}/nucleus-$gg.zip (nucleus lite $(lock_val "$(ARCH_UC "$arch")_GREENGRASS_LITE_VERSION"), sha256 $(sha256_file "$HOSTUPDATE_DIR/nucleus-$gg.zip" | cut -c1-12))"
  done
  log "Commit both zips. If they changed, raise ComponentVersion in the HostUpdate recipe (published versions never change)."
}

# ---------------------------------------------------------------- bundle
check_public() {   # check_public <dir>: the station's public files, as published by install.sh
  local d="$1" f
  for f in "${PUBLIC_FILES[@]}"; do [ -s "$d/$f" ] || die "station file $f missing (re-run mgt-station/install.sh on the management station)"; done
  ! grep -q "PRIVATE KEY" "$d"/* || die "private key material in the station files; refusing"
  [ "$(grep -c 'BEGIN CERTIFICATE' "$d/station-ca.pem")" = 1 ] && openssl x509 -in "$d/station-ca.pem" -noout 2>/dev/null \
    || die "station-ca.pem is not a single PEM certificate"
  [ "$(grep -c . "$d/station-key.pub")" = 1 ] && grep -qE '^ssh-ed25519 [A-Za-z0-9+/]{68}( [^[:space:]]+)?$' "$d/station-key.pub" \
    || die "station-key.pub is not an ssh-ed25519 public key"
  ! grep -vE '^(#.*|[A-Z_]+=[A-Za-z0-9@.:_-]*|)$' "$d/station.conf" | grep -q . || die "station.conf: unexpected content"
  grep -qE '^STATION_HOST=([0-9]{1,3}(\.[0-9]{1,3}){3}|[0-9A-Fa-f:]*:[0-9A-Fa-f:]*)$' "$d/station.conf" \
    || die "station.conf: STATION_HOST must be the station's IP address (re-run mgt-station/install.sh on the station; devices never use DNS for it)"
  grep -qE '^[0-9a-f]{64}  host-prep\.sh$' "$d/host-prep.sha256" || die "host-prep.sha256: unexpected content"
}

cmd_bundle() {
  local station="" from="" out="" allow_mismatch=0 plat=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --platform) plat="${2:-}"; shift 2 ;;
      --station) station="${2:-}"; shift 2 ;; --from) from="${2:-}"; shift 2 ;;
      --out) out="${2:-}"; shift 2 ;; --allow-baseline-mismatch) allow_mismatch=1; shift ;;
      *) usage ;;
    esac
  done
  [ -n "$plat" ] || die "--platform rpi|nuc is required (one bundle per platform)"
  local arch; arch="$(platform_arch "$plat")"
  { [ -n "$station" ] && [ -z "$from" ]; } || { [ -z "$station" ] && [ -n "$from" ]; } || die "give exactly one of --station <user@host> or --from <dir>"
  [ -z "$station" ] || [[ "$station" =~ ^([a-z_][a-z0-9_.-]*@)?[A-Za-z0-9.:-]+$ ]] || die "--station must be user@host"
  out="${out:-edge-image-bundle-$plat.tar}"
  greengrass_files "$arch"

  local f; TMPD="$(mktemp -d)"; trap 'rm -rf "$TMPD"' EXIT; local t="$TMPD"
  mkdir -p "$t/station" "$t/bundle/greengrass"
  if [ -n "$station" ]; then
    local srcs=(); for f in "${PUBLIC_FILES[@]}"; do srcs+=("$station:$PUBLIC_DIR/$f"); done
    log "fetching the management station's public identity from $station:$PUBLIC_DIR"
    # one SSH login for all the files: scp opens a new connection per remote source otherwise
    local cm=(-o ControlMaster=auto -o "ControlPath=$t/cm-%C" -o ControlPersist=30)
    scp -q "${cm[@]}" "${srcs[@]}" "$t/station/" \
      || { ssh "${cm[@]}" -O exit "$station" 2>/dev/null; die "could not copy $PUBLIC_DIR from $station (is the station installed, and can you ssh to it?)"; }
    ssh "${cm[@]}" -O exit "$station" 2>/dev/null || true
  else
    for f in "${PUBLIC_FILES[@]}"; do [ ! -f "$from/$f" ] || cp "$from/$f" "$t/station/"; done
  fi
  check_public "$t/station"

  local hp_station hp_local
  hp_station="$(cut -c1-64 "$t/station/host-prep.sha256")"; hp_local="$(sha256_file "$HOST_PREP")"
  if [ "$hp_station" != "$hp_local" ]; then
    if [ "$allow_mismatch" = 1 ]; then
      warn "edge/host-prep.sh differs from the management station's (${hp_local:0:12} here, ${hp_station:0:12} there): new devices start on another baseline until the next Base release (HostUpdate) reaches them"
    else
      die "edge/host-prep.sh in this checkout (${hp_local:0:12}) differs from the management station's (${hp_station:0:12}). Check out the commit the station runs, or update the station first (docs/DEVICE-MANAGEMENT.md). Override: --allow-baseline-mismatch"
    fi
  fi

  local A deb; A="$(ARCH_UC "$arch")"; deb="$(lock_val "${A}_GREENGRASS_LITE_DEB")"
  cp "$HOST_PREP" "$t/bundle/"
  echo "$plat" > "$t/bundle/platform"
  cp "$t/station/station.conf" "$t/station/station-ca.pem" "$t/station/station-key.pub" "$t/bundle/"
  device_lock "$arch" > "$t/bundle/greengrass/artifacts.lock"
  cp "$CACHE/AmazonRootCA1.pem" "$CACHE/$deb" "$t/bundle/greengrass/"
  (cd "$t/bundle" && sha256sum host-prep.sh platform station.conf station-ca.pem station-key.pub greengrass/* > SHA256SUMS)
  tar -C "$t" --owner=0 --group=0 --sort=name -cf "$out.tmp" bundle && mv -f "$out.tmp" "$out"
  log "wrote $out for $plat (sha256 $(sha256_file "$out" | cut -c1-12)); station CA $(openssl x509 -in "$t/station/station-ca.pem" -noout -fingerprint -sha256 | sed 's/.*=//' | cut -c1-23)..., station key $(ssh-keygen -lf "$t/station/station-key.pub" | awk '{print $2}')"
}

case "${1:-}" in
  pin-base) shift; cmd_pin_base "$@" ;;
  pin-greengrass) shift; cmd_pin_gg "$@" ;;
  bundle) shift; cmd_bundle "$@" ;;
  hostupdate-artifact) shift; cmd_hostupdate_artifact "$@" ;;
  *) usage ;;
esac
