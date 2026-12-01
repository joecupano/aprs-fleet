#!/bin/bash 
cd "$(dirname "$0")" || exit 1   # run from the repo root, wherever it lives
source ./env.sh
THING="${1:?Usage: $0 <thing-name, e.g. aprs-pi-1a2b3c4d>}"   # your Pi's name from section 8.3

#
# 10. Verify End-to-End
# Wait 10–15 minutes after the deployment succeeds, so some APRS packets are heard and one upload cycle runs.
#
# 1. Data in S3 (the actual goal):
#

# WORKSTATION
aws s3 ls s3://${DATA_BUCKET}/aprs/ --recursive --human-readable | tail
# Download today's file and look at it
aws s3 cp s3://${DATA_BUCKET}/aprs/thing=${THING}/dt=$(date -u +%F)/${THING}_$(date -u +%F).csv - | head
