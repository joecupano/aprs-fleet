#!/bin/bash 
cd "$(dirname "$0")" || exit 1   # run from the repo root, wherever it lives
source ./env.sh

# WORKSTATION
cat > releases/deploy.sh <<'EOF'
# Usage: deploy_ring <APRS-Ring0|APRS-Ring1> <release-name>     e.g. deploy_ring APRS-Ring0 r1
deploy_ring () {
  export RING=$1 REL=$2
  source releases/${REL}.env                          # your component versions (+ pinned AWS versions, if set)
  [ -z "${NUCLEUS_VERSION:-}" ] && source releases/aws-latest.sh
  export MYCALL=${MYCALL:-N0CALL}
  envsubst < deployments/ring.json.tmpl > /tmp/deploy-$RING.json
  jq . /tmp/deploy-$RING.json > /dev/null || { echo "Deployment JSON is invalid"; return 1; }
  aws greengrassv2 create-deployment --cli-input-json file:///tmp/deploy-$RING.json
}
EOF
source releases/deploy.sh
