#!/bin/bash 

# Run after pi staged in Section 8.3 
cd "$(dirname "$0")" || exit 1   # run from the repo root, wherever it lives
source ./env.sh


# WORKSTATION
aws greengrassv2 list-core-devices \
  --thing-group-arn arn:aws:iot:${AWS_REGION}:${ACCOUNT_ID}:thinggroup/APRS-Ring0 --output table
