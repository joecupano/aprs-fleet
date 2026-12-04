#!/usr/bin/env bash
# Image inputs (run through: iotctl image ...).
#
#   pin-greengrass <version> <deb-url> <sha256> [--package NAME]
#       Download ONE explicit Greengrass nucleus lite .deb, check it against the
#       sha256 published with that release, check the Amazon Root CA 1
#       fingerprint, and write image/greengrass/artifacts.lock.
#       NAME defaults to aws-greengrass-lite (the Debian package name).
#   bundle > aprs-image-bundle.tar
#       Everything an image build needs, none of it secret: host-prep.sh, the
#       Pi's station.conf, the station CA certificate, the station's iot-manager
#       public key, and the pinned Greengrass nucleus lite files. Use with
#       image/build-pi-gen.sh --bundle, or on a build Pi (docs/DEVICE-SETUP.md).
set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(cd "$(dirname "$0")/.." && pwd)/lib/common.sh"
usage() { sed -n '2,14s/^# \{0,1\}//p' "$0"; exit 2; }
AMAZON_ROOT_CA1_FP="8ECDE6884F3D87B1125BA31AC3FCB13D7016DE7F57CC904FE1CB97C6AE98196E"
GGD="$(state_dir image)/greengrass"

cmd_pin() {
  local ver="${1:-}" url="${2:-}" sha="${3:-}" pkg=aws-greengrass-lite; shift 3 || usage
  [ "${1:-}" = "--package" ] && pkg="$2"
  [[ "$ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "version must be X.Y.Z"
  [[ "$url" =~ ^https://[A-Za-z0-9./_+-]+\.deb$ ]] || die "deb-url must be an https URL ending in .deb"
  [[ "$sha" =~ ^[0-9a-f]{64}$ ]] || die "sha256 must be 64 lowercase hex characters (from the release page)"
  [[ "$pkg" =~ ^[a-z0-9][a-z0-9+.-]+$ ]] || die "invalid package name"
  local deb; deb="$(basename "$url")"
  install -d -m 0700 "$GGD"
  curl -fsSL "$url" -o "$GGD/$deb.part"
  [ "$(sha256_file "$GGD/$deb.part")" = "$sha" ] || { rm -f "$GGD/$deb.part"; die "downloaded file does not match sha256 $sha"; }
  mv "$GGD/$deb.part" "$GGD/$deb"
  curl -fsSL https://www.amazontrust.com/repository/AmazonRootCA1.pem -o "$GGD/AmazonRootCA1.pem"
  [ "$(openssl x509 -in "$GGD/AmazonRootCA1.pem" -noout -fingerprint -sha256 | sed 's/.*=//; s/://g')" = "$AMAZON_ROOT_CA1_FP" ] \
    || die "Amazon Root CA 1 fingerprint mismatch"
  cat > "$GGD/artifacts.lock" <<LOCK
# Pinned by $APRS_ACTOR on $(date -u +%F) with: iotctl image pin-greengrass
GREENGRASS_LITE_VERSION=$ver
GREENGRASS_LITE_PACKAGE=$pkg
GREENGRASS_LITE_DEB=$deb
GREENGRASS_LITE_SHA256=$sha
GREENGRASS_LITE_URL=$url
AMAZON_ROOT_CA1_SHA256=$(sha256_file "$GGD/AmazonRootCA1.pem")
LOCK
  cat "$GGD/artifacts.lock"
}

cmd_bundle() {
  load_env
  [ -s "$GGD/artifacts.lock" ] || die "pin Greengrass nucleus lite first: iotctl image pin-greengrass ..."
  local t; t="$(mktemp -d)"; trap 'rm -rf "$t"' EXIT
  mkdir -p "$t/bundle/greengrass"
  cp "$APRS_ROOT/device/host-prep.sh" "$t/bundle/"
  python3 -I "$APRS_ROOT/lib/stationlib.py" render pi-station-conf --env "$APRS_ENV_FILE" > "$t/bundle/station.conf"
  cp "${IOT_STATION_CA:-/etc/iot-fleet/station-ca.pem}" "$t/bundle/station-ca.pem"
  cp "$APRS_STATE_DIR/ssh/id_ed25519.pub" "$t/bundle/station-key.pub"
  cp "$GGD"/artifacts.lock "$GGD"/AmazonRootCA1.pem "$GGD/$(sed -n 's/^GREENGRASS_LITE_DEB=//p' "$GGD/artifacts.lock")" "$t/bundle/greengrass/"
  (cd "$t/bundle" && sha256sum host-prep.sh station.conf station-ca.pem station-key.pub greengrass/* > SHA256SUMS)
  tar -C "$t" --owner=0 --group=0 --sort=name -cf - bundle
}

case "${1:-}" in
  pin-greengrass) shift; cmd_pin "$@" ;;
  bundle) shift; cmd_bundle "$@" ;;
  *) usage ;;
esac
