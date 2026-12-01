#!/bin/bash 
cd "$(dirname "$0")" || exit 1   # run from the repo root, wherever it lives
source ./env.sh

#
# 4.4 IoT policy for core devices
# What and why: this IoT policy is attached to every Pi’s certificate. It lets the Pi 
# connect to IoT Core, use the Greengrass service, and exchange its certificate for
# the role from section 4.2.
#

# WORKSTATION
cat > iot/thing-policy.json <<EOF
{"Version":"2012-10-17","Statement":[
 {"Effect":"Allow","Action":["iot:Connect","iot:Publish","iot:Subscribe","iot:Receive","greengrass:*"],"Resource":"*"},
 {"Effect":"Allow","Action":"iot:AssumeRoleWithCertificate",
  "Resource":"arn:aws:iot:${AWS_REGION}:${ACCOUNT_ID}:rolealias/${TES_ALIAS}"}
]}
EOF
aws iot create-policy --policy-name $THING_POLICY --policy-document file://iot/thing-policy.json
