#!/bin/bash 
cd "$(dirname "$0")" || exit 1   # run from the repo root, wherever it lives
source ./env.sh

#
# 4.5 Thing groups (deployment rings)
# What and why: two groups. New software goes to the small canary group APRS-Ring0 first,
# and to APRS-Ring1 (everything else) once it has proven itself. A device belongs to
# exactly one of these groups.
#

# WORKSTATION
aws iot create-thing-group --thing-group-name APRS-Ring0 \
  --thing-group-properties thingGroupDescription="Canary APRS receivers"
aws iot create-thing-group --thing-group-name APRS-Ring1 \
  --thing-group-properties thingGroupDescription="Production APRS receivers"
