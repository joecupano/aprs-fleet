#!/usr/bin/env bash
# OPTIONAL reproducible image build with pi-gen. The default path is still to
# apply the bundle's host-prep.sh on a build Pi (docs/DEVICE-SETUP.md); both
# produce the same baseline.
#
#   workstation/image.sh bundle --station <user@host>     (writes edge-image-bundle.tar)
#   PIGEN_REF=<tag-or-commit> workstation/image/build-pi-gen.sh --bundle edge-image-bundle.tar \
#       [--pi-gen-dir DIR] [--prepare-only]
#
#   PIGEN_REF       required: an explicit pi-gen tag or commit (arm64 line for 64-bit)
#   PIGEN_URL       pi-gen repository (default https://github.com/RPi-Distro/pi-gen.git)
#   --bundle        image bundle: host-prep.sh, station.conf, station CA,
#                   station iot-fleet public key, pinned Greengrass nucleus lite
#   --prepare-only  set up checkout, stage and config, write the manifest; no build
#
# The image contains no secret and no per-device identity. After flashing each
# card, write its one-time token: iotctl token create, then workstation/write-token.sh
#
# Recorded in build/image/<img>.manifest and /etc/iot-fleet/image-release:
# pi-gen commit, host-prep.sh sha256, bundle checksums, station key fingerprint.
# Packages come from the live archives at build time; set APT_PROXY in the
# rendered config to a snapshot mirror for bit-for-bit package reproducibility.
set -euo pipefail
die() { echo "ERROR: $*" >&2; exit 1; }
log() { echo "==> $*" >&2; }
[ ! -e "${FLEET_STATION_ENV_MARKER:-/etc/iot-fleet/station.env}" ] \
  || die "this is a workstation step: Pi images are built on the administrator workstation, not on the management station (docs/DEVICE-SETUP.md)"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"     # workstation/
PIGEN_URL="${PIGEN_URL:-https://github.com/RPi-Distro/pi-gen.git}"
WORK="${FLEET_STATE_DIR:-$ROOT}/build/image"
DIR="$WORK/pi-gen" bundle="" prepare_only=0
while [ $# -gt 0 ]; do
  case "$1" in
    --bundle) bundle="$2"; shift 2 ;; --pi-gen-dir) DIR="$2"; shift 2 ;;
    --prepare-only) prepare_only=1; shift ;; *) die "unknown option $1" ;;
  esac
done

# ---- validate inputs before touching anything
[ -n "${PIGEN_REF:-}" ] || die "set PIGEN_REF to an explicit pi-gen tag or commit (no default, so builds are repeatable)"
[[ "$PIGEN_REF" =~ ^[A-Za-z0-9._/-]{1,100}$ ]] || die "malformed PIGEN_REF"
[ -f "$bundle" ] || die "--bundle <edge-image-bundle.tar from workstation/image.sh bundle> is required"
mkdir -p "$WORK"
B="$(mktemp -d)"; trap 'rm -rf "$B"' EXIT
tar -C "$B" -xf "$bundle" --no-same-owner --no-same-permissions bundle/ || die "cannot read bundle"
B="$B/bundle"
for f in host-prep.sh station.conf station-ca.pem station-key.pub greengrass/artifacts.lock SHA256SUMS; do
  [ -f "$B/$f" ] || die "bundle lacks $f"
done
(cd "$B" && sha256sum --quiet -c SHA256SUMS) || die "bundle checksums do not match"
grep -qE '^ssh-ed25519 [A-Za-z0-9+/]{68}( [^[:space:]]+)?$' "$B/station-key.pub" || die "bundle station key is not ssh-ed25519"
HP_SHA="$(sha256sum "$B/host-prep.sh" | cut -c1-64)"; HP_VER="$(sed -n 's/^HOST_PREP_VERSION=//p' "$B/host-prep.sh")"

# ---- pinned pi-gen checkout
if [ ! -d "$DIR/.git" ]; then git clone --quiet "$PIGEN_URL" "$DIR"; fi
git -C "$DIR" fetch --quiet --tags origin 2>/dev/null || true
git -C "$DIR" checkout --quiet --force --detach "$PIGEN_REF" || die "pi-gen ref $PIGEN_REF not found"
git -C "$DIR" clean -qfdx -e deploy -e work
COMMIT="$(git -C "$DIR" rev-parse HEAD)"
[ -d "$DIR/stage2" ] || die "$DIR does not look like pi-gen (no stage2)"

# ---- APRS stage + config
IMG_NAME="aprs-receiver-$(date -u +%Y%m%d)-${HP_SHA:0:8}"
cp -r "$ROOT/image/pi-gen/stage-aprs" "$DIR/stage-aprs"
F="$DIR/stage-aprs/00-host-prep/files"; mkdir -p "$F"
cp -r "$B/." "$F/"
cat > "$F/image-release" <<EOF
IMAGE_NAME=$IMG_NAME
PIGEN_REF=$PIGEN_REF
PIGEN_COMMIT=$COMMIT
HOST_PREP_VERSION=$HP_VER
HOST_PREP_SHA256=$HP_SHA
BUNDLE_SHA256=$(sha256sum "$bundle" | cut -c1-64)
EOF
touch "$DIR/stage2/SKIP_IMAGES"
KEY="$(cut -d' ' -f1,2 "$B/station-key.pub")"
sed -e "s|@IMG_NAME@|$IMG_NAME|" -e "s|@STATION_KEY@|$KEY|" "$ROOT/image/pi-gen/config.template" > "$DIR/config"

MANIFEST="$WORK/$IMG_NAME.manifest"
{
  cat "$F/image-release"
  echo "PIGEN_URL=$PIGEN_URL"
  echo "STATION_KEY_FP=$(ssh-keygen -lf "$B/station-key.pub" | awk '{print $2}')"
  sed 's/^/BUNDLE_FILE=/' "$B/SHA256SUMS"
  echo "PREPARED_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
} > "$MANIFEST"
log "Prepared pi-gen $COMMIT with host baseline v$HP_VER (${HP_SHA:0:12}); manifest $MANIFEST"
[ "$prepare_only" = 1 ] && { echo "$MANIFEST"; exit 0; }

(cd "$DIR" && ./build-docker.sh)
for img in "$DIR"/deploy/*"$IMG_NAME"*; do
  [ -f "$img" ] && echo "IMAGE_SHA256=$(sha256sum "$img" | cut -c1-64)  $(basename "$img")" >> "$MANIFEST"
done
log "Image(s) in $DIR/deploy; checksums appended to $MANIFEST"
