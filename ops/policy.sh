#!/usr/bin/env bash
# Render and lint the fleet's AWS policies. No AWS calls.
#
#   ops/policy.sh render [--out DIR]     (default DIR: build/policies)
#
# Lints every scoped policy for wildcard actions and Resource "*". Steps 4, 5,
# 6 and 8 apply the rendered files; org/setup-org.sh attaches access-readonly
# and access-breakglass to the Identity Center permission sets and applies
# fleet-scp as the fleet account's service control policy.
set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(cd "$(dirname "$0")/.." && pwd)/lib/common.sh"
usage() { sed -n '2,9s/^# \{0,1\}//p' "$0"; exit 2; }

cmd_render() {
  local out=""; [ "${1:-}" = "--out" ] && out="$2"
  load_env; require_vars AWS_REGION ACCOUNT_ID DATA_BUCKET ART_BUCKET TES_ROLE TES_ALIAS
  out="${out:-$APRS_STATE_DIR/build/policies}"
  mkdir -p "$out"
  export AWS_REGION ACCOUNT_ID DATA_BUCKET ART_BUCKET TES_ROLE TES_ALIAS
  local k
  for k in thing tes tes-trust data-bucket art-bucket access-readonly access-breakglass fleet-scp; do
    fleetpy render-policy "$k" --out "$out/$k.json"
  done
  log "Rendered and linted policies in $out"
  ls "$out"
}

case "${1:-}" in
  render) shift; cmd_render "$@" ;;
  *) usage ;;
esac
