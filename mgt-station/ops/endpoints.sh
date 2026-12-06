#!/usr/bin/env bash
# Look up this account's AWS IoT endpoints and record them for the station
# (approved Pis receive them with their certificate). Run once after the AWS
# bootstrap, through: iotctl endpoints
set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(cd "$(dirname "$0")/.." && pwd)/lib/common.sh"
load_env
data="$(aws iot describe-endpoint --endpoint-type iot:Data-ATS --query endpointAddress --output text)"
cred="$(aws iot describe-endpoint --endpoint-type iot:CredentialProvider --query endpointAddress --output text)"
[[ "$data" =~ ^[a-z0-9]+-ats\.iot\.[a-z0-9-]+\.amazonaws\.com$ ]] || die "unexpected data endpoint '$data'"
[[ "$cred" =~ ^[a-z0-9]+\.credentials\.iot\.[a-z0-9-]+\.amazonaws\.com$ ]] || die "unexpected credentials endpoint '$cred'"
printf 'IOT_DATA_EP=%s\nIOT_CRED_EP=%s\n' "$data" "$cred" > "$FLEET_STATE_DIR/endpoints.env"
cat "$FLEET_STATE_DIR/endpoints.env"
