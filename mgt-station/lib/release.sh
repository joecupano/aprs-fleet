# shellcheck shell=bash
# Release manifests and deployment rendering, per service. Source, don't execute.
# Requires lib/common.sh.
#
# A release belongs to one service: releases/<svc>/<rel>.env pins every
# component of that service (COMPONENT=<name>=<version>) and its config values
# (CONFIG_<VAR>=). lib/fleetlib.py reads it directly, never the shell, so no
# value of one release can leak into another rendered in the same shell.

releases_dir() { local d="$FLEET_STATE_DIR/releases"; mkdir -p "$d"; printf '%s' "$d"; }
build_dir()    { local d="$FLEET_STATE_DIR/build"; mkdir -p "$d"; printf '%s' "$d"; }

# manifest_path <svc> <rel>
manifest_path() {
  valid_release "${2:-}" || die "invalid release name '${2:-}'"
  local d; d="$(releases_dir)/$1"; mkdir -p "$d"
  printf '%s/%s.env' "$d" "$2"
}

# Print the validated KEY=VALUE lines of a manifest (no shell evaluation).
manifest_values() {
  local m; m="$(manifest_path "$1" "$2")"
  [ -f "$m" ] || die "release manifest $m not found (create it with: iotctl release prepare $1 $2)"
  fleetpy check-manifest "$m"
}

# manifest_components <svc> <rel>: "<component> <version>" per line
manifest_components() { manifest_values "$1" "$2" | sed -n 's/^COMPONENT=\(.*\)=\(.*\)$/\1 \2/p'; }

# release_render <ring> <release> <out-file>    (no AWS calls)
release_render() {
  local ring="$1" rel="$2" out="$3" svc
  need_ring "$ring"; svc="$(ring_service "$ring")"
  local m; m="$(manifest_path "$svc" "$rel")"
  [ -f "$m" ] || die "release manifest $m not found (create it with: iotctl release prepare $svc $rel)"
  AWS_REGION="${AWS_REGION:-}" ACCOUNT_ID="${ACCOUNT_ID:-}" DATA_BUCKET="${DATA_BUCKET:-}" FLEET_ACTOR="$FLEET_ACTOR" \
    fleetpy render-deployment --manifest "$m" --ring "$ring" --out "$out"
}
