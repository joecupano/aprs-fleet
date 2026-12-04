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
# Running on a VM, VDI, or over SSH (no local browser)?
#   The normal flow opens a browser and waits for a localhost callback that never arrives.
#   Pass --device-code to use the RFC 8628 device authorization flow instead: the script
#   prints a URL and a short code; open the URL in any browser on any machine, enter the
#   code, approve, and the CLI completes — no localhost callback needed.
#
# The session lasts several hours. When commands fail with "Token has expired", run:
#   aws sso login --profile aprs
#   (add --use-device-code if you are on a VM/VDI/SSH session)
#
set -euo pipefail

PROFILE=aprs
DEVICE_CODE=false

for arg in "$@"; do
  case "$arg" in
    --device-code) DEVICE_CODE=true ;;
    *) echo "Unknown argument: $arg" >&2; exit 1 ;;
  esac
done

sso_login() {
  if $DEVICE_CODE; then
    aws sso login --profile "$PROFILE" --use-device-code
  else
    aws sso login --profile "$PROFILE"
  fi
}

command -v aws >/dev/null || { echo "ERROR: aws not found; run ./1_install_aws-cli.sh first" >&2; exit 1; }

if aws configure list-profiles | grep -qx "$PROFILE"; then
  echo "Profile '$PROFILE' already exists; logging in again."
  sso_login
else
  aws configure sso --profile "$PROFILE"
  # On a VM/VDI/SSH the configure step opens a browser that can't reach localhost.
  # The profile config is written before the browser opens, so we just re-run the
  # login with the right flow if --device-code was requested.
  if $DEVICE_CODE && aws configure list-profiles | grep -qx "$PROFILE"; then
    sso_login
  fi
fi

aws configure list-profiles | grep -qx "$PROFILE" \
  || { echo "ERROR: profile '$PROFILE' was not created (was the SSO start URL left blank?). Re-run." >&2; exit 1; }

# Check it worked
AWS_PROFILE=$PROFILE aws sts get-caller-identity

echo
echo "In each new shell before the next scripts: export AWS_PROFILE=$PROFILE"
echo "(3_create_folder-n-environment.sh already defaults to it.)"
