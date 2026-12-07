#!/usr/bin/env bash
# HostUpdate package change sets, end to end with a fake apt:
#   workstation/hostupdate.sh  record states, plan, build changes-<arch>.zip
#   apply-host-update.sh       the device installs exactly the change set from
#                              its local files (synthetic dpkg database), or
#                              changes nothing
source "$(dirname "$0")/lib.sh"
H="$REPO/workstation/hostupdate.sh"
OLD_SSL=3.0.13-0ubuntu3.1 NEW_SSL=3.0.13-0ubuntu3.4

stanza() { printf 'Package: %s\nStatus: install ok installed\nPriority: optional\nMaintainer: t <t@t>\nArchitecture: %s\nVersion: %s\nDescription: t\n\n' "$1" "$2" "$3"; }
base_status() {   # base_status <arch> <out> [extra pkg=ver...]: a device state that satisfies host-prep.sh
  local a="$1" out="$2" p plat; shift 2; plat="$( [ "$a" = arm64 ] && echo rpi || echo nuc)"
  # shellcheck disable=SC1090
  source <(sed -n '/^PACKAGES=(/,/)$/p; /^PACKAGES_rpi=/p; /^PACKAGES_nuc=/p' "$REPO/edge/host-prep.sh")
  local v="PACKAGES_$plat[@]"
  { for p in "${PACKAGES[@]}" "${!v}"; do stanza "$p" "$a" 1.0-1; done
    stanza libssl3t64 "$a" "$OLD_SSL"; stanza oldpkg "$a" 1.0; stanza aws-greengrass-lite "$a" 2.2.0
    for p in "$@"; do stanza "${p%%=*}" "$a" "${p#*=}"; done; } > "$out"
}
mkdeb() {   # mkdeb <arch> <pkg> <ver>
  local r="$T/debroot"; rm -rf "$r"; mkdir -p "$r/DEBIAN" "$T/apt/debs/$1"
  printf 'Package: %s\nVersion: %s\nArchitecture: %s\nMaintainer: t <t@t>\nDescription: t\n' "$2" "$3" "$1" > "$r/DEBIAN/control"
  dpkg-deb --root-owner-group -Zgzip -b "$r" "$T/apt/debs/$1/${2}_${3}_$1.deb" >/dev/null
}

