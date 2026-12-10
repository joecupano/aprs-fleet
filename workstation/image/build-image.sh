#!/usr/bin/env bash
# Build an edge device image (Ubuntu 24.04 LTS Server) on the ADMINISTRATOR
# WORKSTATION: the pinned Canonical base image, with the bundle's host baseline
# applied in a chroot. The management station takes no part.
#
#   workstation/image.sh pin-base <rpi|nuc> <url> <sha256>          (once; commit the lock)
#   workstation/image.sh bundle --platform <rpi|nuc> --station <user@host>
#   sudo workstation/image/build-image.sh --platform <rpi|nuc> --bundle edge-image-bundle-<platform>.tar
#       [--out DIR] [--size 8G]
#   workstation/image/build-image.sh --platform P --bundle F --prepare-only
#       check every input and write the manifest; no root, no image
#   sudo workstation/image/build-image.sh --platform P --bundle F --rootfs DIR
#       apply into an already mounted root filesystem (advanced; also used by tests)
#
# Steps: check the base image against workstation/image/base-images.lock and the
# bundle against its SHA256SUMS; copy the base image to raw (xz for rpi, qcow2
# for nuc) and grow it to --size; loop-mount it (root and boot/EFI partitions);
# in a chroot (qemu-user-static binfmt for arm64 on an x86_64 workstation) run
# host-prep.sh apply --image --platform P; remove SSH host keys, machine-id,
# apt lists and logs; write /etc/iot-fleet/image-release; unmount; compress
# with xz; record the image sha256 in build/image/<image>.manifest.
#
# Needs: sudo, xz-utils, qemu-utils (nuc), cloud-guest-utils (growpart),
# e2fsprogs, and qemu-user-static with binfmt (rpi on x86_64).
# The image contains no secret and no per-device identity. Each device gets its
# one-time token after flashing (workstation/write-token.sh).
set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(cd "$(dirname "$0")/.." && pwd)/lib/common.sh"
usage() { sed -n '2,13s/^# \{0,1\}//p' "$0"; exit 2; }
[ ! -e "${FLEET_STATION_ENV_MARKER:-/etc/iot-fleet/station.env}" ] \
  || die "this is a workstation step: edge images are built on the administrator workstation, not on the management station (docs/DEVICE-SETUP.md)"

BASE_LOCK="$FLEET_STATE_DIR/image/base-images.lock"
BASE_CACHE="$FLEET_STATE_DIR/build/image/base"
WORK="$FLEET_STATE_DIR/build/image"
CHROOT="${FLEET_IMAGE_CHROOT:-chroot}"     # tests: a stand-in that applies into a plain directory
plat="" bundle="" out="$WORK" size=8G prepare_only=0 rootfs=""
while [ $# -gt 0 ]; do
  case "$1" in
    --platform) plat="${2:-}"; shift 2 ;; --bundle) bundle="${2:-}"; shift 2 ;;
    --out) out="${2:-}"; shift 2 ;; --size) size="${2:-}"; shift 2 ;;
    --prepare-only) prepare_only=1; shift ;; --rootfs) rootfs="${2:-}"; shift 2 ;;
    -h|--help) usage ;; *) die "unknown option $1" ;;
  esac
done

# ---------------------------------------------------------------- inputs (no changes yet)
case "$plat" in
  rpi) ROOT_LABEL=writable BOOT_LABEL=system-boot BOOT_MNT=/boot/firmware ;;
  nuc) ROOT_LABEL=cloudimg-rootfs BOOT_LABEL=UEFI BOOT_MNT=/boot/efi ;;
  *) die "--platform rpi|nuc is required" ;;
esac
P="$(tr a-z A-Z <<<"$plat")"
[[ "$size" =~ ^[0-9]+G$ ]] && [ "${size%G}" -ge 4 ] && [ "${size%G}" -le 64 ] || die "--size must be 4G..64G"
[ -f "$bundle" ] || die "--bundle <edge-image-bundle-$plat.tar from workstation/image.sh bundle> is required"

TMPD="$(mktemp -d)"
MNT="" LOOP="" RAW="" PART=""
cleanup() {
  if [ -n "$MNT" ] && mountpoint -q "$MNT" 2>/dev/null; then umount -R "$MNT" || umount -lR "$MNT" || true; fi
  if [ -n "$LOOP" ]; then losetup -d "$LOOP" 2>/dev/null || true; fi
  rm -rf "$TMPD"
  # a failed or interrupted build must not leave multi-GB partial files behind
  [ -z "$RAW" ] || rm -f "$RAW"
  [ -z "$PART" ] || rm -f "$PART"
}
trap cleanup EXIT

