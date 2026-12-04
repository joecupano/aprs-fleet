#!/bin/bash
#
# 2. Configure short-lived administrator credentials (IAM Identity Center / SSO).
#
# Run on the administrator's workstation, never on the management station.
#
# IAM Identity Center must already be set up (user, AdministratorAccess permission set,
# account assignment). See docs/FIRST-TIME-SETUP.md, Part 2, step 2, for how, and for where each answer comes from.
#
# You need your AWS access portal URL before you start. Find it in the AWS console:
#   IAM Identity Center > Dashboard > "AWS access portal URL"
#   (it looks like https://d-xxxxxxxxxx.awsapps.com/start or https://<alias>.awsapps.com/start)
# The wizard cannot continue without it.
#
# Answers to the wizard's questions:
#   SSO session name:         aprs                 (any name; reused by `aws sso login`)
#   SSO start URL:            <the access portal URL above>
#   SSO region:               the region IAM Identity Center is enabled in (for example us-east-1)
#   SSO registration scopes:  (press Enter)
# A browser opens: approve the request. Then choose your account and the AdministratorAccess role.
#   CLI default region:       us-east-1
#   CLI default output:       json
# The profile name is fixed to "aprs", which the later scripts expect.
#
# The session lasts several hours. When commands fail with "Token has expired", run:
#   aws sso login --profile aprs
#
set -euo pipefail

PROFILE=aprs

command -v aws >/dev/null || { echo "ERROR: aws not found; run ./1_install_aws-cli.sh first" >&2; exit 1; }

if aws configure list-profiles | grep -qx "$PROFILE"; then
  echo "Profile '$PROFILE' already exists; logging in again."
  aws sso login --profile "$PROFILE"
else
  aws configure sso --profile "$PROFILE"
fi

aws configure list-profiles | grep -qx "$PROFILE" \
  || { echo "ERROR: profile '$PROFILE' was not created (was the SSO start URL left blank?). Re-run." >&2; exit 1; }

# Check it worked
AWS_PROFILE=$PROFILE aws sts get-caller-identity

echo
echo "In each new shell before the next scripts: export AWS_PROFILE=$PROFILE"
echo "(3_create_folder-n-environment.sh already defaults to it.)"