hu_env() {
  export FLEET_STATION_ENV_MARKER="$T/not-a-station" FLEET_UBUNTU_ARCHIVE_KEYRING="$T/keyring.gpg" FAKE_APT="$T/apt"
  echo key > "$T/keyring.gpg"
  cp -r "$REPO/mgt-station/services" "$T/svc"; export FLEET_SERVICES_DIR="$T/svc"
  HU="$T/svc/base/components/com.ne2z.platform.HostUpdate"
  mkdir -p "$FLEET_STATE_DIR/image/greengrass" "$T/apt" "$T/bin"
  echo GREENGRASS_LITE_PACKAGE=aws-greengrass-lite > "$FLEET_STATE_DIR/image/greengrass/artifacts.lock"
  # what the snapshot offers: a libssl3t64 security update and a new package to add
  local a; for a in arm64 amd64; do
    printf 'libssl3t64 %s\ntool 2.0-1\n' "$NEW_SSL" > "$T/apt/avail-$a"
    mkdeb "$a" libssl3t64 "$NEW_SSL"; mkdeb "$a" tool 2.0-1
    base_status "$a" "$T/image-$a.status"
  done
  # apt-get / apt-cache stand-ins: -s prints what apt would do; a real install
  # rewrites the dpkg status file (Dir::State::status) as dpkg would
  cat > "$T/bin/apt-get" <<'EOF'
#!/usr/bin/env python3
import os, shutil, subprocess, sys
F = os.environ["FAKE_APT"]; args = sys.argv[1:]; o = {}; rest = []; sim = False; i = 0
while i < len(args):
    if args[i] == "-o":
        k, _, v = args[i + 1].partition("="); o[k] = v; i += 2; continue
    if args[i] == "-s": sim = True
    elif not args[i].startswith("-"): rest.append(args[i])
    i += 1
arch = o.get("APT::Architecture", "arm64"); st = o.get("Dir::State::status", "/var/lib/dpkg/status")
open(f"{F}/log", "a").write(" ".join(["apt-get"] + (["-s"] if sim else []) + rest) + "\n")
def blocks():
    out = {}
    for b in open(st).read().strip().split("\n\n"):
        if not b.strip(): continue
        f = dict(l.split(": ", 1) for l in b.splitlines() if ": " in l)
        out[f["Package"]] = (f["Version"], b)
    return out
avail = dict(l.split() for l in open(f"{F}/avail-{arch}")) if os.path.exists(f"{F}/avail-{arch}") else {}
cmd = rest[0] if rest else ""
if cmd == "update": sys.exit(0)
cur = blocks(); inst = {}; rem = []
if cmd == "download":
    for x in rest[1:]:
        p, v = x.split("=", 1); src = f"{F}/debs/{arch}/{p}_{v}_{arch}.deb"
        if not os.path.exists(src): sys.exit(f"E: Can't find {x}")
        shutil.copy(src, ".")
    sys.exit(0)
if cmd == "dist-upgrade":
    inst = {p: v for p, v in avail.items() if p in cur and cur[p][0] != v}
elif cmd == "install":
    for x in rest[1:]:
        if x.endswith("-"):
            if x[:-1] in cur: rem.append(x[:-1])
        elif x.endswith(".deb"):
            f = lambda k: subprocess.check_output(["dpkg-deb", "-f", x, k], text=True).strip()
            inst[f("Package")] = f("Version")
        elif "=" in x:
            p, v = x.split("=", 1); inst[p] = v
        elif x in avail: inst[x] = avail[x]
        else: sys.exit(f"E: Unable to locate package {x}")
    extra = os.environ.get("FAKE_APT_EXTRA_REMOVE", "")
    if extra in cur: rem.append(extra)
for p, v in sorted(inst.items()):
    print(f"Inst {p} " + (f"[{cur[p][0]}] " if p in cur else "") + f"({v} Ubuntu:24.04/noble-updates [{arch}])")
for p in rem: print(f"Remv {p} [{cur[p][0]}]")
if cmd == "install" and not sim:
    for p in rem: cur.pop(p)
    for p, v in inst.items():
        cur[p] = (v, f"Package: {p}\nStatus: install ok installed\nPriority: optional\nMaintainer: t <t@t>\nArchitecture: {arch}\nVersion: {v}\nDescription: t")
    open(st, "w").write("\n\n".join(b for _, b in cur.values()) + "\n")
EOF
  cat > "$T/bin/apt-cache" <<'EOF'
#!/usr/bin/env python3
import sys
arch = next((a.split("=", 1)[1] for a in sys.argv if a.startswith("APT::Architecture=")), "arm64")
p, v = sys.argv[-1].split("=", 1)
print(f"Package: {p}\nPriority: optional\nMaintainer: t <t@t>\nArchitecture: {arch}\nVersion: {v}\nDescription: t\n"
      f"Filename: pool/{p}_{v}_{arch}.deb\nSize: 1\nSHA256: {'0' * 64}\nDescription-md5: {'0' * 32}\n")
EOF
  chmod +x "$T/bin/apt-get" "$T/bin/apt-cache"; export PATH="$T/bin:$PATH"
}
record_images() {
  run_ok "$H" states add arm64 "$T/image-arm64.status"; S_ARM="$(tail -1 <<<"$OUT")"
  run_ok "$H" states add amd64 "$T/image-amd64.status"; S_AMD="$(tail -1 <<<"$OUT")"
}
lockval() { python3 -I -c 'import sys,zipfile; l=zipfile.ZipFile(sys.argv[1]).read("changes.lock").decode().splitlines(); print("\n".join(x.split("=",1)[1] for x in l if x.startswith(sys.argv[2]+"=")))' "$1" "$2"; }

# ---------------------------------------------------------------- workstation
test_states_are_recorded_by_their_package_state_hash() {
  hu_env
  record_images
  [[ "$S_ARM" =~ ^[0-9a-f]{64}$ ]] || fail "no state hash: $OUT"
  # the hash leaves out the nucleus lite package (it changes through the staged upgrade)
  local want; want="$(sed -n 's/^Package: //p; s/^Version: //p' "$T/image-arm64.status" | paste -d= - - | grep -v '^aws-greengrass-lite=' | LC_ALL=C sort -u | sha256sum | cut -c1-64)"
  assert_eq "$S_ARM" "$want"
  assert_file "$HU/states/aarch64/$S_ARM.status.xz"; assert_file "$HU/states/x86_64/$S_AMD.status.xz"
  run_ok "$H" states list
  assert_contains "$OUT" "arm64	$S_ARM"
  run_fail "$H" states add arm64 "$T/image-amd64.status"            # wrong architecture
  run_ok "$H" states retire amd64 "$S_AMD"
  assert_no_file "$HU/states/x86_64/$S_AMD.status.xz"
  touch "$FLEET_STATION_ENV_MARKER"
  run_fail "$H" states list; assert_contains "$OUT" "workstation step"
}

