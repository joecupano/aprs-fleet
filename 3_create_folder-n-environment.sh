#!/bin/bash

# (us-east-1 is the one region where create-bucket must not be
# given a location constraint, hence the if.)

# WORKSTATION
cd "$(dirname "$0")" || exit 1   # repo root
mkdir -p ./{iam,iot,deployments,device/claim-certs,releases} \
         ./components/com.ne2z.aprs.Receiver \
         ./components/com.ne2z.aprs.Uploader

cat > env.sh <<'EOF'
# Source this in every new terminal:  source <repo>/env.sh
export AWS_PROFILE=aprs
export AWS_REGION=us-east-1                       # change if you chose another region
export ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
export DATA_BUCKET=aprs-sigint-data-${ACCOUNT_ID}
export ART_BUCKET=aprs-gg-artifacts-${ACCOUNT_ID}
export TES_ROLE=GreengrassV2TokenExchangeRole
export TES_ALIAS=GreengrassV2TokenExchangeRoleAlias
export FP_ROLE=GreengrassFleetProvisioningRole
export FP_TEMPLATE=APRSFleetTemplate
export THING_POLICY=GreengrassV2IoTThingPolicy
export CLAIM_POLICY=GreengrassProvisioningClaimPolicy
export SSM_ROLE=APRSFleetSSMServiceRole
cd "$(dirname "${BASH_SOURCE[0]}")"               # repo root (this file's folder)
EOF

source ./env.sh
echo "Account: $ACCOUNT_ID  Region: $AWS_REGION  Data bucket: $DATA_BUCKET"
