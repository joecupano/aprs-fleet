#!/usr/bin/env bash
# Release workflow: prepare a pinned manifest, publish components, render,
# deploy to the canary ring, verify the canary, then promote to production.
#
#   ops/release.sh prepare <rel> [--rx V] [--up V] [--nucleus V] [--sectunnel V]
#                        [--logfwd V] [--mycall CALL-SSID]
#   ops/release.sh publish <component> <version> [--replace-unregistered-artifacts]
#   ops/release.sh publish-release <rel>
#   ops/release.sh render <ring> <rel> [--out FILE]                 (no AWS)
#   ops/release.sh deploy <ring> <rel> [--confirm <ring>:<rel>] [--rollback] [--dry-run]
#   ops/release.sh verify-canary <rel> <thing>
#   ops/release.sh status <ring>
#   ops/release.sh history <ring>
#   ops/release.sh cancel <ring> [--confirm <ring>:cancel]
set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(cd "$(dirname "$0")/.." && pwd)/lib/common.sh"
# shellcheck source=../lib/release.sh
source "$APRS_ROOT/lib/release.sh"

usage() { sed -n '2,15s/^# \{0,1\}//p' "$0"; exit 2; }

recipe_version() {
  sed -n 's/^ComponentVersion:[[:space:]]*"\{0,1\}\([^"]*\)"\{0,1\}[[:space:]]*$/\1/p' \
    "$APRS_ROOT/components/$1/recipe.yaml"
}

aws_latest() {
  aws greengrassv2 list-component-versions \
    --arn "arn:aws:greengrass:${AWS_REGION}:aws:components:$1" \
    --query 'componentVersions[0].componentVersion' --output text
}

lock_path()    { printf '%s/%s.sha256' "$(releases_dir)" "$1"; }
history_path() { printf '%s/%s.history' "$(releases_dir)" "$1"; }
canary_path()  { printf '%s/%s.canary-ok' "$(releases_dir)" "$1"; }

# Refuse to use a manifest that changed after it was prepared or first deployed.
check_manifest_lock() {
  local rel="$1" m lock sha
  m="$(manifest_path "$rel")"; lock="$(lock_path "$rel")"; sha="$(sha256_file "$m")"
  if [ -f "$lock" ]; then
    [ "$(cat "$lock")" = "$sha" ] || die "$m changed after it was pinned (expected sha256 $(cat "$lock")). Create a new release instead of editing $rel."
  else
    echo "$sha" > "$lock"
  fi
  printf '%s' "$sha"
}

# --------------------------------------------------------------------- prepare
cmd_prepare() {
  local rel="${1:-}"; shift || true
  valid_release "$rel" || die "usage: prepare <release-name>"
  local rx="" up="" nucleus="" st="" lf="" mycall="${MYCALL:-}"
  while [ $# -gt 0 ]; do
    case "$1" in
      --rx) rx="$2"; shift 2 ;; --up) up="$2"; shift 2 ;;
      --nucleus) nucleus="$2"; shift 2 ;; --sectunnel) st="$2"; shift 2 ;;
      --logfwd) lf="$2"; shift 2 ;;
      --mycall) mycall="$2"; shift 2 ;; *) die "unknown option $1" ;;
    esac
  done
  local m; m="$(manifest_path "$rel")"
  [ -e "$m" ] && die "$m already exists. Manifests are immutable: choose a new release name."
  rx="${rx:-$(recipe_version com.ne2z.aprs.Receiver)}"
  up="${up:-$(recipe_version com.ne2z.aprs.Uploader)}"
  [ -n "$mycall" ] || die "set the callsign-SSID with --mycall or MYCALL (e.g. N0CALL-10)"
  local v
  for v in "$rx" "$up" $nucleus $st $lf; do valid_semver "$v" || die "malformed version '$v'"; done
  if [ -z "$nucleus" ] || [ -z "$st" ] || [ -z "$lf" ]; then
    load_env; require_vars AWS_REGION
    log "Resolving current AWS component versions (recorded once, reused for every ring)"
    nucleus="${nucleus:-$(aws_latest aws.greengrass.NucleusLite)}"
    st="${st:-$(aws_latest aws.greengrass.SecureTunneling)}"
    lf="${lf:-$(aws_latest aws.greengrass.SystemLogForwarder)}"
    local name val bad=""
    for name in NucleusLite:"$nucleus" SecureTunneling:"$st" SystemLogForwarder:"$lf"; do
      val="${name#*:}"
      valid_semver "$val" || bad+=" aws.greengrass.${name%%:*} (got '${val:-nothing}')"
    done
    [ -z "$bad" ] || die "AWS returned no usable version in $AWS_REGION for:$bad. Check the public component names, or pin versions explicitly with --nucleus/--sectunnel/--logfwd."
  fi
  local tmp="$m.tmp.$$"
  cat > "$tmp" <<EOF