test_plan_shows_the_change_and_writes_nothing() {
  hu_env; record_images
  run_ok "$H" plan --snapshot 20261215T000000Z --add tool --remove oldpkg
  assert_contains "$OUT" "+ libssl3t64=$NEW_SSL"
  assert_contains "$OUT" "+ tool=2.0-1"
  assert_contains "$OUT" "- oldpkg"
  assert_contains "$OUT" "nothing written"
  assert_no_file "$HU/changes-aarch64.zip"
  run_fail "$H" plan --add tool; assert_contains "$OUT" "--snapshot"
  run_fail "$H" plan --snapshot 20261215T000000Z --add 'x;reboot'
}

test_build_writes_change_sets_for_both_architectures() {
  hu_env; record_images
  run_ok "$H" build --snapshot 20261215T000000Z --add tool --remove oldpkg
  local g z to
  for g in aarch64 x86_64; do
    z="$HU/changes-$g.zip"; assert_file "$z"
    to="$(lockval "$z" TO)"
    assert_eq "$(lockval "$z" FROM)" "$( [ $g = aarch64 ] && echo "$S_ARM" || echo "$S_AMD")"
    assert_eq "$(lockval "$z" REMOVE) $(lockval "$z" SNAPSHOT)" "oldpkg 20261215T000000Z"
    assert_eq "$(lockval "$z" DEB | awk '{print $3}' | tr '\n' ' ')" "libssl3t64=$NEW_SSL tool=2.0-1 "
    # to.list is the resulting state, and that state is recorded for the next change set
    assert_eq "$(python3 -I -c 'import sys,zipfile; sys.stdout.write(zipfile.ZipFile(sys.argv[1]).read("to.list").decode())' "$z" | sha256sum | cut -c1-64)" "$to"
    assert_file "$HU/states/$g/$to.status.xz"
  done
  # reproducible: the same request gives the same bytes
  local s1; s1="$(sha256sum < "$HU/changes-aarch64.zip")"
  run_ok "$H" build --snapshot 20261215T000000Z --add tool --remove oldpkg --from "$S_ARM" --from "$S_AMD"
  assert_eq "$(sha256sum < "$HU/changes-aarch64.zip")" "$s1"
}

test_build_refuses_implicit_removals_and_baseline_breaks() {
  hu_env; record_images
  FAKE_APT_EXTRA_REMOVE=oldpkg run_fail "$H" plan --snapshot 20261215T000000Z
  assert_contains "$OUT" "apt would also remove: oldpkg"
  FAKE_APT_EXTRA_REMOVE=oldpkg run_ok "$H" plan --snapshot 20261215T000000Z --remove oldpkg
  run_fail "$H" plan --snapshot 20261215T000000Z --remove bluez
  assert_contains "$OUT" "breaks the host baseline"; assert_contains "$OUT" "missing:bluez"
  # two recorded states that would end up different: refused until one is chosen or retired
  base_status arm64 "$T/other.status" extra=1.0
  run_ok "$H" states add arm64 "$T/other.status"
  run_fail "$H" plan --snapshot 20261215T000000Z --arch arm64
  assert_contains "$OUT" "reach different results"
  run_ok "$H" plan --snapshot 20261215T000000Z --arch arm64 --from "$S_ARM"
}

# ---------------------------------------------------------------- device
dev_env() {   # a built change set, a nucleus zip and a device whose dpkg database is the image's
  hu_env; record_images
  run_ok "$H" build --snapshot 20261215T000000Z --add tool --remove oldpkg
  python3 -I - "$HU/nucleus-aarch64.zip" <<'PY'
import hashlib, sys, zipfile
deb = b"fake nucleus deb"; ca = b"ca"
lock = (f"GREENGRASS_LITE_VERSION=2.2.0\nGREENGRASS_LITE_PACKAGE=aws-greengrass-lite\nGREENGRASS_LITE_ARCH=arm64\n"
        f"GREENGRASS_LITE_DEB=aws-greengrass-lite_2.2.0_arm64.deb\nGREENGRASS_LITE_SHA256={hashlib.sha256(deb).hexdigest()}\n")
with zipfile.ZipFile(sys.argv[1], "w") as z:
    z.writestr("artifacts.lock", lock); z.writestr("AmazonRootCA1.pem", ca); z.writestr("aws-greengrass-lite_2.2.0_arm64.deb", deb)
PY
  mkdir -p "$T/dpkg"; cp "$T/image-arm64.status" "$T/dpkg/status"
  export FLEET_DPKG_ADMINDIR="$T/dpkg" FLEET_SKIP_SYSTEM=1 FLEET_SYSRUN_LOG="$T/sysrun.log" FLEET_DEVICE_STATE="$T/dev" \
         FLEET_REBOOT_FLAG="$T/reboot-required" FLEET_FAKE_NUCLEUS_VERSION=2.2.0
  : > "$T/apt/log"
}
apply_hu() { bash "$HU/apply-host-update.sh" "$HU" "$HU/nucleus-aarch64.zip" "${1:-$HU/changes-aarch64.zip}" "${2:-b2}"; }
hu_state() { sed -n "s/^$1=//p" "$T/dev/host-update.state"; }
dev_state() { bash "$REPO/edge/host-prep.sh" package-state --admindir "$T/dpkg" --lock "$FLEET_STATE_DIR/image/greengrass/artifacts.lock" --sha 2>/dev/null; }

