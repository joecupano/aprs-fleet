#!/bin/bash 
cd "$(dirname "$0")" || exit 1   # run from the repo root, wherever it lives
source ./env.sh

#
# 5.3 Claim certificate and policy
# The claim certificate is a temporary credential baked into the Pi image. It can only
# use the enrollment topics to request a real certificate from AWS IoT Core.
#

# WORKSTATION
# Policy: the claim cert may ONLY use the two enrollment topics
cat > iot/claim-policy.json.tmpl <<'EOF'
{"Version":"2012-10-17","Statement":[
 {"Effect":"Allow","Action":"iot:Connect","Resource":"*"},
 {"Effect":"Allow","Action":["iot:Publish","iot:Receive"],"Resource":[
   "arn:aws:iot:${AWS_REGION}:${ACCOUNT_ID}:topic/$aws/certificates/create/*",
   "arn:aws:iot:${AWS_REGION}:${ACCOUNT_ID}:topic/$aws/provisioning-templates/${FP_TEMPLATE}/provision/*"]},
 {"Effect":"Allow","Action":"iot:Subscribe","Resource":[
   "arn:aws:iot:${AWS_REGION}:${ACCOUNT_ID}:topicfilter/$aws/certificates/create/*",
   "arn:aws:iot:${AWS_REGION}:${ACCOUNT_ID}:topicfilter/$aws/provisioning-templates/${FP_TEMPLATE}/provision/*"]}
]}
EOF
# envsubst fills in only the listed variables, leaving the literal "$aws" topic prefix untouched
envsubst '${AWS_REGION} ${ACCOUNT_ID} ${FP_TEMPLATE}' < iot/claim-policy.json.tmpl > iot/claim-policy.json
aws iot create-policy --policy-name $CLAIM_POLICY --policy-document file://iot/claim-policy.json

# Create the claim certificate + private key, and attach the policy
CLAIM_ARN=$(aws iot create-keys-and-certificate --set-as-active \
  --certificate-pem-outfile device/claim-certs/claim.pem.crt \
  --public-key-outfile device/claim-certs/claim.public.pem.key \
  --private-key-outfile device/claim-certs/claim.private.pem.key \
  --query certificateArn --output text)
aws iot attach-policy --policy-name $CLAIM_POLICY --target $CLAIM_ARN
echo $CLAIM_ARN > device/claim-certs/claim.arn

# Amazon's root CA, which the Pi uses to verify it is talking to the real AWS
curl -fsSL -o device/claim-certs/AmazonRootCA1.pem https://www.amazontrust.com/repository/AmazonRootCA1.pem
ls -l device/claim-certs/
