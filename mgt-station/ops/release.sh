#!/usr/bin/env bash
# Release workflow, per service (mgt-station/services/<svc>/): prepare a pinned
# manifest, publish the service's components, render, deploy to the service's
# canary ring, verify a canary device of every architecture, then promote to
# its production ring. The Base service carries the platform components
# (SecureTunneling, SystemLogForwarder) to Base-Canary / Base-Prod.
#
#   ops/release.sh services                   registered services, their rings and components
#   ops/release.sh prepare <svc> <rel> [--component NAME=VERSION]... [--config VAR=VALUE]...
#   ops/release.sh publish <component> <version> [--replace-unregistered-artifacts]
#   ops/release.sh publish-release <svc> <rel>
#   ops/release.sh render <ring> <rel> [--out FILE]   prints the deployment JSON (no AWS)
#   ops/release.sh deploy <ring> <rel> [--confirm <ring>:<rel>] [--rollback] [--dry-run]
#   ops/release.sh verify-canary <svc> <rel> <thing>
#   ops/release.sh status <ring>
#   ops/release.sh history <ring>
#   ops/release.sh cancel <ring> [--confirm <ring>:cancel]
#
# <svc> is a service folder or name (aprs, APRS, base). A release belongs to one
# service; its ring determines the service. Production needs a canary
# verification of the same manifest for every architecture in the production ring.
set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(cd "$(dirname "$0")/.." && pwd)/lib/common.sh"
# shellcheck source=../lib/release.sh
source "$FLEET_ROOT/lib/release.sh"
# shellcheck source=../lib/iot.sh
source "$FLEET_ROOT/lib/iot.sh"

usage() { sed -n '2,22s/^# \{0,1\}//p' "$0"; exit 2; }

ARCH_RE='^(aarch64|x86_64)$'

recipe_version() {   # recipe_version <svc> <component>
  sed -n 's/^ComponentVersion:[[:space:]]*"\{0,1\}\([^"]*\)"\{0,1\}[[:space:]]*$/\1/p' \
    "$FLEET_SERVICES_DIR/$1/components/$2/recipe.yaml"
}

aws_latest() {
  aws greengrassv2 list-component-versions \
    --arn "arn:aws:greengrass:${AWS_REGION}:aws:components:$1" \
    --query 'componentVersions[0].componentVersion' --output text
}

lock_path()    { printf '%s/%s/%s.sha256' "$(releases_dir)" "$1" "$2"; }     # <svc> <rel>
canary_path()  { printf '%s/%s/%s.canary-%s' "$(releases_dir)" "$1" "$2" "$3"; }   # <svc> <rel> <arch>
history_path() { printf '%s/%s.history' "$(releases_dir)" "$1"; }            # <ring>

# Refuse to use a manifest that changed after it was prepared or first deployed.
check_manifest_lock() {
  local svc="$1" rel="$2" m lock sha
  m="$(manifest_path "$svc" "$rel")"; lock="$(lock_path "$svc" "$rel")"; sha="$(sha256_file "$m")"
  if [ -f "$lock" ]; then
    [ "$(cat "$lock")" = "$sha" ] || die "$m changed after it was pinned (expected sha256 $(cat "$lock")). Create a new release instead of editing $rel."
  else
    echo "$sha" > "$lock"
  fi
  printf '%s' "$sha"
}

# --------------------------------------------------------------------- services
cmd_services() {
  local dir name data desc info
  while IFS=$'\t' read -r dir name data desc; do
    info="$(fleetpy service-info "$dir")"
    printf '%s (%s): %s\n' "$name" "$dir" "$desc"
    printf '  rings:       %s-Canary, %s-Prod\n' "$name" "$name"
    printf '  components:  %s\n' "$(sed -n 's/^COMPONENT=//p' <<<"$info" | tr '\n' ' ')"
    [ "$data" = - ] || printf '  data:        s3://<data bucket>/%s/thing=<thing>/\n' "$data"
    if grep -q '^CONFIG_VAR=' <<<"$info"; then printf '  config:      %s\n' "$(sed -n 's/^CONFIG_VAR=//p' <<<"$info" | tr '\n' ' ')"; fi
  done < <(fleetpy services)
}

