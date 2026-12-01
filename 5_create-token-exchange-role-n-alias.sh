#!/bin/bash
cd "$(dirname "$0")" || exit 1   # run from the repo root, wherever it lives
source ./env.sh

#
# 4.2 Token Exchange role and role alias
# What and why: the Pis never hold AWS keys. Instead, each Pi presents its certificate
# to IoT Core’s credentials provider, which hands back temporary credentials for this
# IAM role. The role’s policy is the complete list of what device software can do in AWS:
#

# WORKSTATION
# Trust policy: WHO may assume the role (the IoT credentials provider)
cat > iam/tes-trust.json <<'EOF'
{"Version":"2012-10-17","Statement":[{"Effect":"Allow",
 "Principal":{"Service":"credentials.iot.amazonaws.com"},"Action":"sts:AssumeRole"}]}
EOF

# Permission policy: WHAT the role may do
cat > iam/tes-policy.json <<EOF
{"Version":"2012-10-17","Statement":[
 {"Sid":"Artifacts","Effect":"Allow","Action":["s3:GetObject","s3:GetBucketLocation"],
  "Resource":["arn:aws:s3:::${ART_BUCKET}","arn:aws:s3:::${ART_BUCKET}/*"]},
 {"Sid":"DataUpload","Effect":"Allow","Action":["s3:PutObject"],
  "Resource":"arn:aws:s3:::${DATA_BUCKET}/aprs/*"},
 {"Sid":"Logs","Effect":"Allow","Action":["logs:CreateLogGroup","logs:CreateLogStream",
  "logs:PutLogEvents","logs:DescribeLogStreams"],"Resource":"arn:aws:logs:*:*:*"},
 {"Sid":"SSMRegister","Effect":"Allow","Action":["ssm:AddTagsToResource","ssm:RegisterManagedInstance"],"Resource":"*"},
 {"Sid":"SSMPassRole","Effect":"Allow","Action":"iam:PassRole",
  "Resource":"arn:aws:iam::${ACCOUNT_ID}:role/${SSM_ROLE}"}
]}
EOF

aws iam create-role --role-name $TES_ROLE --assume-role-policy-document file://iam/tes-trust.json
aws iam put-role-policy --role-name $TES_ROLE --policy-name APRSFleetTESAccess --policy-document file://iam/tes-policy.json

# The role alias is the name devices use to ask for this role
aws iot create-role-alias --role-alias $TES_ALIAS \
  --role-arn arn:aws:iam::${ACCOUNT_ID}:role/${TES_ROLE} --credential-duration-seconds 3600
