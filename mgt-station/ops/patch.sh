#!/usr/bin/env bash
# Operator-approved OS updates for edge devices: host packages AND the host
# baseline (edge/host-prep.sh: packages, udev/modprobe rules, firewall, users).
#
# Transport: SSH through an AWS IoT secure tunnel (MQTT/TLS via the
# aws.greengrass.SecureTunneling component). The device host key is pinned at
# enrollment, and only the station key (held by iot-fleet, never by people) can log in.
# Each command opens one tunnel and closes it on exit.
# Patching is separate from Greengrass: a Greengrass rollback never reverts it.
#
#   ops/patch.sh detect <thing>              exact OS release, arch, baseline version
#   ops/patch.sh scan <thing> [--refresh]    NON-MUTATING: simulate `apt-get upgrade`, check
#                                            baseline drift, write a plan (patches/<plan-id>/).
#                                            --refresh also refreshes apt indexes.
#   ops/patch.sh apply <thing> <plan-id> [--confirm <thing>:<plan-id>]
#                                            apply the planned baseline + exact package versions
#                                            (production needs a verified canary for the plan)
#   ops/patch.sh reboot <thing> [--confirm <thing>:reboot]
#   ops/patch.sh verify <thing> <plan-id>    versions + baseline on device, Greengrass HEALTHY,
#                                            fresh upload for each of its services with a data prefix
#
# A plan is made for one OS target ("os:version_id:arch", from PATCH_TARGETS,
# default FLEET_OS_TARGETS), so Pi and NUC plans are always separate. A device
# in any production ring (Base-Prod or <Service>-Prod) is patched only after
# the plan was verified on a Base-Canary device AND, for each service the
# device runs, on a device in that service's canary ring (one canary device in
# all those rings covers everything).
set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(cd "$(dirname "$0")/.." && pwd)/lib/common.sh"
# shellcheck source=../lib/iot.sh
source "$FLEET_ROOT/lib/iot.sh"
# shellcheck source=../lib/tunnel.sh
source "$FLEET_ROOT/lib/tunnel.sh"
usage() { sed -n '2,24s/^# \{0,1\}//p' "$0"; exit 2; }

PATCH_TARGETS="${PATCH_TARGETS:-$FLEET_OS_TARGETS}"
HOST_PREP="$FLEET_ROOT/edge/host-prep.sh"
PKG_RE='^[a-z0-9][a-z0-9+.-]*=[A-Za-z0-9.+~:-]+$'

patch_dir() { local d; d="$(state_dir patches)/$1"; mkdir -p "$d"; printf '%s' "$d"; }

plan_dir() {
  [[ "${1:-}" =~ ^[0-9a-f]{12}$ ]] || die "invalid plan id '${1:-}'"
  local d="$FLEET_STATE_DIR/patches/$1"
  [ -f "$d/plan.env" ] || die "plan $1 not found"
  [ "$(sha256_file "$d/host-prep.sh")" = "$(sed -n 's/^HOST_PREP_SHA256=//p' "$d/plan.env")" ] \
    || die "plan $1: host-prep.sh copy does not match its recorded sha256"
  printf '%s' "$d"
}

# Validated "name=version" lines of a plan (re-checked on every use)
plan_packages() {
  local p
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    [[ "$p" =~ $PKG_RE ]] || die "invalid package line '$p' in $1/packages.txt"
    echo "$p"
  done < "$1/packages.txt"
}

# Validate a fleet target before any tunnel is opened.
# Sets THING_NAME, THING_ARCH, BASE_RING, SERVICE_RINGS, RINGS_CSV.
resolve_target() {
  local thing="$1"; THING_NAME="$thing"
  need_thing "$thing"
  [ -n "$(pinned_host_key "$thing")" ] || die "no pinned SSH host key for $thing; it was not enrolled with this workflow"
  thing_exists "$thing" || die "$thing is not a registered thing"
  THING_ARCH="$(thing_attr "$thing" arch)"
  [[ "$THING_ARCH" =~ ^(aarch64|x86_64)$ ]] || die "$thing has no valid arch attribute; it was not enrolled with this workflow"
  resolve_rings "$thing"
  RINGS_CSV="$(IFS=,; echo "$BASE_RING${SERVICE_RINGS[*]:+,${SERVICE_RINGS[*]}}")"
}

# in_production: true if the target is in any production ring
in_production() {
  local r; for r in "$BASE_RING" "${SERVICE_RINGS[@]}"; do [ "$(ring_stage "$r")" = Prod ] && return 0; done; return 1
}

