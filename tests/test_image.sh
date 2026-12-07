#!/usr/bin/env bash
# Edge image inputs and build, on the workstation: the station publishes only its
# public identity (mgt-station/install.sh); workstation/image.sh pins the Ubuntu
# base images and Greengrass per architecture and assembles a bundle per
# platform; workstation/image/build-image.sh checks it all and applies the
# baseline into the image root. No network, no loop devices: curl and scp are
# stand-ins, and the chroot is a stand-in that applies into a plain directory.
source "$(dirname "$0")/lib.sh"
W="$REPO/workstation/image.sh"
BI="$REPO/workstation/image/build-image.sh"
SENV="$REPO/tests/fixtures/station.env"
RPI_IMG=ubuntu-24.04.3-preinstalled-server-arm64+raspi.img.xz
NUC_IMG=noble-server-cloudimg-amd64.img

img_env() {
  export FLEET_STATION_ENV_MARKER="$T/not-a-station"
  mkdir -p "$T/bin" "$T/web"
  # curl -fsSL <url> -o <out>: serve $T/web/<basename url>
  cat > "$T/bin/curl" <<'EOF'
#!/bin/bash
url="" out=""; while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift 2 ;; -*) shift ;; *) url="$1"; shift ;; esac; done
echo "curl $url" >> "$T/curl.log"; cp "$T/web/$(basename "$url")" "$out"
EOF
  # scp -q host:/path ... dir: copy from $T/remote/path
  cat > "$T/bin/scp" <<'EOF'
