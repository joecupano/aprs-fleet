#!/bin/bash
#
# Step 3.6: Token Exchange role and role alias
# Pis never hold AWS keys: each presents its certificate to the IoT credentials
# provider and receives temporary credentials for this role. The scoped inline
# policy IoTFleetTESScoped (build/policies/tes.json) is the complete list of
# what device software can do in AWS:
#   - read only fleet component artifacts; artifact writes explicitly denied
#   - upload only under <data prefix>/thing=${credentials-iot:ThingName}/ for each
#     service DATA_PREFIX in mgt-station/services/ (the thing attached to the
#     calling certificate, supplied by the credentials provider)
#   - write only its own Greengrass log streams
#
# Safe to re-run. Re-run after adding a service with a DATA_PREFIX.
#
# WORKSTATION
set -euo pipefail
cd "$(dirname "$0")" || exit 1
source lib/common.sh
bootstrap_env
require_vars AWS_REGION ACCOUNT_ID TES_ROLE TES_ALIAS
lib/policy.sh render --out build/policies >/dev/null

if aws iam get-role --role-name "$TES_ROLE" >/dev/null 2>&1; then
  aws iam update-assume-role-policy --role-name "$TES_ROLE" --policy-document file://build/policies/tes-trust.json
else
  aws iam create-role --role-name "$TES_ROLE" --assume-role-policy-document file://build/policies/tes-trust.json
fi
aws iam put-role-policy --role-name "$TES_ROLE" --policy-name IoTFleetTESScoped \
  --policy-document file://build/policies/tes.json

# The role alias is the name devices use to ask for this role
if ! aws iot describe-role-alias --role-alias "$TES_ALIAS" >/dev/null 2>&1; then
  aws iot create-role-alias --role-alias "$TES_ALIAS" \
    --role-arn "arn:aws:iam::${ACCOUNT_ID}:role/${TES_ROLE}" --credential-duration-seconds 3600
fi