tar -C "$TMPD" -xf "$bundle" --no-same-owner --no-same-permissions bundle/ 2>/dev/null || die "cannot read bundle $bundle"
B="$TMPD/bundle"
for f in host-prep.sh platform station.conf station-ca.pem station-key.pub greengrass/artifacts.lock greengrass/AmazonRootCA1.pem SHA256SUMS; do
  [ -f "$B/$f" ] || die "bundle lacks $f"
done
(cd "$B" && sha256sum --quiet -c SHA256SUMS 2>/dev/null) || die "bundle checksums do not match"
# every file in the bundle must be listed in SHA256SUMS
extra="$(cd "$B" && find . -type f ! -name SHA256SUMS | sed 's|^\./||' | sort | comm -23 - <(awk '{print $2}' SHA256SUMS | sort))"
[ -z "$extra" ] || die "bundle has files not covered by SHA256SUMS: $extra"
[ "$(cat "$B/platform")" = "$plat" ] || die "bundle is for platform $(cat "$B/platform"), not $plat"
want_arch=arm64; [ "$plat" = nuc ] && want_arch=amd64
[ "$(sed -n 's/^GREENGRASS_LITE_ARCH=//p' "$B/greengrass/artifacts.lock")" = "$want_arch" ] || die "bundle's Greengrass nucleus lite is not for $want_arch"
grep -qE '^ssh-ed25519 [A-Za-z0-9+/]{68}( [^[:space:]]+)?$' "$B/station-key.pub" || die "bundle station key is not ssh-ed25519"
HP_SHA="$(sha256_file "$B/host-prep.sh")"; HP_VER="$(sed -n 's/^HOST_PREP_VERSION=//p' "$B/host-prep.sh")"
[[ "$HP_VER" =~ ^[0-9]+$ ]] && [ "$HP_VER" -ge 4 ] || die "bundle's host-prep.sh is baseline v$HP_VER; Ubuntu images need v4 or later"