# APRS release manifest. Every component version is pinned; do not edit after
# the first deployment. Prepared $(now_iso).
RELEASE=$rel
RX_VERSION=$rx
UP_VERSION=$up
NUCLEUS_VERSION=$nucleus
SECTUNNEL_VERSION=$st
LOGFWD_VERSION=$lf
MYCALL=$mycall
EOF
  if ! fleetpy check-manifest "$tmp" >/dev/null 2>"$tmp.err"; then
    sed "s|$tmp|$m|" "$tmp.err" >&2; rm -f "$tmp" "$tmp.err"; die "manifest not written"
  fi
  rm -f "$tmp.err"; mv "$tmp" "$m"
  sha256_file "$m" > "$(lock_path "$rel")"
  log "Wrote $m"; cat "$m"
}

# --------------------------------------------------------------------- publish
cmd_publish() {
  local c="${1:-}" v="${2:-}" replace=0; shift 2 || usage
  [ "${1:-}" = "--replace-unregistered-artifacts" ] && replace=1
  case "$c" in com.ne2z.aprs.Receiver|com.ne2z.aprs.Uploader) ;; *) die "unknown component '$c'" ;; esac
  valid_semver "$v" || die "malformed version '$v'"
  local d="$APRS_ROOT/components/$c" files
  files="$(fleetpy check-recipe --dir "$d" --component "$c" --version "$v")"   # no AWS yet
  load_env; require_vars ART_BUCKET AWS_REGION ACCOUNT_ID
  local arn="arn:aws:greengrass:${AWS_REGION}:${ACCOUNT_ID}:components:${c}:versions:${v}" state rc
  state="$(aws_maybe greengrassv2 describe-component --arn "$arn" --query status.componentState --output text)" && rc=0 || rc=$?
  case "$rc" in
    0) [ "$state" = DEPLOYABLE ] || die "$c $v is registered but in state $state"
       log "$c $v already registered (DEPLOYABLE); artifacts left untouched"; return 0 ;;
    3) ;;
    *) exit 1 ;;
  esac
  local f key sha remote
  for f in $files; do
    key="$c/$v/$f"; sha="$(sha256_file "$d/$f")"
    remote="$(aws_maybe s3api head-object --bucket "$ART_BUCKET" --key "$key" --query 'Metadata.sha256' --output text)" && rc=0 || rc=$?
    case "$rc" in
      0) if [ "$remote" = "$sha" ]; then log "s3://$ART_BUCKET/$key already uploaded (sha256 matches)"; continue; fi
         [ "$replace" = 1 ] || die "s3://$ART_BUCKET/$key exists with different content and $c $v is not registered. Bump the version, or pass --replace-unregistered-artifacts after checking nothing references it." ;;
      3) ;;
      *) exit 1 ;;
    esac
    log "Uploading s3://$ART_BUCKET/$key"
    aws s3api put-object --bucket "$ART_BUCKET" --key "$key" --body "$d/$f" \
      --metadata "sha256=$sha" --output text >/dev/null || die "artifact upload failed for $key; component not registered"
  done
  local recipe; recipe="$(build_dir)/recipe-$c-$v.yaml"
  fleetpy render-recipe --dir "$d" --bucket "$ART_BUCKET" --out "$recipe"
  log "Registering $c $v"
  aws greengrassv2 create-component-version --inline-recipe "fileb://$recipe" --output text >/dev/null \
    || die "component registration failed for $c $v"
  local i
  for i in $(seq 1 30); do
    state="$(aws greengrassv2 describe-component --arn "$arn" --query status.componentState --output text)" \
      || die "cannot read state of $c $v"
    case "$state" in
      DEPLOYABLE) log "$c $v is DEPLOYABLE"; return 0 ;;
      FAILED) die "$c $v registration FAILED: $(aws greengrassv2 describe-component --arn "$arn" --query status.message --output text)" ;;
    esac
    sleep "$APRS_POLL_SLEEP"
  done
  die "$c $v did not become DEPLOYABLE (last state $state)"
}

cmd_publish_release() {
  local rel="${1:-}" vals rx up
  valid_release "$rel" || usage
  vals="$(manifest_values "$rel")"
  rx="$(sed -n 's/^RX_VERSION=//p' <<<"$vals")"; up="$(sed -n 's/^UP_VERSION=//p' <<<"$vals")"
  cmd_publish com.ne2z.aprs.Receiver "$rx"
  cmd_publish com.ne2z.aprs.Uploader "$up"
}

