#!/usr/bin/env bash
# Read-only device views (run through: iotctl status|data|health <thing>).
#   status <thing>   platform, rings, effective deployments and installed components
#   data <thing>     this device's objects in S3 under every service's data prefix
#   health <thing>   core device status and the last 30 minutes of component logs
set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(cd "$(dirname "$0")/.." && pwd)/lib/common.sh"
# shellcheck source=../lib/iot.sh
source "$FLEET_ROOT/lib/iot.sh"
what="${1:-}" thing="${2:-}"
need_thing "$thing"; load_env
case "$what" in
  status)
    echo "platform: $(thing_attr "$thing" platform)  arch: $(thing_attr "$thing" arch)  rings: $(thing_groups "$thing" | tr '\t' ' ')"
    aws greengrassv2 list-effective-deployments --core-device-thing-name "$thing" \
      --query 'effectiveDeployments[].[deploymentName,coreDeviceExecutionStatus,reason]' --output table
    aws greengrassv2 list-installed-components --core-device-thing-name "$thing" \
      --query 'installedComponents[].[componentName,componentVersion,lifecycleState]' --output table ;;
  data)
    require_vars DATA_BUCKET
    for p in $(registry_data_prefixes); do
      echo "== s3://${DATA_BUCKET}/$p/thing=${thing}/"
      aws s3 ls "s3://${DATA_BUCKET}/$p/thing=${thing}/" --recursive --human-readable | tail || true
    done ;;
  health)
    aws greengrassv2 get-core-device --core-device-thing-name "$thing" \
      --query '{status:status,lastSeen:lastStatusUpdateTimestamp,platform:platform}'
    for g in $(aws logs describe-log-groups --log-group-name-prefix /aws/greengrass/ --query 'logGroups[].logGroupName' --output text); do
      aws logs filter-log-events --log-group-name "$g" --log-stream-name-prefix "" --filter-pattern "\"$thing\"" \
        --start-time "$(( ($(date +%s) - 1800) * 1000 ))" --query 'events[].message' --output text 2>/dev/null | tail -20 || true
    done ;;
  *) echo "usage: status|data|health <thing>" >&2; exit 2 ;;
esac
