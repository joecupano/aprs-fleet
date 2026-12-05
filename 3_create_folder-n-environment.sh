#!/bin/bash
#
# Creates the working folders and env.sh (resource names).
# An existing env.sh is preserved; pass --force to regenerate it.
#
# (us-east-1 is the one region where create-bucket must not be
# given a location constraint; step 4 handles that.)

# WORKSTATION
set -euo pipefail
cd "$(dirname "$0")" || exit 1
[ ! -e /etc/iot-fleet/station.env ] || { echo "ERROR: this is an AWS bootstrap step: run it on the administrator workstation (with your SSO login), not on the management station (docs/FIRST-TIME-SETUP.md, Part 2)" >&2; exit 1; }   # repo root
mkdir -p ./{iam,iot,releases,build}
install -d -m 0700 ./ssh

if [ -f env.sh ] && [ "${1:-}" != "--force" ]; then
  echo "env.sh already exists; leaving it unchanged (use --force to regenerate)."
else
cat > env.sh <<'ENV'
# Source this in every new terminal:  source <repo>/env.sh
export AWS_PROFILE=${AWS_PROFILE:-aprs}
export AWS_REGION=${AWS_REGION:-us-east-1}        # change if you chose another region
export ACCOUNT_ID=${ACCOUNT_ID:-$(aws sts get-caller-identity --query Account --output text)}
export DATA_BUCKET=aprs-sigint-data-${ACCOUNT_ID}
export ART_BUCKET=aprs-gg-artifacts-${ACCOUNT_ID}
export TES_ROLE=GreengrassV2TokenExchangeRole
export TES_ALIAS=GreengrassV2TokenExchangeRoleAlias
export DEVICE_POLICY=APRSCoreDevicePolicy         # scoped per-device IoT policy (step 6)
cd "$(dirname "${BASH_SOURCE[0]}")"               # repo root (this file's folder)
ENV
fi

source ./env.sh
source lib/common.sh
require_member_account "$ACCOUNT_ID"
echo "Account: $ACCOUNT_ID (member of the Organization)  Region: $AWS_REGION  Data bucket: $DATA_BUCKET"