# --------------------------------------------------------------------- render / deploy
cmd_render() {
  local ring="${1:-}" rel="${2:-}" out=""; shift 2 || usage
  [ "${1:-}" = "--out" ] && out="$2"
  need_ring "$ring"; valid_release "$rel" || die "invalid release '$rel'"
  load_env; require_vars AWS_REGION ACCOUNT_ID DATA_BUCKET
  out="${out:-$(build_dir)/deploy-$ring-$rel.json}"
  release_render "$ring" "$rel" "$out"
  echo "$out"
}

cmd_deploy() {
  local ring="${1:-}" rel="${2:-}" confirm="" rollback=0 dry=0; shift 2 || usage
  while [ $# -gt 0 ]; do
    case "$1" in
      --confirm) confirm="$2"; shift 2 ;; --rollback) rollback=1; shift ;;
      --dry-run) dry=1; shift ;; *) die "unknown option $1" ;;
    esac
  done
  need_ring "$ring"; valid_release "$rel" || die "invalid release '$rel'"
  load_env; require_vars AWS_REGION ACCOUNT_ID DATA_BUCKET
  local out sha; out="$(build_dir)/deploy-$ring-$rel.json"
  release_render "$ring" "$rel" "$out"            # validates everything; no AWS
  sha="$(check_manifest_lock "$rel")"
  local hist; hist="$(history_path "$ring")"
  if [ "$ring" = "$APRS_PROD_RING" ]; then
    if [ "$rollback" = 1 ]; then
      [ -n "$(awk -F'\t' -v r="$rel" -v s="$sha" '$2==r && $4==s' "$hist" 2>/dev/null)" ] \
        || die "--rollback only redeploys a manifest previously deployed to $ring ($rel with this sha256 is not in $hist)"
    else
      local ok; ok="$(canary_path "$rel")"
      [ -f "$ok" ] || die "no canary verification for $rel. Deploy to $APRS_CANARY_RING and run: ops/release.sh verify-canary $rel <thing>"
      grep -qx "MANIFEST_SHA256=$sha" "$ok" || die "canary verification for $rel was for a different manifest"
    fi
  fi
  if [ "$dry" = 1 ]; then log "Dry run: rendered $out (no AWS calls)"; echo "$out"; return 0; fi
  require_confirmation "$ring:$rel" "$confirm"
  # Custom components must be registered before the deployment references them.
  local var c v arn state vals; vals="$(manifest_values "$rel")"
  for var in RX_VERSION UP_VERSION; do
    c="$(component_for_var "$var")"; v="$(sed -n "s/^$var=//p" <<<"$vals")"
    arn="arn:aws:greengrass:${AWS_REGION}:${ACCOUNT_ID}:components:${c}:versions:${v}"
    state="$(aws greengrassv2 describe-component --arn "$arn" --query status.componentState --output text)" \
      || die "$c $v is not published: ops/release.sh publish-release $rel"
    [ "$state" = DEPLOYABLE ] || die "$c $v is $state, not DEPLOYABLE"
  done
  log "Creating deployment $rel -> $ring"
  local id; id="$(aws greengrassv2 create-deployment --cli-input-json "file://$out" --query deploymentId --output text)" \
    || die "create-deployment failed"
  printf '%s\t%s\t%s\t%s\t%s\n' "$(now_iso)" "$rel" "$id" "$sha" "$APRS_ACTOR" >> "$hist"
  log "Deployment $id created. Track it with: ops/release.sh status $ring"
  echo "$id"
}

