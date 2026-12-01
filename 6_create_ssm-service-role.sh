#!/bin/bash 
cd "$(dirname "$0")" || exit 1   # run from the repo root, wherever it lives
source ./env.sh

#
# 4.3 SSM service role (for OS patching)
# What and why: Systems Manager needs its own role to manage the Pis as
# “hybrid managed nodes” (servers outside AWS).
#

# WORKSTATION
cat > iam/ssm-trust.json <<'EOF'
{"Version":"2012-10-17","Statement":[{"Effect":"Allow",
 "Principal":{"Service":"ssm.amazonaws.com"},"Action":"sts:AssumeRole"}]}
EOF
aws iam create-role --role-name $SSM_ROLE --assume-role-policy-document file://iam/ssm-trust.json
aws iam attach-role-policy --role-name $SSM_ROLE \
  --policy-arn arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore
