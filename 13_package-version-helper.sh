#!/bin/bash 
cd "$(dirname "$0")" || exit 1   # run from the repo root, wherever it lives
source ./env.sh

# 
# 6. Package-Version Helper
#
# Greengrass components have versions, and a deployment
# must name exact versions. To spare you looking them up by hand, 
# this helper finds the latest version of each AWS-provided
# component and records your own components’ versions in a release file.
#

# WORKSTATION
cat > releases/r1.env <<'EOF'
# Release r1: versions of YOUR components
RX_VERSION=1.0.0
UP_VERSION=1.0.0
EOF

cat > releases/aws-latest.sh <<'EOF'
# Looks up the newest version of each AWS-provided component in your region
latest () {
  aws greengrassv2 list-component-versions \
    --arn arn:aws:greengrass:${AWS_REGION}:aws:components:$1 \
    --query 'componentVersions[0].componentVersion' --output text
}
export NUCLEUS_VERSION=$(latest aws.greengrass.Nucleus)
export TES_VERSION=$(latest aws.greengrass.TokenExchangeService)
export LOGMGR_VERSION=$(latest aws.greengrass.LogManager)
export SSMAGENT_VERSION=$(latest aws.greengrass.SystemsManagerAgent)
echo "Nucleus=$NUCLEUS_VERSION TES=$TES_VERSION LogManager=$LOGMGR_VERSION SSMAgent=$SSMAGENT_VERSION"
EOF

source releases/aws-latest.sh