# canary_gate <plan dir>: the plan was verified on a Base-Canary device and, for
# each service of the target, on a device in that service's canary ring.
# log.tsv lines: <time> <thing> verified <base ring> <rings, comma separated>
canary_gate() {
  local dir="$1" r c missing=""
  awk -F'\t' -v b="$BASE_CANARY_RING" '$3=="verified" && $4==b {f=1} END{exit !f}' "$dir/log.tsv" 2>/dev/null \
    || missing+=" $BASE_CANARY_RING"
  for r in "${SERVICE_RINGS[@]}"; do
    c="$(service_fact "$(ring_service "$r")" CANARY_RING)"
    awk -F'\t' -v c="$c" '$3=="verified" { n=split($5, a, ","); for (i=1;i<=n;i++) if (a[i]==c) f=1 } END{exit !f}' "$dir/log.tsv" 2>/dev/null \
      || missing+=" $c"
  done
  [ -z "$missing" ] || die "plan $(basename "$dir") has no verified canary device in:$missing; patch and verify a canary there first"
}

check_os() {   # check_os <detect-output>; prints target key
  local out="$1" os ver arch key
  os="$(sed -n 's/^os=//p' <<<"$out")"; ver="$(sed -n 's/^version_id=//p' <<<"$out")"; arch="$(sed -n 's/^arch=//p' <<<"$out")"
  key="$os:$ver:$arch"
  [ "$arch" = "$THING_ARCH" ] || die "device reports architecture '$arch' but $THING_NAME was enrolled as $THING_ARCH"
  grep -qw -- "$key" <<<"$PATCH_TARGETS" || die "unsupported OS target '$key' (supported: $PATCH_TARGETS)"
  printf '%s' "$key"
}

cmd_detect() {
  local thing="${1:-}"; load_env; resolve_target "$thing"
  tunnel_open "$thing"
  local out; out="$(tunnel_ops detect)"
  echo "$out"; echo "rings=$RINGS_CSV"
  check_os "$out" >/dev/null
  if [ "$(sed -n 's/^host_prep_sha256=//p' <<<"$out")" = "$(sha256_file "$HOST_PREP")" ]; then
    echo "host_baseline=current"
  else
    echo "host_baseline=outdated (scan + apply to update)"
  fi
}

cmd_scan() {
  local thing="${1:-}" refresh=(); shift || usage
  [ "${1:-}" = "--refresh" ] && refresh=(--refresh)
  load_env; resolve_target "$thing"
  tunnel_open "$thing"
  local det key out pkgs drift hp_dev hp_ws plan dir p
  det="$(tunnel_ops detect)"; key="$(check_os "$det")"
  out="$(tunnel_ops scan "${refresh[@]}")"
  pkgs="$(sed -n 's/^pkg=//p' <<<"$out" | sort)"
  drift="$(sed -n 's/^drift=//p' <<<"$out")"
  for p in $pkgs; do [[ "$p" =~ $PKG_RE ]] || die "unexpected package line '$p'"; done
  hp_dev="$(sed -n 's/^host_prep_sha256=//p' <<<"$det")"; hp_ws="$(sha256_file "$HOST_PREP")"
  if [ -z "$pkgs" ] && [ "$hp_dev" = "$hp_ws" ] && ! grep -qv 'no drift' <<<"$drift"; then
    log "$thing: up to date (no package updates, host baseline current, no drift)"; return 0
  fi
  plan="$(printf '%s\n%s\n%s\n' "$key" "$hp_ws" "$pkgs" | sha256sum | cut -c1-12)"
  dir="$(patch_dir "$plan")"
  if [ ! -f "$dir/plan.env" ]; then
    cp "$HOST_PREP" "$dir/host-prep.sh"
    printf '%s\n' "$pkgs" | sed '/^$/d' > "$dir/packages.txt"
    { echo "PLAN_ID=$plan"; echo "TARGET=$key"; echo "HOST_PREP_SHA256=$hp_ws"
      echo "CREATED_AT=$(now_iso)"; echo "SCANNED_ON=$thing"
      grep -qE '^(linux-(image|modules|firmware|raspi|generic)|intel-microcode|flash-kernel|systemd=|libc6=)' "$dir/packages.txt" \
        && echo "REBOOT_EXPECTED=yes" || echo "REBOOT_EXPECTED=unknown"
    } > "$dir/plan.env"
  fi
  printf '%s\n' "$drift" | sed '/^$/d' > "$dir/drift-$thing.txt"
  printf '%s\t%s\tscan\t%s\t%s\n' "$(now_iso)" "$thing" "$BASE_RING" "$RINGS_CSV" >> "$dir/log.tsv"
  log "Plan $plan: $(grep -c . "$dir/packages.txt" || true) package(s), baseline $( [ "$hp_dev" = "$hp_ws" ] && echo current || echo "update ${hp_dev:0:12} -> ${hp_ws:0:12}")"
  # Administrators cannot read the station's state directory: show the plan here.
  {
    echo "Packages to upgrade (exact versions):"; sed 's/^/  /' "$dir/packages.txt"
    echo "Baseline drift on $thing:"; sed 's/^/  /' "$dir/drift-$thing.txt"
    echo "Host baseline in this plan: v$(sed -n 's/^HOST_PREP_VERSION=//p' "$dir/host-prep.sh") sha256 $(sed -n 's/^HOST_PREP_SHA256=//p' "$dir/plan.env")"
  } >&2
  echo "$plan"
}

