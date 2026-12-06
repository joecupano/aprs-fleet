#!/usr/bin/env bash
# Pi image inputs, built on the workstation: the station publishes only its
# public identity (station/install.sh), workstation/image.sh pins Greengrass and
# assembles the bundle, workstation/image/build-pi-gen.sh consumes it. No network: curl and
# scp are stand-ins.
source "$(dirname "$0")/lib.sh"
W="$REPO/workstation/image.sh"
SENV="$REPO/tests/fixtures/station.env"
DEB=aws-greengrass-lite_2.2.0_arm64.deb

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
  echo "fake deb" > "$T/web/$DEB"
}
# a pinned lock + cache, as `pin-greengrass` leaves them (the real CA fingerprint can't be faked)
pinned() {
  local L="$FLEET_STATE_DIR/image/greengrass" C="$FLEET_STATE_DIR/build/image/greengrass"
  mkdir -p "$L" "$C"; cp "$T/web/$DEB" "$C/"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout /dev/null \
    -subj "/CN=stand-in root" -days 2 -out "$C/AmazonRootCA1.pem" 2>/dev/null
  cat > "$L/artifacts.lock" <<EOF
GREENGRASS_LITE_VERSION=2.2.0
GREENGRASS_LITE_PACKAGE=aws-greengrass-lite
GREENGRASS_LITE_DEB=$DEB
GREENGRASS_LITE_SHA256=$(sha256sum "$C/$DEB" | cut -c1-64)
GREENGRASS_LITE_URL=https://example.invalid/$DEB
AMAZON_ROOT_CA1_SHA256=$(sha256sum "$C/AmazonRootCA1.pem" | cut -c1-64)
EOF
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

test_bundle_from_station_feeds_pigen() {
  img_env; pinned; station_public
  mkdir -p "$T/remote/etc/iot-fleet"; cp -r "$PUB" "$T/remote/etc/iot-fleet/"
  (cd "$T" && run_ok "$W" bundle --station admin@station.example) || exit 1
  assert_eq "$(grep -c . "$T/scp.log")" 4
  grep -qx 'scp admin@station.example:/etc/iot-fleet/public/station-key.pub' "$T/scp.log"
  local B="$T/edge-image-bundle.tar"; assert_file "$B"
  assert_eq "$(bundle_list "$B")" "bundle/ bundle/SHA256SUMS bundle/greengrass/ bundle/greengrass/AmazonRootCA1.pem bundle/greengrass/artifacts.lock bundle/greengrass/$DEB bundle/host-prep.sh bundle/station-ca.pem bundle/station-key.pub bundle/station.conf "
  mkdir "$T/x"; tar -C "$T/x" -xf "$B"; (cd "$T/x/bundle" && sha256sum --quiet -c SHA256SUMS) || fail "bundle checksums"
  cmp -s "$T/x/bundle/station-key.pub" "$PUB/station-key.pub" || fail "station key not from the station"
  cmp -s "$T/x/bundle/host-prep.sh" "$REPO/edge/host-prep.sh" || fail "host-prep.sh not from this checkout"
  ! tar -xOf "$B" | grep -q "PRIVATE KEY" || fail "private key in bundle"
  assert_no_file "$T/curl.log"   # cache was valid: nothing downloaded
  # the pi-gen wrapper accepts it
  local G="$T/pi-gen-src"; mkdir -p "$G/stage2"; echo x > "$G/stage2/00-run.sh"
  git -C "$G" init -q; git -C "$G" -c user.email=t@example -c user.name=t add -A
  git -C "$G" -c user.email=t@example -c user.name=t commit -qm init; git -C "$G" tag v-test
  PIGEN_REF=v-test PIGEN_URL="$G" run_ok "$REPO/workstation/image/build-pi-gen.sh" --bundle "$B" --prepare-only
  grep -qx "STATION_KEY_FP=$(ssh-keygen -lf "$PUB/station-key.pub" | awk '{print $2}')" "$(tail -1 <<<"$OUT")"
}

test_bundle_refuses_baseline_mismatch_unless_allowed() {
  img_env; pinned; station_public; copy_public "$T/pub"
  echo "$(printf '0%.0s' {1..64})  host-prep.sh" > "$T/pub/host-prep.sha256"
  run_fail "$W" bundle --from "$T/pub" --out "$T/b.tar"
  assert_contains "$OUT" "differs from the management station's"
  assert_no_file "$T/b.tar"
  run_ok "$W" bundle --from "$T/pub" --out "$T/b.tar" --allow-baseline-mismatch
  assert_contains "$OUT" "baseline 'outdated'"; assert_file "$T/b.tar"
}

test_bundle_rejects_bad_station_files() {
  img_env; pinned; station_public
  copy_public "$T/p1"; ssh-keygen -q -t ed25519 -N '' -f "$T/k"; cp "$T/k" "$T/p1/station-key.pub"
  run_fail "$W" bundle --from "$T/p1" --out "$T/b.tar"; assert_contains "$OUT" "private key material"
  copy_public "$T/p2"; ssh-keygen -q -t rsa -b 2048 -N '' -f "$T/r"; cp "$T/r.pub" "$T/p2/station-key.pub"
  run_fail "$W" bundle --from "$T/p2" --out "$T/b.tar"; assert_contains "$OUT" "not an ssh-ed25519"
  copy_public "$T/p3"; echo junk > "$T/p3/station-ca.pem"
  run_fail "$W" bundle --from "$T/p3" --out "$T/b.tar"; assert_contains "$OUT" "not a single PEM certificate"
  copy_public "$T/p4"; echo 'STATION_HOST=$(reboot)' > "$T/p4/station.conf"
  run_fail "$W" bundle --from "$T/p4" --out "$T/b.tar"; assert_contains "$OUT" "station.conf"
  copy_public "$T/p5"; rm "$T/p5/host-prep.sha256"
  run_fail "$W" bundle --from "$T/p5" --out "$T/b.tar"; assert_contains "$OUT" "host-prep.sha256 missing"
  assert_no_file "$T/b.tar"
}

test_bundle_needs_a_pin_and_redownloads_checked_deb() {
  img_env; station_public; copy_public "$T/pub"
  run_fail "$W" bundle --from "$T/pub" --out "$T/b.tar"; assert_contains "$OUT" "pin Greengrass nucleus lite first"
  pinned; rm "$FLEET_STATE_DIR/build/image/greengrass/$DEB"
  run_ok "$W" bundle --from "$T/pub" --out "$T/b.tar"
  grep -qx "curl https://example.invalid/$DEB" "$T/curl.log"
  # a download that doesn't match the pin is refused and not kept
  rm "$FLEET_STATE_DIR/build/image/greengrass/$DEB"; echo tampered > "$T/web/$DEB"
  run_fail "$W" bundle --from "$T/pub" --out "$T/c.tar"
  assert_contains "$OUT" "does not match sha256"
  assert_no_file "$FLEET_STATE_DIR/build/image/greengrass/$DEB"; assert_no_file "$T/c.tar"
}

test_pin_validates_inputs_and_download() {
  img_env
  run_fail "$W" pin-greengrass 2.2 "https://example.invalid/$DEB" "$(printf 'a%.0s' {1..64})"; assert_contains "$OUT" "X.Y.Z"
  run_fail "$W" pin-greengrass 2.2.0 "http://example.invalid/$DEB" "$(printf 'a%.0s' {1..64})"; assert_contains "$OUT" "https URL"
  run_fail "$W" pin-greengrass 2.2.0 "https://example.invalid/$DEB" ABC; assert_contains "$OUT" "64 lowercase hex"
  run_fail "$W" pin-greengrass 2.2.0 "https://example.invalid/$DEB" "$(printf 'a%.0s' {1..64})"
  assert_contains "$OUT" "does not match sha256"
  assert_no_file "$FLEET_STATE_DIR/image/greengrass/artifacts.lock"
}

test_image_steps_refuse_to_run_on_the_management_station() {
  img_env; touch "$T/station.env"; export FLEET_STATION_ENV_MARKER="$T/station.env"
  run_fail "$W" bundle --from "$T"; assert_contains "$OUT" "not on the management station"
  run_fail "$W" pin-greengrass 2.2.0 "https://example.invalid/$DEB" "$(printf 'a%.0s' {1..64})"; assert_contains "$OUT" "not on the management station"
  PIGEN_REF=v run_fail "$REPO/workstation/image/build-pi-gen.sh" --bundle x; assert_contains "$OUT" "not on the management station"
}

test_iotctl_has_no_image_command() {
  ! grep -qE '^\s*image\)' "$REPO/mgt-station/iotctl" || fail "iotctl still dispatches 'image'"
  assert_no_file "$REPO/mgt-station/ops/image.sh"
}

run_tests
