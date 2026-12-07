#!/usr/bin/env bash
# Self-contained component artifacts: workstation/components/build-artifact.sh,
# the recipe architecture rule in check-recipe, and the APRS Receiver's device
# side (unpack-runtime.py, run-receiver.sh). No network: apt-get and apt-cache
# are stand-ins serving tiny .debs built here; ELF headers are synthesized.
source "$(dirname "$0")/lib.sh"

B="$REPO/workstation/components/build-artifact.sh"
FL="$REPO/mgt-station/lib/fleetlib.py"
RX="$REPO/mgt-station/services/aprs/components/com.ne2z.aprs.Receiver"

# elf <machine number> <file>: a bare ELF64 header (62 = x86-64, 183 = AArch64)
elf() { python3 -I -c 'import struct,sys
h = b"\x7fELF\x02\x01\x01" + b"\0"*9 + struct.pack("<HHIQQQIHHHHHH", 2, int(sys.argv[1]), 1, 0, 0, 0, 0, 64, 0, 0, 0, 0, 0)
open(sys.argv[2], "wb").write(h)' "$1" "$2"; }

# mkdeb <arch> <pkg> <ver> <bin machine or -> [lib]: builds into $T/debs/<arch>/
mkdeb() {
  local a="$1" p="$2" v="$3" m="$4" lib="${5:-}" r="$T/debsrc/$1-$2" t
  t="$( [ "$a" = arm64 ] && echo aarch64-linux-gnu || echo x86_64-linux-gnu )"
  mkdir -p "$r/DEBIAN" "$T/debs/$a"
  printf 'Package: %s\nVersion: %s\nArchitecture: %s\nMaintainer: t <t@t>\nDescription: t\n' "$p" "$v" "$a" > "$r/DEBIAN/control"
  if [ "$m" != - ]; then mkdir -p "$r/usr/bin" "$r/usr/share/$p"; elf "$m" "$r/usr/bin/$p"; echo data > "$r/usr/share/$p/tocalls.txt"; fi
  if [ -n "$lib" ]; then   # a real shared library (has a SONAME), its dev symlink and a SONAME symlink
    mkdir -p "$r/usr/lib/$t"; cp "$lib" "$r/usr/lib/$t/libz.so.1.9.9"
    ln -s libz.so.1.9.9 "$r/usr/lib/$t/libz.so.1"; ln -s libz.so.1 "$r/usr/lib/$t/libz.so"
  fi
  dpkg-deb --root-owner-group -Zgzip -b "$r" "$T/debs/$a/${p}_${v}_$a.deb" >/dev/null
}

art_env() {
  export FLEET_STATION_ENV_MARKER="$T/not-a-station" FLEET_SERVICES_DIR="$T/services"
  export FLEET_UBUNTU_ARCHIVE_KEYRING="$T/keyring.gpg" FAKE_APT="$T/apt"
  echo key > "$T/keyring.gpg"
  C="$T/services/demo/components/com.ne2z.demo.Tool"; mkdir -p "$C" "$T/apt" "$T/bin"
  printf 'ComponentName: com.ne2z.demo.Tool\n' > "$C/recipe.yaml"
  printf '# hand-written\nTOP=tool\nBIN=tool\nZIP=tool\n' > "$C/artifact.lock"
  # apt-get/apt-cache stand-ins: the arch comes from -o APT::Architecture=<arch>
  cat > "$T/bin/apt-get" <<'EOF'
#!/usr/bin/env bash
a=""; args=()
while [ $# -gt 0 ]; do
  case "$1" in -o) [[ "$2" == APT::Architecture=* ]] && a="${2#*=}"; shift 2 ;; -qq|-s|--no-install-recommends) shift ;; *) args+=("$1"); shift ;; esac
done
echo "apt-get $a ${args[*]}" >> "$FAKE_APT/log"
case "${args[0]}" in
  update) exit 0 ;;
  install) cat "$FAKE_APT/inst-$a" ;;
  download) for pv in "${args[@]:1}"; do f="$FAKE_APT/debs/$a/${pv%%=*}_${pv#*=}_$a.deb"; [ -f "$f" ] || { echo "E: Can't find $pv" >&2; exit 100; }; cp "$f" .; done ;;
esac
EOF
  cat > "$T/bin/apt-cache" <<'EOF'