# --------------------------------------------------------------------- prepare
cmd_prepare() {
  local svc rel; svc="$(need_service "${1:-}")"; rel="${2:-}"; shift 2 || usage
  valid_release "$rel" || die "usage: prepare <service> <release-name>"
  declare -A pin=() cfg=()
  local kv
  while [ $# -gt 0 ]; do
    case "$1" in
      --component) kv="${2:-}"; [[ "$kv" == *=* ]] || die "--component NAME=VERSION"; pin["${kv%%=*}"]="${kv#*=}"; shift 2 ;;
      --config) kv="${2:-}"; [[ "$kv" == *=* ]] || die "--config VAR=VALUE"; cfg["${kv%%=*}"]="${kv#*=}"; shift 2 ;;
      *) die "unknown option $1" ;;
    esac
  done
  local m; m="$(manifest_path "$svc" "$rel")"
  [ -e "$m" ] && die "$m already exists. Manifests are immutable: choose a new release name."
  local info name c v k comps custom vars
  info="$(fleetpy service-info "$svc")"; name="$(sed -n 's/^SERVICE=//p' <<<"$info")"
  comps="$(sed -n 's/^COMPONENT=//p' <<<"$info")"; custom="$(sed -n 's/^CUSTOM=//p' <<<"$info")"
  vars="$(sed -n 's/^CONFIG_VAR=//p' <<<"$info")"
  for k in "${!pin[@]}"; do grep -qx -- "$k" <<<"$comps" || die "$k is not a component of $name ($(tr '\n' ' ' <<<"$comps"))"; done
  for k in "${!cfg[@]}"; do grep -qx -- "$k" <<<"$vars" || die "$name has no config $k (declared: $(tr '\n' ' ' <<<"$vars"))"; done
  local lines=() loaded=0 bad=""
  for c in $comps; do
    v="${pin[$c]:-}"
    if [ -z "$v" ] && grep -qx -- "$c" <<<"$custom"; then v="$(recipe_version "$svc" "$c")"; fi
    if [ -z "$v" ]; then
      if [ "$loaded" = 0 ]; then
        load_env; require_vars AWS_REGION; loaded=1
        log "Resolving current AWS component versions (recorded once, reused for every ring)"
      fi
      v="$(aws_latest "$c")"
      valid_semver "$v" || bad+=" $c (got '${v:-nothing}')"
    fi
    lines+=("COMPONENT=$c=$v")
  done
  [ -z "$bad" ] || die "AWS returned no usable version in ${AWS_REGION:-?} for:$bad. Pin versions explicitly with --component NAME=VERSION."
  for k in $vars; do
    [ -n "${cfg[$k]:-}" ] || die "set --config $k=<value> (every config of $name is pinned in the release)"
    lines+=("CONFIG_$k=${cfg[$k]}")
  done
  local tmp="$m.tmp.$$"
  {
    echo "# $name release manifest. Every component version is pinned; do not edit after"
    echo "# the first deployment. Prepared $(now_iso) by $FLEET_ACTOR."
    echo "SERVICE=$name"; echo "RELEASE=$rel"
    printf '%s\n' "${lines[@]}"
  } > "$tmp"
  if ! fleetpy check-manifest "$tmp" >/dev/null 2>"$tmp.err"; then
    sed "s|$tmp|$m|" "$tmp.err" >&2; rm -f "$tmp" "$tmp.err"; die "manifest not written"
  fi
  rm -f "$tmp.err"; mv "$tmp" "$m"
  sha256_file "$m" > "$(lock_path "$svc" "$rel")"
  log "Wrote $m"; cat "$m"
}

# --------------------------------------------------------------------- publish
cmd_publish() {
  local c="${1:-}" v="${2:-}" replace=0; shift 2 || usage
  [ "${1:-}" = "--replace-unregistered-artifacts" ] && replace=1
  local svc; svc="$(fleetpy component-service "$c" 2>/dev/null)" || die "unknown component '$c'"
  local d="$FLEET_SERVICES_DIR/$svc/components/$c" files
  [ -f "$d/recipe.yaml" ] || die "$c is an AWS-provided component; only the fleet's own components are published"
  valid_semver "$v" || die "malformed version '$v'"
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
    sleep "$FLEET_POLL_SLEEP"
  done
  die "$c $v did not become DEPLOYABLE (last state $state)"
}

cmd_publish_release() {
  local svc rel c v custom; svc="$(need_service "${1:-}")"; rel="${2:-}"
  valid_release "$rel" || usage
  custom="$(service_fact "$svc" CUSTOM)"
  local comps; comps="$(manifest_components "$svc" "$rel")"
  [ -n "$custom" ] || { log "$svc has only AWS-provided components; nothing to publish"; return 0; }
  while read -r c v; do
    grep -qx -- "$c" <<<"$custom" || continue
    cmd_publish "$c" "$v"
  done <<<"$comps"
}

