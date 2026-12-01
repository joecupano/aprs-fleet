#!/bin/bash 
cd "$(dirname "$0")" || exit 1   # run from the repo root, wherever it lives
source ./env.sh

#
# 5.2 Provisioning template
# The template is the recipe IoT Core follows when a new Pi enrolls: create a thing
# with the name the Pi asks for, put it in the requested group, activate its new
# certificate, and attach the policy from section 4.4.
#

# WORKSTATION
cat > iot/fp-template.json <<EOF
{
  "Parameters": {
    "ThingName": {"Type": "String"},
    "ThingGroupName": {"Type": "String"},
    "AWS::IoT::Certificate::Id": {"Type": "String"}
  },
  "Resources": {
    "MyThing": {
      "Type": "AWS::IoT::Thing",
      "OverrideSettings": {"AttributePayload": "REPLACE", "ThingGroups": "REPLACE", "ThingTypeName": "REPLACE"},
      "Properties": {
        "ThingName": {"Ref": "ThingName"},
        "ThingGroups": [{"Ref": "ThingGroupName"}],
        "AttributePayload": {"role": "aprs-rx"}
      }
    },
    "GreengrassPolicy": {"Type": "AWS::IoT::Policy", "Properties": {"PolicyName": "${THING_POLICY}"}},
    "MyCertificate": {"Type": "AWS::IoT::Certificate",
      "Properties": {"CertificateId": {"Ref": "AWS::IoT::Certificate::Id"}, "Status": "Active"}}
  }
}
EOF

sleep 15   # let the new role propagate (section 4.2 note)
aws iot create-provisioning-template --template-name $FP_TEMPLATE \
  --provisioning-role-arn arn:aws:iam::${ACCOUNT_ID}:role/${FP_ROLE} \
  --template-body file://iot/fp-template.json --enabled