cmd_apply() {
  local thing="${1:-}" plan="${2:-}" confirm=""; shift 2 || usage
  [ "${1:-}" = "--confirm" ] && confirm="$2"
  local dir; dir="$(plan_dir "$plan")"
  plan_packages "$dir" >/dev/null       # validate in this shell (dies on a bad line)
  local pkgs; mapfile -t pkgs < <(plan_packages "$dir")
  load_env; resolve_target "$thing"
  if in_production; then canary_gate "$dir"; fi
  echo "Plan $plan for $thing ($RINGS_CSV): host baseline $(sed -n 's/^HOST_PREP_SHA256=//p' "$dir/plan.env" | cut -c1-12), packages:"
  printf '  %s\n' "${pkgs[@]:-(none)}"
  require_confirmation "$thing:$plan" "$confirm"
  tunnel_open "$thing"
  local det; det="$(tunnel_ops detect)"
  [ "$(check_os "$det")" = "$(sed -n 's/^TARGET=//p' "$dir/plan.env")" ] || die "plan $plan was made for $(sed -n 's/^TARGET=//p' "$dir/plan.env")"
  local out
  out="$(TUNNEL_INPUT="$dir/host-prep.sh" tunnel_ops apply "$(sed -n 's/^HOST_PREP_SHA256=//p' "$dir/plan.env")" "${pkgs[@]}")"
  echo "$out" > "$dir/apply-$thing.log"
  printf '%s\t%s\tapplied\t%s\t%s\n' "$(now_iso)" "$thing" "$BASE_RING" "$RINGS_CSV" >> "$dir/log.tsv"
  if grep -q 'reboot_required=yes' <<<"$out"; then
    log "Reboot required. When ready: ops/patch.sh reboot $thing, then ops/patch.sh verify $thing $plan"
  else
    log "Applied. Verify: ops/patch.sh verify $thing $plan"
  fi
}

cmd_reboot() {
  local thing="${1:-}" confirm=""; shift || usage
  [ "${1:-}" = "--confirm" ] && confirm="$2"
  load_env; resolve_target "$thing"
  require_confirmation "$thing:reboot" "$confirm"
  tunnel_open "$thing"
  tunnel_ops reboot >/dev/null
  log "Reboot scheduled in 1 minute. Then: ops/patch.sh verify $thing <plan-id>"
}

cmd_verify() {
  local thing="${1:-}" plan="${2:-}"
  local dir; dir="$(plan_dir "$plan")"
  plan_packages "$dir" >/dev/null       # validate in this shell (dies on a bad line)
  local pkgs; mapfile -t pkgs < <(plan_packages "$dir")
  load_env; require_vars DATA_BUCKET; resolve_target "$thing"
  local applied; applied="$(awk -F'\t' -v t="$thing" '$2==t && $3=="applied"{a=$1} END{print a}' "$dir/log.tsv" 2>/dev/null)"
  [ -n "$applied" ] || die "plan $plan was not applied to $thing"
  local since fails=0 out; since="$(iso_to_epoch "$applied")"
  tunnel_open "$thing"
  out="$(tunnel_ops verify "$(sed -n 's/^HOST_PREP_SHA256=//p' "$dir/plan.env")" "${pkgs[@]}")"
  grep -qx 'host_prep=ok' <<<"$out" && log "host baseline matches plan" || { warn "host baseline does not match plan"; fails=1; }
  grep -q '^missing=' <<<"$out" && { warn "planned versions not installed: $(sed -n 's/^missing=//p' <<<"$out" | tr '\n' ' ')"; fails=1; } || log "planned package versions installed"
  grep '^drift=' <<<"$out" | grep -qv 'no drift' && { warn "baseline drift: $(sed -n 's/^drift=//p' <<<"$out" | tr '\n' ';')"; fails=1; } || true
  [ "$(core_device_status "$thing")" = HEALTHY ] && log "Greengrass HEALTHY" || { warn "Greengrass not HEALTHY"; fails=1; }
  check_fresh_uploads "$thing" "$since" "${SERVICE_RINGS[@]}" || fails=1
  [ "$fails" = 0 ] || die "patch verification failed for $thing; see docs/DEVICE-MANAGEMENT.md 'Patch recovery'"
  printf '%s\t%s\tverified\t%s\t%s\n' "$(now_iso)" "$thing" "$BASE_RING" "$RINGS_CSV" >> "$dir/log.tsv"
  log "Verified $thing for plan $plan"
}

case "${1:-}" in
  detect) shift; cmd_detect "$@" ;;
  scan) shift; cmd_scan "$@" ;;
  apply) shift; cmd_apply "$@" ;;
  reboot) shift; cmd_reboot "$@" ;;
  verify) shift; cmd_verify "$@" ;;
  *) usage ;;
esac