# --------------------------------------------------------------------- render / deploy
cmd_render() {
  local ring="${1:-}" rel="${2:-}" out=""; shift 2 || usage
  [ "${1:-}" = "--out" ] && out="$2"
  need_ring "$ring"; valid_release "$rel" || die "invalid release '$rel'"
  load_env; require_vars AWS_REGION ACCOUNT_ID DATA_BUCKET
  out="${out:-$(build_dir)/deploy-$ring-$rel.json}"
  release_render "$ring" "$rel" "$out"
  # Administrators cannot read the station's state directory, so show the
  # document itself; the path goes to stderr.
  log "Rendered $out (no AWS calls)"
  cat "$out"
}

# Architectures (thing attribute "arch") of the devices in a ring, one per line.
ring_arches() {
  local t a out=""
  for t in $(none_to_empty "$(aws iot list-things-in-thing-group --thing-group-name "$1" --query things --output text)"); do
    a="$(thing_attr "$t" arch)"
    [[ "$a" =~ $ARCH_RE ]] || die "$t in $1 has no valid arch attribute ('$a'); it was not enrolled with this workflow"
    out+="$a"$'\n'
  done
  sort -u <<<"$out" | sed '/^$/d'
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
  local svc canary; svc="$(ring_service "$ring")"; canary="$(service_fact "$svc" CANARY_RING)"
  load_env; require_vars AWS_REGION ACCOUNT_ID DATA_BUCKET
  local out sha; out="$(build_dir)/deploy-$ring-$rel.json"
  release_render "$ring" "$rel" "$out"            # validates everything; no AWS
  sha="$(check_manifest_lock "$svc" "$rel")"
  local hist; hist="$(history_path "$ring")"
  local prod=0; [ "$(ring_stage "$ring")" = Prod ] && prod=1
  if [ "$prod" = 1 ]; then
    if [ "$rollback" = 1 ]; then
      [ -n "$(awk -F'\t' -v r="$rel" -v s="$sha" '$2==r && $4==s' "$hist" 2>/dev/null)" ] \
        || die "--rollback only redeploys a manifest previously deployed to $ring ($rel with this sha256 is not in $hist)"
    else
      local f any=""
      for f in "$(releases_dir)/$svc/$rel".canary-*; do
        [ -f "$f" ] && grep -qx "MANIFEST_SHA256=$sha" "$f" && any=1
      done
      [ -n "$any" ] || die "no canary verification for $rel. Deploy to $canary and run: iotctl release verify-canary $svc $rel <thing> (one device per architecture)"
    fi
  fi
  if [ "$dry" = 1 ]; then log "Dry run: rendered $out (no AWS calls)"; echo "$out"; return 0; fi
  if [ "$prod" = 1 ] && [ "$rollback" = 0 ]; then
    # Every architecture already in production must have been verified on a canary.
    local arch missing=""
    for arch in $(ring_arches "$ring"); do
      f="$(canary_path "$svc" "$rel" "$arch")"
      [ -f "$f" ] && grep -qx "MANIFEST_SHA256=$sha" "$f" || missing+=" $arch"
    done
    [ -z "$missing" ] || die "$ring has devices of architecture(s)$missing with no canary verification of $rel. Verify a $canary device of each: iotctl release verify-canary $svc $rel <thing>"
  fi
  require_confirmation "$ring:$rel" "$confirm"
  # Custom components must be registered before the deployment references them.
  local c v arn state custom; custom="$(service_fact "$svc" CUSTOM)"
  while read -r c v; do
    grep -qx -- "$c" <<<"$custom" || continue
    arn="arn:aws:greengrass:${AWS_REGION}:${ACCOUNT_ID}:components:${c}:versions:${v}"
    state="$(aws greengrassv2 describe-component --arn "$arn" --query status.componentState --output text)" \
      || die "$c $v is not published: iotctl release publish-release $svc $rel"
    [ "$state" = DEPLOYABLE ] || die "$c $v is $state, not DEPLOYABLE"
  done < <(manifest_components "$svc" "$rel")
  log "Creating deployment $rel -> $ring"
  local id; id="$(aws greengrassv2 create-deployment --cli-input-json "file://$out" --query deploymentId --output text)" \
    || die "create-deployment failed"
  printf '%s\t%s\t%s\t%s\t%s\n' "$(now_iso)" "$rel" "$id" "$sha" "$FLEET_ACTOR" >> "$hist"
  log "Deployment $id created. Track it with: iotctl release status $ring"
  echo "$id"
}