test_device_installs_exactly_the_change_set_offline() {
  dev_env
  local to; to="$(lockval "$HU/changes-aarch64.zip" TO)"
  run_ok apply_hu
  assert_eq "$(dev_state)" "$to"
  grep -q "^Version: $NEW_SSL" "$T/dpkg/status"; ! grep -q '^Package: oldpkg$' "$T/dpkg/status" || fail "oldpkg not removed"
  grep -q '^Package: tool$' "$T/dpkg/status"
  # simulated first, then installed from the local files only (no source, no download)
  assert_eq "$(awk '{print $1, $2, $3}' "$T/apt/log" | sed 's#install /.*#install <deb>#' | tr '\n' '|')" "apt-get -s install|apt-get install <deb>|"
  grep -q 'oldpkg-$' "$T/apt/log"; ! grep -q ' update\| download\|dist-upgrade' "$T/apt/log" || fail "the device fetched packages"
  grep -qx "bash $HU/host-prep.sh apply" "$T/sysrun.log"
  assert_eq "$(hu_state RESULT) $(hu_state RELEASE) $(hu_state PACKAGES_SHA256) $(hu_state PACKAGES_TO)" "ok b2 $to $to"
  # Greengrass runs it again at every start: nothing redone
  : > "$T/apt/log"; : > "$T/sysrun.log"
  run_ok apply_hu; assert_contains "$OUT" "already applied"
  [ ! -s "$T/apt/log" ] && [ ! -s "$T/sysrun.log" ] || fail "re-applied the same release"
}

test_device_refuses_a_state_the_change_set_does_not_cover() {
  dev_env
  stanza handmade arm64 1.0 >> "$T/dpkg/status"            # installed by hand in a shell
  local before; before="$(sha256sum < "$T/dpkg/status")"
  run_fail apply_hu
  assert_contains "$OUT" "is not one this change set was built from"
  assert_eq "$(sha256sum < "$T/dpkg/status")" "$before"; ! grep -q install "$T/apt/log" || fail "apt ran"
  assert_eq "$(hu_state RESULT)" failed
}

test_device_refuses_when_apt_would_not_reach_the_change_set() {
  dev_env
  local before; before="$(sha256sum < "$T/dpkg/status")"
  FAKE_APT_EXTRA_REMOVE=bluez run_fail apply_hu
  assert_contains "$OUT" "apt would not reach the change set's state; nothing changed"
  assert_eq "$(sha256sum < "$T/dpkg/status")" "$before"
  ! grep -q '^apt-get install' "$T/apt/log" || fail "installed after a mismatching simulation"
}

test_device_rejects_tampered_change_sets() {
  dev_env
  python3 -I - "$HU/changes-aarch64.zip" "$T/extra.zip" "$T/swapped.zip" <<'PY'
import sys, zipfile
src = zipfile.ZipFile(sys.argv[1])
with zipfile.ZipFile(sys.argv[2], "w") as z:
    for n in src.namelist(): z.writestr(n, src.read(n))
    z.writestr("../../etc/cron.d/x", "* * * * * root id\n")
with zipfile.ZipFile(sys.argv[3], "w") as z:
    for n in src.namelist(): z.writestr(n, b"not the package" if n.endswith(".deb") else src.read(n))
PY
  run_fail apply_hu "$T/extra.zip"; assert_contains "$OUT" "change set rejected"
  run_fail apply_hu "$T/swapped.zip"; assert_contains "$OUT" "sha256 mismatch"
  run_fail apply_hu "$HU/changes-aarch64.zip" 'B2 x'
  [ ! -s "$T/apt/log" ] && [ ! -s "$T/sysrun.log" ] || fail "changed the host before validating its inputs"
  # the recipe passes the publish check once both change sets and nucleus zips exist
  cp "$HU/nucleus-aarch64.zip" "$HU/nucleus-x86_64.zip"
  run_ok python3 -I "$REPO/mgt-station/lib/fleetlib.py" check-recipe --dir "$HU" --component com.ne2z.platform.HostUpdate --version 1.0.0
}

run_tests