if [ -z "$rootfs" ]; then
  [ -s "$BASE_LOCK" ] || die "pin the base images first: workstation/image.sh pin-base $plat <url> <sha256>"
  BASE_FILE="$(sed -n "s/^${P}_BASE_FILE=//p" "$BASE_LOCK")"; BASE_SHA="$(sed -n "s/^${P}_BASE_SHA256=//p" "$BASE_LOCK")"
  BASE_URL="$(sed -n "s/^${P}_BASE_URL=//p" "$BASE_LOCK")"
  [[ "$BASE_FILE" =~ ^[A-Za-z0-9._+-]+$ && "$BASE_SHA" =~ ^[0-9a-f]{64}$ && "$BASE_URL" =~ ^https:// ]] \
    || die "no $plat base image in $BASE_LOCK: workstation/image.sh pin-base $plat <url> <sha256>"
  BASE="$BASE_CACHE/$BASE_FILE"
  if [ ! -f "$BASE" ] || [ "$(sha256_file "$BASE")" != "$BASE_SHA" ]; then
    log "downloading $BASE_FILE"; install -d -m 0700 "$BASE_CACHE"
    curl -fsSL "$BASE_URL" -o "$BASE.part" || die "download failed: $BASE_URL"
    [ "$(sha256_file "$BASE.part")" = "$BASE_SHA" ] || { rm -f "$BASE.part"; die "$BASE_FILE does not match the pinned sha256"; }
    mv -f "$BASE.part" "$BASE"
  fi
else
  BASE_FILE="(rootfs $rootfs)" BASE_SHA="-"
fi

IMG_NAME="edge-$plat-$(date -u +%Y%m%d)-${HP_SHA:0:8}"
mkdir -p "$WORK"
MANIFEST="$WORK/$IMG_NAME.manifest"
cat > "$TMPD/image-release" <<EOF
IMAGE_NAME=$IMG_NAME
PLATFORM=$plat
OS=ubuntu:24.04
BASE_IMAGE=$BASE_FILE
BASE_IMAGE_SHA256=$BASE_SHA
HOST_PREP_VERSION=$HP_VER
HOST_PREP_SHA256=$HP_SHA
GREENGRASS_LITE_VERSION=$(sed -n 's/^GREENGRASS_LITE_VERSION=//p' "$B/greengrass/artifacts.lock")
BUNDLE_SHA256=$(sha256_file "$bundle")
EOF
{
  cat "$TMPD/image-release"
  echo "STATION_KEY_FP=$(ssh-keygen -lf "$B/station-key.pub" | awk '{print $2}')"
  sed 's/^/BUNDLE_FILE=/' "$B/SHA256SUMS"
  echo "PREPARED_AT=$(now_iso)"
  echo "PREPARED_BY=$FLEET_ACTOR"
} > "$MANIFEST"
log "Inputs checked: $plat, base $BASE_FILE, host baseline v$HP_VER (${HP_SHA:0:12}); manifest $MANIFEST"
if [ "$prepare_only" = 1 ]; then echo "$MANIFEST"; exit 0; fi

# ---------------------------------------------------------------- the root filesystem
# prepare_rootfs <dir>: apply the baseline inside the image root, then strip identity.
prepare_rootfs() {
  local r="$1" f
  [ -f "$r/etc/os-release" ] || die "$r does not look like a root filesystem"
  grep -qE '^VERSION_ID="?24\.04"?$' "$r/etc/os-release" && grep -qE '^ID=ubuntu$' "$r/etc/os-release" \
    || die "$r is not Ubuntu 24.04"
  install -d -m 0700 "$r/root/iot-build"
  cp -r "$B/." "$r/root/iot-build/"
  cat > "$r/root/iot-build/apply.sh" <<EOF
#!/bin/bash
set -euo pipefail
cd "\$(dirname "\$0")"
export DEBIAN_FRONTEND=noninteractive
exec bash host-prep.sh apply --image --platform $plat --station-conf station.conf \\
  --station-ca station-ca.pem --station-key station-key.pub --greengrass greengrass
EOF
  chmod 0700 "$r/root/iot-build/apply.sh"
  # no services start inside the chroot; DNS for apt from the workstation
  install -d "$r/usr/sbin"; printf '#!/bin/sh\nexit 101\n' > "$r/usr/sbin/policy-rc.d"; chmod 0755 "$r/usr/sbin/policy-rc.d"
  rm -f "$r/etc/resolv.conf"
  if [ -s /run/systemd/resolve/resolv.conf ]; then cp /run/systemd/resolve/resolv.conf "$r/etc/resolv.conf"; else cp /etc/resolv.conf "$r/etc/resolv.conf"; fi
  log "applying host baseline v$HP_VER in the image ($plat)"
  "$CHROOT" "$r" /root/iot-build/apply.sh || die "host-prep.sh apply failed inside the image"
  # ---- the image's package state: what HostUpdate change sets are built from
  cp "$r/var/lib/dpkg/status" "$WORK/$IMG_NAME.dpkg-status"
  echo "PACKAGES_SHA256=$(bash "$B/host-prep.sh" package-state --admindir "$r/var/lib/dpkg" --lock "$B/greengrass/artifacts.lock" --sha 2>/dev/null)" >> "$MANIFEST"
  log "package state recorded: $WORK/$IMG_NAME.dpkg-status. Record it for change sets: workstation/hostupdate.sh states add $( [ "$plat" = rpi ] && echo arm64 || echo amd64) $WORK/$IMG_NAME.dpkg-status"
  # ---- strip build-time and per-device state
  printf '# Managed by iot-firewall-refresh: the station is the only resolver\n' > "$r/etc/resolv.conf"
  rm -f "$r/usr/sbin/policy-rc.d"
  rm -rf "$r/root/iot-build"
  rm -f "$r"/etc/ssh/ssh_host_*
  : > "$r/etc/machine-id"; rm -f "$r/var/lib/dbus/machine-id"
  rm -rf "$r"/var/lib/apt/lists/* "$r"/var/cache/apt/archives/*.deb "$r"/var/lib/iot-fleet-device/*
  [ ! -d "$r/var/log" ] || find "$r/var/log" -type f -exec truncate -s0 {} +
  install -d -m 0755 "$r/etc/iot-fleet"
  install -m 0644 "$TMPD/image-release" "$r/etc/iot-fleet/image-release"
  # ---- what must hold before the image leaves the workstation
  [ "$(cat "$r/etc/iot-fleet/platform" 2>/dev/null)" = "$plat" ] || die "the image does not record platform $plat"
  [ -s "$r/home/iot-admin/.ssh/authorized_keys" ] || die "the image has no station key for iot-admin"
  for f in "$r"/etc "$r"/root "$r"/home "$r"/var/lib; do
    [ ! -d "$f" ] || ! grep -rlqs "PRIVATE KEY" "$f" || die "private key material under ${f#"$r"} in the image"
  done
  ! ls "$r"/etc/ssh/ssh_host_* >/dev/null 2>&1 || die "SSH host keys left in the image"
}

if [ -n "$rootfs" ]; then
  prepare_rootfs "$rootfs"
  log "Applied into $rootfs; manifest $MANIFEST"; echo "$MANIFEST"; exit 0
fi

# ---------------------------------------------------------------- the image
[ "$(id -u)" = 0 ] || die "building the image needs root (loop devices, mounts, chroot): run with sudo, or use --prepare-only"
for c in xz losetup growpart e2fsck resize2fs mount chroot lsblk; do command -v "$c" >/dev/null || die "$c not found (sudo apt install xz-utils cloud-guest-utils e2fsprogs)"; done
[ "$plat" = rpi ] || command -v qemu-img >/dev/null || die "qemu-img not found (sudo apt install qemu-utils)"
if [ "$plat" = rpi ] && [ "$(uname -m)" != aarch64 ]; then
  [ -e /proc/sys/fs/binfmt_misc/qemu-aarch64 ] || die "arm64 binfmt is not registered (sudo apt install qemu-user-static binfmt-support)"
fi
mkdir -p "$out"
RAW="$WORK/$IMG_NAME.img"
log "copying the base image"
if [ "$plat" = rpi ]; then xz -dc "$BASE" > "$RAW"; else qemu-img convert -O raw "$BASE" "$RAW"; fi
[ "$(stat -c %s "$RAW")" -ge "$(( ${size%G} * 1024 * 1024 * 1024 ))" ] || truncate -s "$size" "$RAW"

LOOP="$(losetup --find --show --partscan "$RAW")"
udevadm settle 2>/dev/null || sleep 2
part_by_label() { lsblk -lnpo NAME,LABEL "$LOOP" | awk -v l="$1" '$2==l {print $1; exit}'; }
ROOT_PART="$(part_by_label "$ROOT_LABEL")"; BOOT_PART="$(part_by_label "$BOOT_LABEL")"
[ -n "$ROOT_PART" ] && [ -n "$BOOT_PART" ] || die "base image lacks the $ROOT_LABEL or $BOOT_LABEL partition"
growpart "$LOOP" "$(cat "/sys/class/block/$(basename "$ROOT_PART")/partition")" || [ $? = 1 ]   # 1 = already full size
partx -u "$LOOP" 2>/dev/null || true
e2fsck -pf "$ROOT_PART" >/dev/null || [ $? -le 1 ] || die "e2fsck failed on $ROOT_PART"
resize2fs "$ROOT_PART" >/dev/null

MNT="$TMPD/root"; mkdir -p "$MNT"
mount "$ROOT_PART" "$MNT"
mkdir -p "$MNT$BOOT_MNT"; mount "$BOOT_PART" "$MNT$BOOT_MNT"
for d in dev dev/pts proc sys; do mount --bind "/$d" "$MNT/$d"; done
prepare_rootfs "$MNT"
sync; umount -R "$MNT"; MNT=""
losetup -d "$LOOP"; LOOP=""

log "compressing"
PART="$out/$IMG_NAME.img.xz.part"
xz -T0 -6 -c "$RAW" > "$out/$IMG_NAME.img.xz.part" && mv -f "$out/$IMG_NAME.img.xz.part" "$out/$IMG_NAME.img.xz"
rm -f "$RAW"
echo "IMAGE_SHA256=$(sha256_file "$out/$IMG_NAME.img.xz")  $IMG_NAME.img.xz" >> "$MANIFEST"
chown "${SUDO_UID:-0}:${SUDO_GID:-0}" "$out/$IMG_NAME.img.xz" "$MANIFEST" 2>/dev/null || true
log "Image: $out/$IMG_NAME.img.xz ($(sha256_file "$out/$IMG_NAME.img.xz" | cut -c1-12)); manifest $MANIFEST"
echo "$MANIFEST"
