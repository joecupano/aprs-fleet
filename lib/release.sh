# shellcheck shell=bash
# Release manifest loading and deployment rendering. Source, don't execute.
# Requires lib/common.sh and a loaded environment (load_env).
#
# Every render runs in a subshell that first unsets all release variables, so a
# value from one release can never leak into the next one rendered in the same
# shell.

RELEASE_VARS=(RELEASE RX_VERSION UP_VERSION NUCLEUS_VERSION SECTUNNEL_VERSION LOGFWD_VERSION MYCALL)
# Release variable -> Greengrass component name
component_for_var() {
  case "$1" in
    RX_VERSION) echo com.ne2z.aprs.Receiver ;;
    UP_VERSION) echo com.ne2z.aprs.Uploader ;;
    NUCLEUS_VERSION) echo aws.greengrass.NucleusLite ;;
    SECTUNNEL_VERSION) echo aws.greengrass.SecureTunneling ;;
    LOGFWD_VERSION) echo aws.greengrass.SystemLogForwarder ;;
    *) return 1 ;;
  esac
}
VERSION_VARS=(RX_VERSION UP_VERSION NUCLEUS_VERSION SECTUNNEL_VERSION LOGFWD_VERSION)

releases_dir() { local d="$APRS_STATE_DIR/releases"; mkdir -p "$d"; printf '%s' "$d"; }
build_dir()    { local d="$APRS_STATE_DIR/build"; mkdir -p "$d"; printf '%s' "$d"; }

manifest_path() {
  valid_release "${1:-}" || die "invalid release name '${1:-}'"
  printf '%s/%s.env' "$(releases_dir)" "$1"
}

# Print "KEY=VALUE" lines for a validated manifest (no shell evaluation).
manifest_values() {
  local m; m="$(manifest_path "$1")"
  [ -f "$m" ] || die "release manifest $m not found (create it with: ops/release.sh prepare $1)"
  fleetpy check-manifest "$m"
}

# Export a release's values into the CURRENT shell after clearing every release
# variable. Call it only inside a subshell.
release_export() {
  local rel="$1" kv
  unset "${RELEASE_VARS[@]}"
  local vals; vals="$(manifest_values "$rel")" || exit 1
  while IFS= read -r kv; do
    [ -n "$kv" ] || continue
    export "${kv%%=*}=${kv#*=}"
  done <<<"$vals"
  # Older manifests may not carry MYCALL; fall back to the caller's value.
  if [ -z "${MYCALL:-}" ] && [ -n "${APRS_MYCALL_FALLBACK:-}" ]; then export MYCALL="$APRS_MYCALL_FALLBACK"; fi
  export AWS_REGION ACCOUNT_ID DATA_BUCKET APRS_ACTOR
}

# release_render <ring> <release> <out-file>    (no AWS calls)
release_render() {
  local ring="$1" rel="$2" out="$3"
  need_ring "$ring"
  local fallback="${MYCALL:-}"
  (
    APRS_MYCALL_FALLBACK="$fallback"
    release_export "$rel"
    fleetpy render-deployment --template "$APRS_ROOT/deployments/ring.template.json" \
      --ring "$ring" --out "$out"
  )
}
