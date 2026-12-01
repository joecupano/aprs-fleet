#!/bin/bash 
cd "$(dirname "$0")" || exit 1   # run from the repo root, wherever it lives
source ./env.sh

#
# 5. Fleet Provisioning (one-time)
# The problem this solves: every Pi needs its own certificate, but you don’t want to
# create certificates by hand for each one. Instead, you bake one claim certificate into
# the SD-card image. Its only permission is “ask AWS for a real identity”. On first boot,
# the Pi uses it to obtain a unique certificate, is registered as a thing, joins a
# thing group, and from then on uses only its own certificate.
#
# 5.1 Provisioning role
# This role lets the IoT service create things and certificates on your behalf when a
# device enrolls.
#

# WORKSTATION
cat > iam/fp-trust.json <<'EOF'
{"Version":"2012-10-17","Statement":[{"Effect":"Allow",
 "Principal":{"Service":"iot.amazonaws.com"},"Action":"sts:AssumeRole"}]}
EOF
aws iam create-role --role-name $FP_ROLE --assume-role-policy-document file://iam/fp-trust.json
aws iam attach-role-policy --role-name $FP_ROLE \
  --policy-arn arn:aws:iam::aws:policy/service-role/AWSIoTThingsRegistration
