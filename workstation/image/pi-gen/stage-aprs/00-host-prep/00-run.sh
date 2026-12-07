#!/bin/bash -e
set -euo pipefail
# pi-gen substage: apply the APRS host baseline inside the image chroot (the
# same edge/host-prep.sh the patch workflow maintains). files/ holds the
# image bundle (workstation/image.sh bundle), unpacked by workstation/image/build-pi-gen.sh.
install -d -m 0700 "${ROOTFS_DIR}/root/aprs-build"
cp -r files/. "${ROOTFS_DIR}/root/aprs-build/"
on_chroot <<'EOF'
set -e
cd /root/aprs-build
bash host-prep.sh apply --image --platform rpi --station-conf station.conf --station-ca station-ca.pem \
  --station-key station-key.pub --greengrass greengrass
EOF
install -d -m 0755 "${ROOTFS_DIR}/etc/iot-fleet"
install -m 0644 files/image-release "${ROOTFS_DIR}/etc/iot-fleet/image-release"
rm -rf "${ROOTFS_DIR}/root/aprs-build"
# Per-device identity must never be baked into the image; the one-time
# enrollment token is written to each card's boot partition after flashing.
rm -f "${ROOTFS_DIR}"/etc/ssh/ssh_host_*
: > "${ROOTFS_DIR}/etc/machine-id"