#!/bin/bash
args=(); for a in "$@"; do [ "$a" = -q ] || args+=("$a"); done
dest="${args[-1]}"; unset 'args[-1]'
for s in "${args[@]}"; do echo "scp $s" >> "$T/scp.log"; cp "$T/remote/${s#*:}" "$dest/" || exit 1; done
EOF
  chmod +x "$T/bin/"*; export PATH="$T/bin:$PATH" T
  mkdeb arm64; mkdeb amd64
}
mkdeb() {   # a real (tiny) .deb with the given Architecture
  local d="$T/deb-$1"; mkdir -p "$d/DEBIAN"
  printf 'Package: aws-greengrass-lite\nVersion: 2.2.0\nArchitecture: %s\nMaintainer: t <t@example>\nDescription: stand-in\n' "$1" > "$d/DEBIAN/control"
  dpkg-deb --build -Zgzip "$d" "$T/web/aws-greengrass-lite_2.2.0_$1.deb" >/dev/null
}
deb() { echo "aws-greengrass-lite_2.2.0_$1.deb"; }
# a pinned lock + cache for both architectures, as pin-greengrass leaves them
pinned() {
  local L="$FLEET_STATE_DIR/image/greengrass" C="$FLEET_STATE_DIR/build/image/greengrass" a A
  mkdir -p "$L" "$C"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout /dev/null \
    -subj "/CN=stand-in root" -days 2 -out "$C/AmazonRootCA1.pem" 2>/dev/null
  echo "AMAZON_ROOT_CA1_SHA256=$(sha256sum "$C/AmazonRootCA1.pem" | cut -c1-64)" > "$L/artifacts.lock"
  for a in arm64 amd64; do
    A="$(tr a-z A-Z <<<"$a")"; cp "$T/web/$(deb $a)" "$C/"
    cat >> "$L/artifacts.lock" <<EOF
${A}_GREENGRASS_LITE_VERSION=2.2.0
${A}_GREENGRASS_LITE_PACKAGE=aws-greengrass-lite
${A}_GREENGRASS_LITE_DEB=$(deb $a)
${A}_GREENGRASS_LITE_SHA256=$(sha256sum "$C/$(deb $a)" | cut -c1-64)
${A}_GREENGRASS_LITE_URL=https://example.invalid/$(deb $a)
EOF
  done
}
# a real station install into a fake root; its public directory is what the workstation fetches
station_public() {
  export FLEET_SKIP_SYSTEM=1 STATION_ROOT="$T/sroot" FLEET_SYSRUN_LOG="$T/sysrun.log"
  mkdir -p "$T/sroot/etc/nginx"; : > "$FLEET_SYSRUN_LOG"
  printf 'root:x:0:\n' > "$T/sroot/etc/group"; printf 'root:x:0:0::/root:/bin/bash\n' > "$T/sroot/etc/passwd"
  printf 'events {}\nhttp {}\n' > "$T/sroot/etc/nginx/nginx.conf"
  "$REPO/mgt-station/install.sh" --env "$SENV" > "$T/install.out" 2>&1 || fail "install failed: $(cat "$T/install.out")"
  unset FLEET_SKIP_SYSTEM STATION_ROOT
  PUB="$T/sroot/etc/iot-fleet/public"
}
copy_public() { mkdir -p "$1"; cp "$PUB"/* "$1/"; }
bundle_list() { tar -tf "$1" | LC_ALL=C sort | tr '\n' ' '; }
mkbundle() {   # mkbundle <platform> <out>
  copy_public "$T/pub"; run_ok "$W" bundle --platform "$1" --from "$T/pub" --out "$2"
}
# Ubuntu-style release directory: image + SHA256SUMS signed by a test key
signed_release() {   # signed_release <image file>
  export GNUPGHOME="$T/gnupg"; mkdir -p -m 0700 "$GNUPGHOME"
  if [ ! -s "$T/keyring.gpg" ]; then
    gpg --batch --quiet --passphrase '' --quick-gen-key 'Test cdimage <t@example>' ed25519 sign never 2>/dev/null
    gpg --batch --quiet --export > "$T/keyring.gpg"
  fi
  export FLEET_UBUNTU_KEYRING="$T/keyring.gpg"
  echo "image $1" > "$T/web/$1"
  (cd "$T/web" && sha256sum "$1" > SHA256SUMS && echo "0000000000000000000000000000000000000000000000000000000000000000 *other.iso" >> SHA256SUMS)
  gpg --batch --quiet --yes --detach-sign -o "$T/web/SHA256SUMS.gpg" "$T/web/SHA256SUMS"
}

test_station_publishes_only_public_identity() {
  img_env; station_public
  assert_eq "$(stat -c %a "$PUB")" 755
  assert_eq "$(ls "$PUB" | tr '\n' ' ')" "host-prep.sha256 station-ca.pem station-key.pub station.conf "
  for f in "$PUB"/*; do assert_eq "$(stat -c %a "$f")" 644 "($f)"; done
  cmp -s "$PUB/station-ca.pem" "$T/sroot/etc/iot-fleet/station-ca.pem" || fail "published CA differs"
  cmp -s "$PUB/station-key.pub" "$T/sroot/var/lib/iot-fleet/ssh/id_ed25519.pub" || fail "published key differs"
  grep -qx 'STATION_HOST=iot-mgmt.example.net' "$PUB/station.conf"
  assert_eq "$(cat "$PUB/host-prep.sha256")" "$(cd "$REPO/edge" && sha256sum host-prep.sh)"
  ! grep -rq "PRIVATE KEY" "$PUB" || fail "private key published"
}

test_bundle_per_platform_carries_only_its_architecture() {
  img_env; pinned; station_public
  mkdir -p "$T/remote/etc/iot-fleet"; cp -r "$PUB" "$T/remote/etc/iot-fleet/"
  (cd "$T" && run_ok "$W" bundle --platform rpi --station admin@station.example) || exit 1
  assert_eq "$(grep -c . "$T/scp.log")" 4
  grep -qx 'scp admin@station.example:/etc/iot-fleet/public/station-key.pub' "$T/scp.log"
  local B="$T/edge-image-bundle-rpi.tar"; assert_file "$B"
  assert_eq "$(bundle_list "$B")" "bundle/ bundle/SHA256SUMS bundle/greengrass/ bundle/greengrass/AmazonRootCA1.pem bundle/greengrass/artifacts.lock bundle/greengrass/$(deb arm64) bundle/host-prep.sh bundle/platform bundle/station-ca.pem bundle/station-key.pub bundle/station.conf "
  mkdir "$T/x"; tar -C "$T/x" -xf "$B"; (cd "$T/x/bundle" && sha256sum --quiet -c SHA256SUMS) || fail "bundle checksums"
  assert_eq "$(cat "$T/x/bundle/platform")" rpi
  # the device-side lock is single-arch, in the format host-prep.sh reads
  local L="$T/x/bundle/greengrass/artifacts.lock"
  grep -qx "GREENGRASS_LITE_DEB=$(deb arm64)" "$L"; grep -qx 'GREENGRASS_LITE_ARCH=arm64' "$L"
  ! grep -q 'AMD64\|ARM64_' "$L" || fail "other architecture in the device lock"
  cmp -s "$T/x/bundle/station-key.pub" "$PUB/station-key.pub" || fail "station key not from the station"
  cmp -s "$T/x/bundle/host-prep.sh" "$REPO/edge/host-prep.sh" || fail "host-prep.sh not from this checkout"
  ! tar -xOf "$B" | grep -q "PRIVATE KEY" || fail "private key in bundle"
  assert_no_file "$T/curl.log"   # cache was valid: nothing downloaded
  mkbundle nuc "$T/nuc.tar"
  assert_contains "$(bundle_list "$T/nuc.tar")" "bundle/greengrass/$(deb amd64)"
  assert_not_contains "$(bundle_list "$T/nuc.tar")" "$(deb arm64)"
  run_fail "$W" bundle --from "$T/pub" --out "$T/z.tar"
  assert_contains "$OUT" "--platform rpi|nuc is required"
}

test_bundle_refuses_baseline_mismatch_unless_allowed() {
  img_env; pinned; station_public; copy_public "$T/pub"
  echo "$(printf '0%.0s' {1..64})  host-prep.sh" > "$T/pub/host-prep.sha256"
  run_fail "$W" bundle --platform rpi --from "$T/pub" --out "$T/b.tar"
  assert_contains "$OUT" "differs from the management station's"
  assert_no_file "$T/b.tar"
  run_ok "$W" bundle --platform rpi --from "$T/pub" --out "$T/b.tar" --allow-baseline-mismatch
  assert_contains "$OUT" "until the next Base release (HostUpdate) reaches them"; assert_file "$T/b.tar"
}

test_bundle_rejects_bad_station_files() {
  img_env; pinned; station_public
  copy_public "$T/p1"; ssh-keygen -q -t ed25519 -N '' -f "$T/k"; cp "$T/k" "$T/p1/station-key.pub"
  run_fail "$W" bundle --platform rpi --from "$T/p1" --out "$T/b.tar"; assert_contains "$OUT" "private key material"
  copy_public "$T/p2"; ssh-keygen -q -t rsa -b 2048 -N '' -f "$T/r"; cp "$T/r.pub" "$T/p2/station-key.pub"
  run_fail "$W" bundle --platform rpi --from "$T/p2" --out "$T/b.tar"; assert_contains "$OUT" "not an ssh-ed25519"
  copy_public "$T/p3"; echo junk > "$T/p3/station-ca.pem"
  run_fail "$W" bundle --platform rpi --from "$T/p3" --out "$T/b.tar"; assert_contains "$OUT" "not a single PEM certificate"
  copy_public "$T/p4"; echo 'STATION_HOST=$(reboot)' > "$T/p4/station.conf"
  run_fail "$W" bundle --platform rpi --from "$T/p4" --out "$T/b.tar"; assert_contains "$OUT" "station.conf"
  copy_public "$T/p5"; rm "$T/p5/host-prep.sha256"
  run_fail "$W" bundle --platform rpi --from "$T/p5" --out "$T/b.tar"; assert_contains "$OUT" "host-prep.sha256 missing"
  assert_no_file "$T/b.tar"
}

test_bundle_needs_a_pin_and_redownloads_checked_deb() {
  img_env; station_public; copy_public "$T/pub"
  run_fail "$W" bundle --platform nuc --from "$T/pub" --out "$T/b.tar"; assert_contains "$OUT" "pin-greengrass --arch amd64"
  pinned; rm "$FLEET_STATE_DIR/build/image/greengrass/$(deb amd64)"
  run_ok "$W" bundle --platform nuc --from "$T/pub" --out "$T/b.tar"
  grep -qx "curl https://example.invalid/$(deb amd64)" "$T/curl.log"
  # a download that doesn't match the pin is refused and not kept
  rm "$FLEET_STATE_DIR/build/image/greengrass/$(deb amd64)"; echo tampered > "$T/web/$(deb amd64)"
  run_fail "$W" bundle --platform nuc --from "$T/pub" --out "$T/c.tar"
  assert_contains "$OUT" "does not match sha256"
  assert_no_file "$FLEET_STATE_DIR/build/image/greengrass/$(deb amd64)"; assert_no_file "$T/c.tar"
}

test_pin_greengrass_validates_inputs_and_architecture() {
  img_env
  local sha; sha="$(sha256sum "$T/web/$(deb arm64)" | cut -c1-64)"
  run_fail "$W" pin-greengrass 2.2.0 "https://example.invalid/$(deb arm64)" "$sha"; assert_contains "$OUT" "--arch"
  run_fail "$W" pin-greengrass --arch armhf 2.2.0 "https://example.invalid/$(deb arm64)" "$sha"; assert_contains "$OUT" "arm64 (Pi) or amd64 (NUC)"
  run_fail "$W" pin-greengrass --arch arm64 2.2 "https://example.invalid/$(deb arm64)" "$sha"; assert_contains "$OUT" "X.Y.Z"
  run_fail "$W" pin-greengrass --arch arm64 2.2.0 "http://example.invalid/$(deb arm64)" "$sha"; assert_contains "$OUT" "https URL"
  run_fail "$W" pin-greengrass --arch arm64 2.2.0 "https://example.invalid/$(deb arm64)" ABC; assert_contains "$OUT" "64 lowercase hex"
  run_fail "$W" pin-greengrass --arch arm64 2.2.0 "https://example.invalid/$(deb arm64)" "$(printf 'a%.0s' {1..64})"
  assert_contains "$OUT" "does not match sha256"
  # the right file, but for the other architecture
  run_fail "$W" pin-greengrass --arch amd64 2.2.0 "https://example.invalid/$(deb arm64)" "$sha"
  assert_contains "$OUT" "is not an amd64 package"
  assert_no_file "$FLEET_STATE_DIR/image/greengrass/artifacts.lock"
}

test_pin_base_checks_ubuntu_signature() {
  img_env; signed_release "$RPI_IMG"
  local sha L="$FLEET_STATE_DIR/image/base-images.lock" U="https://cdimage.example/24.04.3/release"
  sha="$(sha256sum "$T/web/$RPI_IMG" | cut -c1-64)"
  run_fail "$W" pin-base rpi "$U/ubuntu-22.04-preinstalled-server-arm64+raspi.img.xz" "$sha"
  assert_contains "$OUT" "Ubuntu 24.04 preinstalled server image for Raspberry Pi"
  run_fail "$W" pin-base nuc "$U/$RPI_IMG" "$sha"; assert_contains "$OUT" "amd64 server cloud image"
  run_fail "$W" pin-base rpi "$U/$RPI_IMG" "$(printf 'b%.0s' {1..64})"
  assert_contains "$OUT" "does not list $RPI_IMG with sha256"
  run_ok "$W" pin-base rpi "$U/$RPI_IMG" "$sha"
  grep -qx "RPI_BASE_SHA256=$sha" "$L"; grep -qx "RPI_BASE_FILE=$RPI_IMG" "$L"
  assert_file "$FLEET_STATE_DIR/build/image/base/$RPI_IMG"
  # a SHA256SUMS that is not signed by the trusted key is refused
  (cd "$T/web" && echo "$sha *$RPI_IMG" > SHA256SUMS)       # signature no longer matches
  run_fail "$W" pin-base rpi "$U/$RPI_IMG" "$sha"
  assert_contains "$OUT" "signature does not verify"
  # pinning the other platform keeps this one
  signed_release "$NUC_IMG"
  run_ok "$W" pin-base nuc "https://cloud-images.example/noble/current/$NUC_IMG" "$(sha256sum "$T/web/$NUC_IMG" | cut -c1-64)"
  grep -qx "RPI_BASE_SHA256=$sha" "$L"; grep -q "^NUC_BASE_SHA256=" "$L"
}

# build-image: everything up to the loop mounts, then the in-root steps with a stand-in chroot
build_env() {   # build_env <platform>: a pinned base image and a bundle
  img_env; pinned; station_public
  local P; P="$(tr a-z A-Z <<<"$1")"
  mkdir -p "$FLEET_STATE_DIR/image" "$FLEET_STATE_DIR/build/image/base"
  echo "base $1" > "$FLEET_STATE_DIR/build/image/base/base-$1.img"
  printf '%s_BASE_URL=https://example.invalid/base-%s.img\n%s_BASE_FILE=base-%s.img\n%s_BASE_SHA256=%s\n' \
    "$P" "$1" "$P" "$1" "$P" "$(sha256sum "$FLEET_STATE_DIR/build/image/base/base-$1.img" | cut -c1-64)" > "$FLEET_STATE_DIR/image/base-images.lock"
  mkbundle "$1" "$T/b-$1.tar"
}
fake_rootfs() {   # an Ubuntu 24.04 root, as the base image would provide
  local R="$1"; mkdir -p "$R/etc/ssh" "$R/var/log" "$R/var/lib/apt/lists"
  printf 'ID=ubuntu\nVERSION_ID="24.04"\n' > "$R/etc/os-release"
  printf 'root:x:0:0::/root:/bin/bash\nggc_user:x:998:998::/nonexistent:/usr/sbin/nologin\n' > "$R/etc/passwd"
  echo key > "$R/etc/ssh/ssh_host_ed25519_key"; echo id > "$R/etc/machine-id"; echo log > "$R/var/log/syslog"
  echo list > "$R/var/lib/apt/lists/x"; ln -s ../run/systemd/resolve/stub-resolv.conf "$R/etc/resolv.conf"
  cat > "$T/chroot" <<'EOF'
#!/bin/bash
# stand-in for chroot: run the image's apply script against the directory, system actions logged
FLEET_HOST_ROOT="$1" FLEET_SKIP_SYSTEM=1 bash "$1$2"
EOF
  chmod +x "$T/chroot"; export FLEET_IMAGE_CHROOT="$T/chroot"
}

test_build_prepare_only_checks_inputs_and_writes_manifest() {
  build_env rpi
  run_ok "$BI" --platform rpi --bundle "$T/b-rpi.tar" --prepare-only
  local m; m="$(tail -1 <<<"$OUT")"; assert_file "$m"
  grep -qx 'PLATFORM=rpi' "$m"; grep -qx 'BASE_IMAGE=base-rpi.img' "$m"
  grep -qx "HOST_PREP_SHA256=$(sha256sum "$REPO/edge/host-prep.sh" | cut -c1-64)" "$m"
  grep -qx "STATION_KEY_FP=$(ssh-keygen -lf "$PUB/station-key.pub" | awk '{print $2}')" "$m"
  grep -qx "GREENGRASS_LITE_VERSION=2.2.0" "$m"
  # wrong platform, tampered bundle, extra file, missing or changed base image
  run_fail "$BI" --platform nuc --bundle "$T/b-rpi.tar" --prepare-only; assert_contains "$OUT" "bundle is for platform rpi, not nuc"
  mkdir "$T/t"; tar -C "$T/t" -xf "$T/b-rpi.tar"
  echo x >> "$T/t/bundle/station.conf"; tar -C "$T/t" -cf "$T/bad.tar" bundle
  run_fail "$BI" --platform rpi --bundle "$T/bad.tar" --prepare-only; assert_contains "$OUT" "checksums do not match"
  tar -C "$T/t" -xf "$T/b-rpi.tar"; echo x > "$T/t/bundle/extra.sh"; tar -C "$T/t" -cf "$T/extra.tar" bundle
  run_fail "$BI" --platform rpi --bundle "$T/extra.tar" --prepare-only; assert_contains "$OUT" "not covered by SHA256SUMS: extra.sh"
  echo changed > "$FLEET_STATE_DIR/build/image/base/base-rpi.img"; echo changed > "$T/web/base-rpi.img"
  run_fail "$BI" --platform rpi --bundle "$T/b-rpi.tar" --prepare-only; assert_contains "$OUT" "does not match the pinned sha256"
  rm "$FLEET_STATE_DIR/image/base-images.lock"
  run_fail "$BI" --platform rpi --bundle "$T/b-rpi.tar" --prepare-only; assert_contains "$OUT" "pin the base images first"
}

test_build_applies_baseline_into_root_and_strips_identity() {
  local p
  for p in rpi nuc; do
    build_env "$p"; local R="$T/rootfs-$p"; fake_rootfs "$R"
    run_ok "$BI" --platform "$p" --bundle "$T/b-$p.tar" --rootfs "$R"
    assert_eq "$(cat "$R/etc/iot-fleet/platform")" "$p"
    assert_file "$R/home/iot-admin/.ssh/authorized_keys"
    assert_file "$R/etc/iot-fleet/firewall.nft"
    grep -qx "PLATFORM=$p" "$R/etc/iot-fleet/image-release"
    grep -q "GREENGRASS_LITE_ARCH=$( [ "$p" = rpi ] && echo arm64 || echo amd64)" "$R/etc/iot-fleet/artifacts.lock"
    # nothing per-device or build-time left behind
    assert_no_file "$R/etc/ssh/ssh_host_ed25519_key"
    assert_eq "$(stat -c %s "$R/etc/machine-id")" 0
    assert_eq "$(stat -c %s "$R/var/log/syslog")" 0
    assert_no_file "$R/var/lib/apt/lists/x"
    assert_no_file "$R/root/iot-build"; assert_no_file "$R/usr/sbin/policy-rc.d"
    [ ! -L "$R/etc/resolv.conf" ] && ! grep -q nameserver "$R/etc/resolv.conf" || fail "workstation resolver left in the image"
    ! grep -rq "PRIVATE KEY" "$R" || fail "private key material in the image"
    rm -rf "$FLEET_STATE_DIR/build" "$FLEET_STATE_DIR/image" "$T/pub" "$T/sroot"
  done
}

test_build_refuses_non_ubuntu_root_and_needs_root_for_images() {
  build_env rpi; local R="$T/rootfs"; fake_rootfs "$R"
  printf 'ID=debian\nVERSION_ID="12"\n' > "$R/etc/os-release"
  run_fail "$BI" --platform rpi --bundle "$T/b-rpi.tar" --rootfs "$R"
  assert_contains "$OUT" "is not Ubuntu 24.04"
  assert_no_file "$R/root/iot-build"
  if [ "$(id -u)" != 0 ]; then
    run_fail "$BI" --platform rpi --bundle "$T/b-rpi.tar"
    assert_contains "$OUT" "needs root"
  fi
  run_fail "$BI" --platform pi --bundle "$T/b-rpi.tar" --prepare-only; assert_contains "$OUT" "--platform rpi|nuc"
  run_fail "$BI" --platform rpi --bundle "$T/b-rpi.tar" --size 2G --prepare-only; assert_contains "$OUT" "4G..64G"
}

# HostUpdate: the workstation builds nucleus-<arch>.zip from the image pin, and the
# component's apply script on the device accepts exactly that (test mode: system
# commands are logged, not run).
hostupdate_env() {
  img_env; pinned
  cp -r "$REPO/mgt-station/services" "$T/svc"; export FLEET_SERVICES_DIR="$T/svc"
  HU="$T/svc/base/components/com.ne2z.platform.HostUpdate"
  export FLEET_SKIP_SYSTEM=1 FLEET_SYSRUN_LOG="$T/sysrun.log" FLEET_DEVICE_STATE="$T/dev" FLEET_REBOOT_FLAG="$T/reboot-required"
}
apply_hu() { run_ok bash "$HU/apply-host-update.sh" "$HU" "$HU/nucleus-$1.zip" "$2" "$3"; }
hu_state() { sed -n "s/^$1=//p" "$T/dev/host-update.state"; }

test_hostupdate_artifact_is_deterministic_and_single_arch() {
  hostupdate_env
  run_ok "$W" hostupdate-artifact
  local a z
  for a in aarch64 x86_64; do
    z="$HU/nucleus-$a.zip"; assert_file "$z"
    assert_eq "$(python3 -I -c 'import sys,zipfile; print(" ".join(sorted(zipfile.ZipFile(sys.argv[1]).namelist())))' "$z")" \
      "AmazonRootCA1.pem artifacts.lock $(deb "$( [ $a = aarch64 ] && echo arm64 || echo amd64)")"
  done
  python3 -I -c 'import sys,zipfile; sys.stdout.write(zipfile.ZipFile(sys.argv[1]).read("artifacts.lock").decode())' "$HU/nucleus-aarch64.zip" > "$T/l"
  grep -qx 'GREENGRASS_LITE_ARCH=arm64' "$T/l"; ! grep -q 'AMD64\|ARM64_' "$T/l" || fail "other architecture in the lock"
  local s1; s1="$(sha256sum "$HU/nucleus-x86_64.zip")"
  run_ok "$W" hostupdate-artifact
  assert_eq "$(sha256sum "$HU/nucleus-x86_64.zip")" "$s1"
  # the recipe now passes the publish check
  run_ok python3 -I "$REPO/mgt-station/lib/fleetlib.py" check-recipe --dir "$HU" --component com.ne2z.platform.HostUpdate --version 1.0.0
}

test_apply_host_update_baseline_snapshot_and_staged_nucleus() {
  hostupdate_env
  run_ok "$W" hostupdate-artifact
  FLEET_FAKE_NUCLEUS_VERSION=2.1.0 apply_hu aarch64 20261201T000000Z b1
  grep -qx "bash $HU/host-prep.sh apply" "$T/sysrun.log"
  grep -q "^apt-get .*Dir::State::Lists=$T/dev/apt-snapshot-lists .*Acquire::https::Proxy=DIRECT .* -q update$" "$T/sysrun.log"
  grep -q '^apt-get .* upgrade --with-new-pkgs$' "$T/sysrun.log"
  ! grep -v '^apt-get\|^bash ' "$T/sysrun.log" | grep -q . || fail "unexpected system command: $(cat "$T/sysrun.log")"
  assert_eq "$(hu_state RESULT) $(hu_state RELEASE) $(hu_state SNAPSHOT)" "ok b1 20261201T000000Z"
  assert_eq "$(hu_state HOST_PREP_SHA256)" "$(sha256sum "$REPO/edge/host-prep.sh" | cut -c1-64)"
  # installed 2.1.0, zip pins 2.2.0: staged for the next boot, reboot required
  assert_eq "$(hu_state NUCLEUS_STAGED) $(hu_state REBOOT_REQUIRED)" "2.2.0 yes"
  grep -qx 'GREENGRASS_LITE_VERSION=2.2.0' "$T/dev/nucleus/staged/artifacts.lock"
  assert_file "$T/dev/nucleus/staged/$(deb arm64)"; assert_file "$T/dev/nucleus/staged/AmazonRootCA1.pem"
  # Greengrass runs it again at every start: same release, nothing redone
  : > "$T/sysrun.log"
  apply_hu aarch64 20261201T000000Z b1
  assert_contains "$OUT" "already applied"
  [ ! -s "$T/sysrun.log" ] || fail "re-applied the same release"
  # a new snapshot with the nucleus already current: nothing staged
  FLEET_FAKE_NUCLEUS_VERSION=2.2.0 apply_hu aarch64 20261215T000000Z b2
  assert_eq "$(hu_state NUCLEUS_STAGED) $(hu_state REBOOT_REQUIRED)" "none no"
  assert_no_file "$T/dev/nucleus/staged"
}

test_apply_host_update_refuses_bad_inputs() {
  hostupdate_env
  run_ok "$W" hostupdate-artifact
  run_fail bash "$HU/apply-host-update.sh" "$HU" "$HU/nucleus-aarch64.zip" "" b1
  assert_contains "$OUT" "set CONFIG_SNAPSHOT in the Base release"
  assert_eq "$(hu_state RESULT)" failed
  run_fail bash "$HU/apply-host-update.sh" "$HU" "$HU/nucleus-aarch64.zip" '20261201T000000Z;reboot' b1
  run_fail bash "$HU/apply-host-update.sh" "$HU" "$HU/nucleus-aarch64.zip" 20261201T000000Z 'B1 x'
  # a zip with anything else in it, or a .deb that does not match its lock
  python3 -I - "$HU/nucleus-aarch64.zip" "$T/evil.zip" "$T/swapped.zip" <<'PY'
import sys, zipfile
src = zipfile.ZipFile(sys.argv[1])
with zipfile.ZipFile(sys.argv[2], "w") as z:
    for n in src.namelist(): z.writestr(n, src.read(n))
    z.writestr("../../etc/cron.d/x", "* * * * * root id\n")
with zipfile.ZipFile(sys.argv[3], "w") as z:
    for n in src.namelist(): z.writestr(n, b"not the pinned package" if n.endswith(".deb") else src.read(n))
PY
  run_fail bash "$HU/apply-host-update.sh" "$HU" "$T/evil.zip" 20261201T000000Z b1
  assert_contains "$OUT" "nucleus zip rejected"
  run_fail bash "$HU/apply-host-update.sh" "$HU" "$T/swapped.zip" 20261201T000000Z b1
  assert_contains "$OUT" "sha256 mismatch"
  [ ! -s "$T/sysrun.log" ] || fail "changed the host before validating its inputs"
}

test_image_steps_refuse_to_run_on_the_management_station() {
  img_env; touch "$T/station.env"; export FLEET_STATION_ENV_MARKER="$T/station.env"
  run_fail "$W" bundle --platform rpi --from "$T"; assert_contains "$OUT" "not on the management station"
  run_fail "$W" pin-greengrass --arch arm64 2.2.0 "https://example.invalid/x.deb" "$(printf 'a%.0s' {1..64})"; assert_contains "$OUT" "not on the management station"
  run_fail "$W" pin-base rpi "https://example.invalid/$RPI_IMG" "$(printf 'a%.0s' {1..64})"; assert_contains "$OUT" "not on the management station"
  run_fail "$BI" --platform rpi --bundle x --prepare-only; assert_contains "$OUT" "not on the management station"
}

test_iotctl_has_no_image_command() {
  ! grep -qE '^\s*image\)' "$REPO/mgt-station/iotctl" || fail "iotctl still dispatches 'image'"
  assert_no_file "$REPO/mgt-station/ops/image.sh"
  assert_no_file "$REPO/workstation/image/build-pi-gen.sh"
}

run_tests