#!/usr/bin/env bash
for x in "$@"; do case "$x" in *=*) pv="$x" ;; esac; done
p="${pv%%=*}"; pr="$(sed -n "s/^$p //p" "$FAKE_APT/priority")"; echo "Package: $p"; echo "Priority: ${pr:-optional}"
EOF
  chmod +x "$T/bin/apt-get" "$T/bin/apt-cache"; export PATH="$T/bin:$PATH"
  local a
  for a in arm64 amd64; do
    printf 'Inst libc6 (2.39-0ubuntu8 Ubuntu:24.04/noble [%s])\nInst libtinfo6 (6.4-2 Ubuntu:24.04/noble [%s])\nInst libtool1 (1.2-1 Ubuntu:24.04/noble [%s])\nInst tool (1.0-1 Ubuntu:24.04/noble [%s])\nConf tool (1.0-1 Ubuntu:24.04/noble [%s])\n' $a $a $a $a $a > "$T/apt/inst-$a"
  done
  printf 'libtinfo6 required\n' > "$T/apt/priority"
}
debs_ok() {   # good packages for both arches, the amd64 library a real SONAME'd one
  mkdeb arm64 tool 1.0-1 183; mkdeb arm64 libtool1 1.2-1 -
  mkdeb amd64 tool 1.0-1 62;  mkdeb amd64 libtool1 1.2-1 - "$(readlink -f "$(ldconfig -p | awk '/libz.so.1 /{print $NF; exit}')")"
  ln -sfn "$T/debs" "$T/apt/debs"
}
zip_list() { python3 -I -c 'import sys,zipfile
for i in zipfile.ZipFile(sys.argv[1]).infolist(): print(i.filename, oct(i.external_attr >> 16), i.date_time[0])' "$1"; }

test_lock_pins_both_arches_without_baseline_or_required_packages() {
  art_env
  run_ok "$B" lock demo com.ne2z.demo.Tool
  assert_eq "$(sed -n 's/^ARM64=//p' "$C/artifact.lock")" "libtool1=1.2-1 tool=1.0-1"
  assert_eq "$(sed -n 's/^AMD64=//p' "$C/artifact.lock")" "libtool1=1.2-1 tool=1.0-1"
  grep -qx '# hand-written' "$C/artifact.lock"; grep -qx 'TOP=tool' "$C/artifact.lock"
  # private apt root, never the workstation's own
  assert_contains "$(cat "$T/apt/log")" "apt-get arm64 update"
  assert_eq "$(ls "$FLEET_STATE_DIR/build/artifacts")" "apt-amd64
apt-arm64"
  # locking again replaces the lines instead of appending
  run_ok "$B" lock demo com.ne2z.demo.Tool
  assert_eq "$(grep -c '^ARM64=' "$C/artifact.lock")" 1
}

test_build_bundles_programs_libraries_by_soname_and_data() {
  art_env; debs_ok
  "$B" lock demo com.ne2z.demo.Tool >/dev/null 2>&1
  run_ok "$B" build demo com.ne2z.demo.Tool
  assert_file "$C/tool-aarch64.zip"; assert_file "$C/tool-x86_64.zip"
  local l; l="$(zip_list "$C/tool-x86_64.zip")"
  assert_eq "$l" "build-info 0o100644 1980
bin/tool 0o100755 1980
lib/libz.so.1 0o100644 1980
share/tool/tocalls.txt 0o100644 1980"
  assert_contains "$(zip_list "$C/tool-aarch64.zip")" "bin/tool 0o100755"
  grep -qx 'ARCH=x86_64' "$C/tool-x86_64.build-info"; grep -qx 'ARCH=aarch64' "$C/tool-aarch64.build-info"
  assert_eq "$(grep -c '^DEB=' "$C/tool-x86_64.build-info")" 2
  # the copy beside the zip is the one inside it
  assert_eq "$(python3 -I -c 'import sys,zipfile; sys.stdout.write(zipfile.ZipFile(sys.argv[1]).read("build-info").decode())' "$C/tool-x86_64.zip")" "$(cat "$C/tool-x86_64.build-info")"
}

test_build_is_reproducible() {
  art_env; debs_ok
  "$B" lock demo com.ne2z.demo.Tool >/dev/null 2>&1
  "$B" build demo com.ne2z.demo.Tool >/dev/null 2>&1 || fail "first build failed"
  local s1; s1="$(sha256sum "$C"/*.zip)"
  sleep 1; touch "$T"/debs/*/*.deb
  "$B" build demo com.ne2z.demo.Tool >/dev/null 2>&1 || fail "second build failed"
  assert_eq "$(sha256sum "$C"/*.zip)" "$s1"
}

test_build_refuses_a_binary_for_the_wrong_architecture() {
  art_env; debs_ok
  mkdeb arm64 tool 1.0-1 62      # an x86-64 program packaged as arm64
  "$B" lock demo com.ne2z.demo.Tool >/dev/null 2>&1
  run_fail "$B" build demo com.ne2z.demo.Tool
  assert_contains "$OUT" "tool for arm64 is not a AArch64 binary"
  assert_no_file "$C/tool-aarch64.zip"
}

test_build_refuses_a_package_of_another_architecture() {
  art_env; debs_ok
  cp "$T/debs/amd64/tool_1.0-1_amd64.deb" "$T/debs/arm64/tool_1.0-1_arm64.deb"
  "$B" lock demo com.ne2z.demo.Tool >/dev/null 2>&1
  run_fail "$B" build demo com.ne2z.demo.Tool
  assert_contains "$OUT" "tool_1.0-1_arm64.deb is not arm64"
}

test_build_needs_a_wellformed_lock() {
  art_env; debs_ok
  run_fail "$B" build demo com.ne2z.demo.Tool
  assert_contains "$OUT" "no ARM64= line: run lock first"
  printf 'ARM64=tool=1.0-1;rm\nAMD64=tool=1.0-1\n' >> "$C/artifact.lock"
  run_fail "$B" build demo com.ne2z.demo.Tool
  assert_contains "$OUT" "malformed package pin"
  printf 'TOP=tool\n' > "$C/artifact.lock"
  run_fail "$B" build demo com.ne2z.demo.Tool
  assert_contains "$OUT" "needs TOP=<packages>, BIN=<programs> and ZIP=<name>"
  run_fail "$B" build demo com.ne2z.demo.Nope
  assert_contains "$OUT" "no component com.ne2z.demo.Nope"
}

test_build_stops_when_a_locked_version_left_the_archive() {
  art_env; debs_ok
  printf 'ARM64=tool=0.9-1\nAMD64=tool=1.0-1\n' >> "$C/artifact.lock"
  run_fail "$B" build demo com.ne2z.demo.Tool
  assert_contains "$OUT" "download failed for arm64"
}

test_build_is_refused_on_the_station() {
  art_env; touch "$T/station.env"; export FLEET_STATION_ENV_MARKER="$T/station.env"
  run_fail "$B" lock demo com.ne2z.demo.Tool
  assert_contains "$OUT" "workstation step"
}

recipe() {  # recipe <dir> <arch> <zip>: a one-manifest recipe for com.ne2z.demo.Tool 1.0.0
  mkdir -p "$1"; : > "$1/$3"
  cat > "$1/recipe.yaml" <<EOF
ComponentName: com.ne2z.demo.Tool
ComponentVersion: "1.0.0"
Manifests:
  - Platform:
      os: linux
      architecture: $2
    Artifacts:
      - URI: s3://ART_BUCKET/com.ne2z.demo.Tool/1.0.0/$3
EOF
}

test_check_recipe_allows_only_aarch64_and_amd64_manifests() {
  recipe "$T/r1" amd64 tool-x86_64.zip
  run_ok python3 -I "$FL" check-recipe --dir "$T/r1" --component com.ne2z.demo.Tool --version 1.0.0
  recipe "$T/r2" x86_64 tool-x86_64.zip
  run_fail python3 -I "$FL" check-recipe --dir "$T/r2" --component com.ne2z.demo.Tool --version 1.0.0
  assert_contains "$OUT" "manifest architecture 'x86_64' is not one of aarch64, amd64"
  recipe "$T/r3" amd64 tool-aarch64.zip
  run_fail python3 -I "$FL" check-recipe --dir "$T/r3" --component com.ne2z.demo.Tool --version 1.0.0
  assert_contains "$OUT" "amd64 manifest ships tool-aarch64.zip (built for aarch64)"
}

test_receiver_recipe_ships_each_artifact_once_per_arch() {
  run_ok python3 -I "$FL" check-recipe --dir "$RX" --component com.ne2z.aprs.Receiver --version 2.0.0
  assert_eq "$OUT" "run-receiver.sh
unpack-runtime.py
receiver-aarch64.zip
receiver-x86_64.zip"
  assert_eq "$(grep -c 'architecture:' "$RX/recipe.yaml")" 2
}

test_committed_receiver_artifacts_match_their_build_info() {
  local a z
  for a in aarch64 x86_64; do
    z="$RX/receiver-$a.zip"
    assert_eq "$(python3 -I -c 'import sys,zipfile; sys.stdout.write(zipfile.ZipFile(sys.argv[1]).read("build-info").decode())' "$z")" "$(cat "$RX/receiver-$a.build-info")"
    grep -qx "ARCH=$a" "$RX/receiver-$a.build-info"
    for b in rtl_fm rtl_test direwolf; do grep -q "^FILE=bin/$b " "$RX/receiver-$a.build-info" || fail "$b missing for $a"; done
    # every pinned package (both arches) is in the build
    for p in $(sed -n "s/^$( [ $a = aarch64 ] && echo ARM64 || echo AMD64)=//p" "$RX/artifact.lock"); do
      grep -q "^DEB=${p%%=*}_" "$RX/receiver-$a.build-info" || fail "$p not in the $a build"
    done
  done
}

minizip() {  # minizip <zip> <name=content>...: a runtime zip with a matching build-info
  python3 -I - "$@" <<'PY'
import hashlib, sys, zipfile
out, entries = sys.argv[1], [a.split("=", 1) for a in sys.argv[2:]]
info = "".join(f"FILE={n} {hashlib.sha256(c.encode()).hexdigest()}\n" for n, c in entries if not n.startswith("!"))
with zipfile.ZipFile(out, "w") as z:
    for n, c in entries:
        z.writestr(n.lstrip("!"), c)
    z.writestr("build-info", info)
PY
}

test_unpack_runtime_installs_and_replaces_atomically() {
  minizip "$T/a.zip" "bin/rtl_fm=#!/bin/sh
echo one" "lib/libx.so.1=x"
  run_ok python3 -I "$RX/unpack-runtime.py" "$T/a.zip" "$T/work/runtime"
  assert_eq "$(stat -c %a "$T/work/runtime/bin/rtl_fm") $(stat -c %a "$T/work/runtime/lib/libx.so.1")" "755 644"
  minizip "$T/b.zip" "bin/rtl_fm=two"
  run_ok python3 -I "$RX/unpack-runtime.py" "$T/b.zip" "$T/work/runtime"
  assert_eq "$(cat "$T/work/runtime/bin/rtl_fm")" "two"
  assert_no_file "$T/work/runtime/lib/libx.so.1"        # replaced, not merged
  assert_eq "$(ls "$T/work")" "runtime"
}

test_unpack_runtime_refuses_tampered_or_escaping_zips_and_keeps_the_old_runtime() {
  minizip "$T/a.zip" "bin/rtl_fm=good"
  python3 -I "$RX/unpack-runtime.py" "$T/a.zip" "$T/work/runtime" >/dev/null
  minizip "$T/bad.zip" "bin/rtl_fm=good"
  python3 -I -c 'import sys,zipfile
z = zipfile.ZipFile(sys.argv[1], "a"); z.writestr("bin/rtl_fm", "evil"); z.close()' "$T/bad.zip" 2>/dev/null
  run_fail python3 -I "$RX/unpack-runtime.py" "$T/bad.zip" "$T/work/runtime"
  assert_contains "$OUT" "does not match build-info"
  assert_eq "$(cat "$T/work/runtime/bin/rtl_fm")" "good"
  minizip "$T/esc.zip" "!../../escape=x"
  run_fail python3 -I "$RX/unpack-runtime.py" "$T/esc.zip" "$T/work/runtime"
  assert_contains "$OUT" "unsafe path"
  assert_no_file "$T/escape"; assert_no_file "$T/work/escape"
  assert_eq "$(cat "$T/work/runtime/bin/rtl_fm")" "good"
}

test_run_receiver_uses_only_the_bundled_runtime() {
  local rt="$T/work/runtime"
  mkdir -p "$rt/bin" "$rt/lib" "$rt/share/direwolf"
  printf '#!/bin/sh\necho "rtl_fm $* LD=$LD_LIBRARY_PATH" >> "%s"\n' "$T/calls" > "$rt/bin/rtl_fm"
  printf '#!/bin/sh\necho "direwolf $* PWD=$(pwd)" >> "%s"\n' "$T/calls" > "$rt/bin/direwolf"
  chmod 755 "$rt/bin/"*
  run_ok env PATH=/usr/bin:/bin bash "$RX/run-receiver.sh" 144.39M 42 0 00000144 N0CALL-10 "$T/logs" "$T/work"
  assert_contains "$(cat "$T/calls")" "rtl_fm -d 00000144 -f 144.39M"
  assert_contains "$(cat "$T/calls")" "LD=$rt/lib"
  assert_contains "$(cat "$T/calls")" "PWD=$rt/share/direwolf"
  assert_contains "$(cat "$T/calls")" "-l $T/logs -"
  [ -d "$T/logs" ] || fail "log directory not created"
  grep -qx 'MYCALL N0CALL-10' "$T/work/direwolf.conf"
  run_fail bash "$RX/run-receiver.sh" 144.39M 42 0 '0;reboot' N0CALL-10 "$T/logs" "$T/work"
  assert_contains "$OUT" "neither an index nor a serial"
  run_fail bash "$RX/run-receiver.sh" 144.39M 42 0 0 N0CALL-10 "$T/logs" "$T/empty"
  assert_contains "$OUT" "runtime missing"
}

run_tests
