#!/bin/bash 
cd "$(dirname "$0")" || exit 1   # run from the repo root, wherever it lives
source ./env.sh
THING="${1:?Usage: $0 <thing-name, e.g. aprs-pi-1a2b3c4d>}"   # your Pi's name from section 8.3

# WORKSTATION
aws greengrassv2 get-core-device --core-device-thing-name $THING \
  --query '{status:status,lastSeen:lastStatusUpdateTimestamp,platform:platform}'
aws logs tail /aws/greengrass/UserComponent/${AWS_REGION}/com.ne2z.aprs.Receiver --since 30m
aws logs tail /aws/greengrass/UserComponent/${AWS_REGION}/com.ne2z.aprs.Uploader --since 30m
