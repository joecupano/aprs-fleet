#!/usr/bin/env bash
# Pi image inputs. Run on the ADMINISTRATOR WORKSTATION, in its checkout; the
# management station takes no part in building images.
#
#   workstation/image.sh pin-greengrass <version> <deb-url> <sha256> [--package NAME]
#       Download ONE explicit Greengrass nucleus lite .deb, check it against the
#       sha256 published with that release, check the Amazon Root CA 1
#       fingerprint, and write workstation/image/greengrass/artifacts.lock. Commit the lock
#       file: it is the image's Greengrass pin. NAME defaults to aws-greengrass-lite.
#   workstation/image.sh bundle --station <user@host> [--out FILE] [--allow-baseline-mismatch]
#   workstation/image.sh bundle --from <dir> [--out FILE] [--allow-baseline-mismatch]
#       Assemble edge-image-bundle.tar (default FILE) for workstation/image/build-pi-gen.sh or
#       a build Pi: this checkout's edge/host-prep.sh, the pinned Greengrass
#       files, and the management station's PUBLIC identity (station-ca.pem,
#       station-key.pub, station.conf), copied with scp from the station's
#       /etc/iot-fleet/public (or read from <dir>). Nothing in it is secret.
#       The station also publishes the sha256 of its host-prep.sh; the bundle
#       is refused if this checkout's copy differs, because new Pis would then
#       start on a different baseline from the one `iotctl patch` maintains.
set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(cd "$(dirname "$0")" && pwd)/lib/common.sh"
usage() { sed -n '2,19s/^# \{0,1\}//p' "$0"; exit 2; }

[ ! -e "${FLEET_STATION_ENV_MARKER:-/etc/iot-fleet/station.env}" ] \
  || die "this is a workstation step: Pi images are built on the administrator workstation, not on the management station (docs/DEVICE-SETUP.md)"

AMAZON_ROOT_CA1_FP="8ECDE6884F3D87B1125BA31AC3FCB13D7016DE7F57CC904FE1CB97C6AE98196E"
LOCK="$FLEET_STATE_DIR/image/greengrass/artifacts.lock"     # committed
HOST_PREP="$(cd "$FLEET_ROOT/.." && pwd)/edge/host-prep.sh"   # the device baseline, from edge/
CACHE="$FLEET_STATE_DIR/build/image/greengrass"              # downloads (not committed)
PUBLIC_DIR=/etc/iot-fleet/public
PUBLIC_FILES=(station-ca.pem station-key.pub station.conf host-prep.sha256)

lock_val() { sed -n "s/^$1=//p" "$LOCK"; }

fetch_ca() {
  curl -fsSL https://www.amazontrust.com/repository/AmazonRootCA1.pem -o "$CACHE/AmazonRootCA1.pem.part"
  [ "$(openssl x509 -in "$CACHE/AmazonRootCA1.pem.part" -noout -fingerprint -sha256 | sed 's/.*=//; s/://g')" = "$AMAZON_ROOT_CA1_FP" ] \
    || { rm -f "$CACHE/AmazonRootCA1.pem.part"; die "Amazon Root CA 1 fingerprint mismatch"; }
  mv "$CACHE/AmazonRootCA1.pem.part" "$CACHE/AmazonRootCA1.pem"
}
fetch_deb() {   # fetch_deb <url> <sha256>
  local deb; deb="$(basename "$1")"
  curl -fsSL "$1" -o "$CACHE/$deb.part"
  [ "$(sha256_file "$CACHE/$deb.part")" = "$2" ] || { rm -f "$CACHE/$deb.part"; die "downloaded $deb does not match sha256 $2"; }
  mv "$CACHE/$deb.part" "$CACHE/$deb"
}