# --------------------------------------------------------------------- verify / status
cmd_verify_canary() {
  local rel="${1:-}" thing="${2:-}"
  valid_release "$rel" || usage; need_thing "$thing"
  load_env; require_vars DATA_BUCKET
  local vals sha hist line id
  vals="$(manifest_values "$rel")"; sha="$(check_manifest_lock "$rel")"
  hist="$(history_path "$APRS_CANARY_RING")"
  line="$(awk -F'\t' -v r="$rel" -v s="$sha" '$2==r && $4==s' "$hist" 2>/dev/null | tail -1)"
  [ -n "$line" ] || die "$rel has not been deployed to $APRS_CANARY_RING"
  id="$(cut -f3 <<<"$line")"
  local fails=0 groups
  groups="$(aws iot list-thing-groups-for-thing --thing-name "$thing" --query 'thingGroups[].groupName' --output text)"
  [ "$groups" = "$APRS_CANARY_RING" ] || die "$thing is in groups '$groups', expected only $APRS_CANARY_RING"

  local st; st="$(aws greengrassv2 list-effective-deployments --core-device-thing-name "$thing" \
      --query "effectiveDeployments[?deploymentId=='$id'].[coreDeviceExecutionStatus,modifiedTimestamp] | [0]" --output text)"
  local status="${st%%[[:space:]]*}" done_at="${st##*[[:space:]]}"
  if [ "$status" = SUCCEEDED ]; then log "deployment $id: SUCCEEDED on $thing"; else warn "deployment $id on $thing: '$status'"; fails=1; fi

  local installed var c v row
  installed="$(aws greengrassv2 list-installed-components --core-device-thing-name "$thing" \
      --query 'installedComponents[].[componentName,componentVersion,lifecycleState]' --output text)"
  for var in "${VERSION_VARS[@]}"; do
    c="$(component_for_var "$var")"; v="$(sed -n "s/^$var=//p" <<<"$vals")"
    row="$(awk -v c="$c" '$1==c' <<<"$installed")"
    if [ -z "$row" ]; then warn "$c not installed"; fails=1; continue; fi
    read -r _ iv ls <<<"$row"
    [ "$iv" = "$v" ] || { warn "$c is $iv, release pins $v"; fails=1; }
    case "$c:$ls" in
      com.ne2z.*:RUNNING|aws.*:RUNNING|aws.*:FINISHED) log "$c $iv $ls" ;;
      *) warn "$c lifecycle state $ls"; fails=1 ;;
    esac
  done

  local health; health="$(aws greengrassv2 get-core-device --core-device-thing-name "$thing" --query status --output text)"
  [ "$health" = HEALTHY ] && log "core device HEALTHY" || { warn "core device status $health"; fails=1; }

  local since; since="$(iso_to_epoch "$done_at" 2>/dev/null || iso_to_epoch "$(cut -f1 <<<"$line")")"
  local last; last="$(aws s3api list-objects-v2 --bucket "$DATA_BUCKET" --prefix "aprs/thing=$thing/dt=$(date -u +%F)/" \
      --query 'max_by(Contents, &LastModified).LastModified' --output text 2>/dev/null || true)"
  if [ -n "$last" ] && [ "$last" != None ] && [ "$(iso_to_epoch "$last")" -gt "$since" ]; then
    log "fresh APRS upload at $last"
  else
    warn "no APRS upload from $thing since the deployment completed (latest: ${last:-none})"; fails=1
  fi
  [ "$fails" = 0 ] || die "canary verification failed; do not promote $rel"
  cat > "$(canary_path "$rel")" <<EOF
RELEASE=$rel
THING=$thing
DEPLOYMENT_ID=$id
MANIFEST_SHA256=$sha
VERIFIED_AT=$(now_iso)
VERIFIED_BY=$APRS_ACTOR
EOF
  log "Canary verified. Promote with: ops/release.sh deploy $APRS_PROD_RING $rel"
}

latest_deployment_id() {
  aws greengrassv2 list-deployments \
    --target-arn "arn:aws:iot:${AWS_REGION}:${ACCOUNT_ID}:thinggroup/$1" --history-filter LATEST_ONLY \
    --query 'deployments[0].deploymentId' --output text
}

cmd_status() {
  local ring="${1:-}"; need_ring "$ring"; load_env
  aws greengrassv2 list-deployments \
    --target-arn "arn:aws:iot:${AWS_REGION}:${ACCOUNT_ID}:thinggroup/$ring" --history-filter LATEST_ONLY \
    --query 'deployments[].[deploymentName,deploymentId,deploymentStatus,creationTimestamp]' --output table
  aws greengrassv2 list-core-devices \
    --thing-group-arn "arn:aws:iot:${AWS_REGION}:${ACCOUNT_ID}:thinggroup/$ring" \
    --query 'coreDevices[].[coreDeviceThingName,status,lastStatusUpdateTimestamp]' --output table
}

cmd_history() {
  local ring="${1:-}"; need_ring "$ring"
  local h; h="$(history_path "$ring")"
  [ -f "$h" ] || { echo "no deployments recorded for $ring"; return 0; }
  printf 'created\trelease\tdeploymentId\tmanifest-sha256\tactor\n'; cat "$h"
}

cmd_cancel() {
  local ring="${1:-}" confirm=""; shift || usage
  [ "${1:-}" = "--confirm" ] && confirm="$2"
  need_ring "$ring"; load_env
  local id; id="$(latest_deployment_id "$ring")"
  [ -n "$id" ] && [ "$id" != None ] || die "no deployment for $ring"
  require_confirmation "$ring:cancel" "$confirm"
  aws greengrassv2 cancel-deployment --deployment-id "$id"
  log "Canceled $id. Devices that already succeeded keep that release; redeploy the previous manifest to roll them back."
}

cmd="${1:-}"; shift || usage
case "$cmd" in
  prepare) cmd_prepare "$@" ;;
  publish) cmd_publish "$@" ;;
  publish-release) cmd_publish_release "$@" ;;
  render) cmd_render "$@" ;;
  deploy) cmd_deploy "$@" ;;
  verify-canary) cmd_verify_canary "$@" ;;
  status) cmd_status "$@" ;;
  history) cmd_history "$@" ;;
  cancel) cmd_cancel "$@" ;;
  *) usage ;;
esac
