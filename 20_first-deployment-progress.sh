#!/bin/bash 
cd "$(dirname "$0")" || exit 1   # run from the repo root, wherever it lives
source ./env.sh

# WORKSTATION
THING="${1:?Usage: $0 <thing-name, e.g. aprs-pi-1a2b3c4d>}"   # your Pi's name from section 8.3
aws greengrassv2 list-effective-deployments --core-device-thing-name $THING \
  --query 'effectiveDeployments[].[deploymentName,coreDeviceExecutionStatus,reason]' --output table
aws greengrassv2 list-installed-components --core-device-thing-name $THING \
  --query 'installedComponents[].[componentName,componentVersion,lifecycleState]' --output table

