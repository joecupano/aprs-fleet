#!/bin/bash 

# Usage: ./15_copy_files-to-py.sh <pi-user>@<pi-address>
PI="${1:?Usage: $0 <pi-user>@<pi-address>}"
cd "$(dirname "$0")" || exit 1   # repo root
grep -q '^IOT_DATA_EP=[a-z0-9]' device/fleet.env || { echo "device/fleet.env not generated: run ./9_show_iot-endpoints.sh"; exit 1; }
[ -f device/claim-certs/claim.pem.crt ] || { echo "device/claim-certs missing: run ./12_claim_certificate-and-policy.sh"; exit 1; }

# WORKSTATION
chmod +x device/bootstrap.sh
scp -r device "$PI":/tmp/aprs-bootstrap
