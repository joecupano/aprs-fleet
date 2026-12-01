#!/bin/bash 
cd "$(dirname "$0")" || exit 1   # run from the repo root, wherever it lives
source ./env.sh

#
# 4.6 Look up your endpoints
# What and why: every AWS account has its own IoT hostnames. The Pis need two of them.
# They are saved to device/fleet.env, which goes onto every Pi.
#

# WORKSTATION
IOT_DATA_EP=$(aws iot describe-endpoint --endpoint-type iot:Data-ATS --query endpointAddress --output text)
IOT_CRED_EP=$(aws iot describe-endpoint --endpoint-type iot:CredentialProvider --query endpointAddress --output text)

cat > device/fleet.env <<EOF
AWS_REGION=${AWS_REGION}
IOT_DATA_EP=${IOT_DATA_EP}
IOT_CRED_EP=${IOT_CRED_EP}
TES_ALIAS=${TES_ALIAS}
FP_TEMPLATE=${FP_TEMPLATE}
EOF
cat device/fleet.env
