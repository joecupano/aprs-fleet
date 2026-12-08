#!/bin/bash
#
# Step 3.8: Thing groups (deployment rings), from the service registry
# (mgt-station/services/<svc>/service.conf). Every service has a small canary
# ring <Service>-Canary and a production ring <Service>-Prod; new software goes
# to the canary first. Every device is in exactly one Base ring (platform
# components) and in exactly one service ring (one service per device). Re-run after adding
# a service to create its rings; existing groups are left as they are.
#
# WORKSTATION
set -euo pipefail
cd "$(dirname "$0")" || exit 1
source lib/common.sh
bootstrap_env
create_group() {
  aws iot describe-thing-group --thing-group-name "$1" >/dev/null 2>&1 && { log "$1 exists"; return; }
  aws iot create-thing-group --thing-group-name "$1" --thing-group-properties thingGroupDescription="$2" \
    --tags Key=fleet,Value=iot-fleet >/dev/null
  log "created $1"
}
while IFS=$'\t' read -r _dir name _data desc; do
  create_group "$name-Canary" "Canary: $desc"
  create_group "$name-Prod" "Production: $desc"
done < <(fleetpy services)
