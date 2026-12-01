#!/bin/bash 
cd "$(dirname "$0")" || exit 1   # run from the repo root, wherever it lives
source ./env.sh
source releases/deploy.sh       # defines deploy_ring (created by 18_deployment-helper.sh)

# WORKSTATION
export MYCALL=${MYCALL:-NE2Z-10}   # your callsign-SSID (override: MYCALL=XXX-10 ./19_...)
deploy_ring APRS-Ring0 r1
