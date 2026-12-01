#!/bin/bash 
cd "$(dirname "$0")" || exit 1   # run from the repo root, wherever it lives
source ./env.sh

#
# 7.3 Publish the components
#
# “Publishing” uploads the artifacts to your artifacts bucket and registers the recipe
# with the Greengrass service. Nothing reaches any device yet. Artifacts are in the
# components folder.
#

# WORKSTATION
cat > releases/publish.sh <<'EOF'
# Usage: publish_component <component-folder-name> <version>
publish_component () {
  local C=$1 V=$2 D=components/$1
  for f in $(ls $D | grep -v recipe.yaml); do
    aws s3 cp $D/$f s3://${ART_BUCKET}/${C}/${V}/$f
  done
  sed "s/ART_BUCKET/${ART_BUCKET}/g" $D/recipe.yaml > /tmp/${C}-${V}.yaml
  aws greengrassv2 create-component-version --inline-recipe fileb:///tmp/${C}-${V}.yaml
}
EOF
source releases/publish.sh

publish_component com.ne2z.aprs.Receiver 1.0.0
publish_component com.ne2z.aprs.Uploader 1.0.0

# Check it worked:

# WORKSTATION
aws greengrassv2 list-components --scope PRIVATE \
  --query 'components[].{name:componentName,latest:latestVersion.componentVersion}' --output table
aws greengrassv2 describe-component \
  --arn arn:aws:greengrass:${AWS_REGION}:${ACCOUNT_ID}:components:com.ne2z.aprs.Receiver:versions:1.0.0 \
  --query 'status.componentState'