# --------------------------------------------------------------------- verify / status
cmd_verify_canary() {
  local svc rel thing; svc="$(need_service "${1:-}")"; rel="${2:-}"; thing="${3:-}"
  valid_release "$rel" || usage; need_thing "$thing"
  load_env; require_vars DATA_BUCKET
  local canary prod data sha hist line id
  canary="$(service_fact "$svc" CANARY_RING)"; prod="$(service_fact "$svc" PROD_RING)"
  data="$(service_fact "$svc" DATA_PREFIX)"
  sha="$(check_manifest_lock "$svc" "$rel")"
  hist="$(history_path "$canary")"
  line="$(awk -F'\t' -v r="$rel" -v s="$sha" '$2==r && $4==s' "$hist" 2>/dev/null | tail -1)"
  [ -n "$line" ] || die "$rel has not been deployed to $canary"
  id="$(cut -f3 <<<"$line")"
  local fails=0 groups arch
  groups="$(thing_groups "$thing")"
  grep -qw -- "$canary" <<<"$groups" || die "$thing is not in $canary (groups: '${groups:-none}')"
  ! grep -qw -- "$prod" <<<"$groups" || die "$thing is in both $canary and $prod"
  arch="$(thing_attr "$thing" arch)"
  [[ "$arch" =~ $ARCH_RE ]] || die "$thing has no valid arch attribute ('$arch')"

  local st; st="$(aws greengrassv2 list-effective-deployments --core-device-thing-name "$thing" \
      --query "effectiveDeployments[?deploymentId=='$id'].[coreDeviceExecutionStatus,modifiedTimestamp] | [0]" --output text)"
  local status="${st%%[[:space:]]*}" done_at="${st##*[[:space:]]}"
  if [ "$status" = SUCCEEDED ]; then log "deployment $id: SUCCEEDED on $thing"; else warn "deployment $id on $thing: '$status'"; fails=1; fi

  local installed c v row iv ls
  installed="$(aws greengrassv2 list-installed-components --core-device-thing-name "$thing" \
      --query 'installedComponents[].[componentName,componentVersion,lifecycleState]' --output text)"
  while read -r c v; do
    row="$(awk -v c="$c" '$1==c' <<<"$installed")"
    if [ -z "$row" ]; then warn "$c not installed"; fails=1; continue; fi
    read -r _ iv ls <<<"$row"
    [ "$iv" = "$v" ] || { warn "$c is $iv, release pins $v"; fails=1; }
    case "$c:$ls" in
      aws.*:RUNNING|aws.*:FINISHED|*:RUNNING) log "$c $iv $ls" ;;
      *) warn "$c lifecycle state $ls"; fails=1 ;;
    esac
  done < <(manifest_components "$svc" "$rel")

  local health; health="$(aws greengrassv2 get-core-device --core-device-thing-name "$thing" --query status --output text)"
  [ "$health" = HEALTHY ] && log "core device HEALTHY" || { warn "core device status $health"; fails=1; }

  if [ -n "$data" ]; then
    local since last; since="$(iso_to_epoch "$done_at" 2>/dev/null || iso_to_epoch "$(cut -f1 <<<"$line")")"
    last="$(aws s3api list-objects-v2 --bucket "$DATA_BUCKET" --prefix "$data/thing=$thing/dt=$(date -u +%F)/" \
        --query 'max_by(Contents, &LastModified).LastModified' --output text 2>/dev/null || true)"
    if [ -n "$last" ] && [ "$last" != None ] && [ "$(iso_to_epoch "$last")" -gt "$since" ]; then
      log "fresh $data upload at $last"
    else
      warn "no $data upload from $thing since the deployment completed (latest: ${last:-none})"; fails=1
    fi
  fi
  [ "$fails" = 0 ] || die "canary verification failed; do not promote $rel"
  cat > "$(canary_path "$svc" "$rel" "$arch")" <<EOF
RELEASE=$rel
THING=$thing
ARCH=$arch
DEPLOYMENT_ID=$id
MANIFEST_SHA256=$sha
VERIFIED_AT=$(now_iso)
VERIFIED_BY=$FLEET_ACTOR
EOF
  log "Canary verified on $arch. Production needs every architecture in $prod verified; then: iotctl release deploy $prod $rel"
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
  services) cmd_services "$@" ;;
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