cmd_pin() {
  local ver="${1:-}" url="${2:-}" sha="${3:-}" pkg=aws-greengrass-lite; shift 3 || usage
  [ "${1:-}" = "--package" ] && pkg="${2:-}"
  [[ "$ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "version must be X.Y.Z"
  [[ "$url" =~ ^https://[A-Za-z0-9./_+-]+\.deb$ ]] || die "deb-url must be an https URL ending in .deb"
  [[ "$sha" =~ ^[0-9a-f]{64}$ ]] || die "sha256 must be 64 lowercase hex characters (from the release page)"
  [[ "$pkg" =~ ^[a-z0-9][a-z0-9+.-]+$ ]] || die "invalid package name"
  install -d -m 0700 "$CACHE"; install -d "$(dirname "$LOCK")"
  fetch_deb "$url" "$sha"
  fetch_ca
  cat > "$LOCK.tmp" <<LOCK
# Greengrass nucleus lite for Pi images. Pinned by $FLEET_ACTOR on $(date -u +%F) with:
#   workstation/image.sh pin-greengrass
# Commit this file. workstation/image.sh bundle downloads and checks the .deb from it.
GREENGRASS_LITE_VERSION=$ver
GREENGRASS_LITE_PACKAGE=$pkg
GREENGRASS_LITE_DEB=$(basename "$url")
GREENGRASS_LITE_SHA256=$sha
GREENGRASS_LITE_URL=$url
AMAZON_ROOT_CA1_SHA256=$(sha256_file "$CACHE/AmazonRootCA1.pem")
LOCK
  mv "$LOCK.tmp" "$LOCK"
  cat "$LOCK"
  log "Pinned. Commit ${LOCK#"$FLEET_ROOT"/} so every image build uses this version."
}

# The pinned files, downloaded again if they are missing; always re-checked.
greengrass_files() {
  [ -s "$LOCK" ] || die "pin Greengrass nucleus lite first: workstation/image.sh pin-greengrass ..."
  local deb sha url
  deb="$(lock_val GREENGRASS_LITE_DEB)"; sha="$(lock_val GREENGRASS_LITE_SHA256)"; url="$(lock_val GREENGRASS_LITE_URL)"
  [[ "$deb" =~ ^[A-Za-z0-9._+-]+\.deb$ && "$sha" =~ ^[0-9a-f]{64}$ && "$url" =~ ^https://[A-Za-z0-9./_+-]+\.deb$ ]] \
    || die "$LOCK is incomplete: pin again with workstation/image.sh pin-greengrass"
  install -d -m 0700 "$CACHE"
  if [ ! -f "$CACHE/$deb" ] || [ "$(sha256_file "$CACHE/$deb")" != "$sha" ]; then
    log "downloading $deb"; fetch_deb "$url" "$sha"
  fi
  if [ ! -f "$CACHE/AmazonRootCA1.pem" ] || [ "$(sha256_file "$CACHE/AmazonRootCA1.pem")" != "$(lock_val AMAZON_ROOT_CA1_SHA256)" ]; then
    fetch_ca
    [ "$(sha256_file "$CACHE/AmazonRootCA1.pem")" = "$(lock_val AMAZON_ROOT_CA1_SHA256)" ] || die "AmazonRootCA1.pem does not match $LOCK"
  fi
}

check_public() {   # check_public <dir>: the station's public files, as published by install.sh
  local d="$1" f
  for f in "${PUBLIC_FILES[@]}"; do [ -s "$d/$f" ] || die "station file $f missing (re-run mgt-station/install.sh on the management station)"; done
  ! grep -q "PRIVATE KEY" "$d"/* || die "private key material in the station files; refusing"
  [ "$(grep -c 'BEGIN CERTIFICATE' "$d/station-ca.pem")" = 1 ] && openssl x509 -in "$d/station-ca.pem" -noout 2>/dev/null \
    || die "station-ca.pem is not a single PEM certificate"
  [ "$(grep -c . "$d/station-key.pub")" = 1 ] && grep -qE '^ssh-ed25519 [A-Za-z0-9+/]{68}( [^[:space:]]+)?$' "$d/station-key.pub" \
    || die "station-key.pub is not an ssh-ed25519 public key"
  ! grep -vE '^(#.*|[A-Z_]+=[A-Za-z0-9@.:_-]*|)$' "$d/station.conf" | grep -q . || die "station.conf: unexpected content"
  grep -qE '^STATION_HOST=[A-Za-z0-9.:-]{1,253}$' "$d/station.conf" || die "station.conf: missing or invalid STATION_HOST"
  grep -qE '^[0-9a-f]{64}  host-prep\.sh$' "$d/host-prep.sha256" || die "host-prep.sha256: unexpected content"
}

cmd_bundle() {
  local station="" from="" out="edge-image-bundle.tar" allow_mismatch=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --station) station="${2:-}"; shift 2 ;; --from) from="${2:-}"; shift 2 ;;
      --out) out="${2:-}"; shift 2 ;; --allow-baseline-mismatch) allow_mismatch=1; shift ;;
      *) usage ;;
    esac
  done
  { [ -n "$station" ] && [ -z "$from" ]; } || { [ -z "$station" ] && [ -n "$from" ]; } || die "give exactly one of --station <user@host> or --from <dir>"
  [ -z "$station" ] || [[ "$station" =~ ^([a-z_][a-z0-9_.-]*@)?[A-Za-z0-9.:-]+$ ]] || die "--station must be user@host"
  [ -n "$out" ] || usage
  greengrass_files

  local f; TMPD="$(mktemp -d)"; trap 'rm -rf "$TMPD"' EXIT; local t="$TMPD"
  mkdir -p "$t/station" "$t/bundle/greengrass"
  if [ -n "$station" ]; then
    local srcs=(); for f in "${PUBLIC_FILES[@]}"; do srcs+=("$station:$PUBLIC_DIR/$f"); done
    log "fetching the management station's public identity from $station:$PUBLIC_DIR"
    scp -q "${srcs[@]}" "$t/station/" || die "could not copy $PUBLIC_DIR from $station (is the station installed, and can you ssh to it?)"
  else
    for f in "${PUBLIC_FILES[@]}"; do [ ! -f "$from/$f" ] || cp "$from/$f" "$t/station/"; done
  fi
  check_public "$t/station"

  local hp_station hp_local
  hp_station="$(cut -c1-64 "$t/station/host-prep.sha256")"; hp_local="$(sha256_file "$HOST_PREP")"
  if [ "$hp_station" != "$hp_local" ]; then
    if [ "$allow_mismatch" = 1 ]; then
      warn "edge/host-prep.sh differs from the management station's (${hp_local:0:12} here, ${hp_station:0:12} there): new Pis will show as baseline 'outdated' until patched"
    else
      die "edge/host-prep.sh in this checkout (${hp_local:0:12}) differs from the management station's (${hp_station:0:12}). Check out the commit the station runs, or update the station first (docs/DEVICE-MANAGEMENT.md). Override: --allow-baseline-mismatch"
    fi
  fi

  cp "$HOST_PREP" "$t/bundle/"
  cp "$t/station/station.conf" "$t/station/station-ca.pem" "$t/station/station-key.pub" "$t/bundle/"
  cp "$LOCK" "$CACHE/AmazonRootCA1.pem" "$CACHE/$(lock_val GREENGRASS_LITE_DEB)" "$t/bundle/greengrass/"
  (cd "$t/bundle" && sha256sum host-prep.sh station.conf station-ca.pem station-key.pub greengrass/* > SHA256SUMS)
  tar -C "$t" --owner=0 --group=0 --sort=name -cf "$out.tmp" bundle && mv -f "$out.tmp" "$out"
  log "wrote $out (sha256 $(sha256_file "$out" | cut -c1-12)); station CA $(openssl x509 -in "$t/station/station-ca.pem" -noout -fingerprint -sha256 | sed 's/.*=//' | cut -c1-23)..., station key $(ssh-keygen -lf "$t/station/station-key.pub" | awk '{print $2}')"
}

case "${1:-}" in
  pin-greengrass) shift; cmd_pin "$@" ;;
  bundle) shift; cmd_bundle "$@" ;;
  *) usage ;;
esac
