#!/usr/bin/env bash
# Read-only device views (run through: iotctl status|data|health <thing>).
#   status <thing>   effective deployments and installed components
#   data <thing>     this device's APRS objects in S3; prints today's CSV head
#   health <thing>   core device status and the last 30 minutes of component logs
set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(cd "$(dirname "$0")/.." && pwd)/lib/common.sh"
what="${1:-}" thing="${2:-}"
need_thing "$thing"; load_env
case "$what" in
  status)
    aws greengrassv2 list-effective-deployments --core-device-thing-name "$thing" \
      --query 'effectiveDeployments[].[deploymentName,coreDeviceExecutionStatus,reason]' --output table
    aws greengrassv2 list-installed-components --core-device-thing-name "$thing" \
      --query 'installedComponents[].[componentName,componentVersion,lifecycleState]' --output table ;;
  data)
    require_vars DATA_BUCKET
    aws s3 ls "s3://${DATA_BUCKET}/aprs/thing=${thing}/" --recursive --human-readable | tail
    aws s3 cp "s3://${DATA_BUCKET}/aprs/thing=${thing}/dt=$(date -u +%F)/${thing}_$(date -u +%F).csv" - | head ;;
  health)
    aws greengrassv2 get-core-device --core-device-thing-name "$thing" \
      --query '{status:status,lastSeen:lastStatusUpdateTimestamp,platform:platform}'
    for g in $(aws logs describe-log-groups --log-group-name-prefix /aws/greengrass/ --query 'logGroups[].logGroupName' --output text); do
      aws logs filter-log-events --log-group-name "$g" --log-stream-name-prefix "" --filter-pattern "\"$thing\"" \
        --start-time "$(( ($(date +%s) - 1800) * 1000 ))" --query 'events[].message' --output text 2>/dev/null | tail -20 || true
    done ;;
  *) echo "usage: status|data|health <thing>" >&2; exit 2 ;;
esac
