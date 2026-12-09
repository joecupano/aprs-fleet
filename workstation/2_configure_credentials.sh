#!/bin/bash
#
# 2. Configure short-lived administrator credentials (IAM Identity Center / SSO).
#
# Run on the administrator's workstation, never on the management station.
#
# PREREQUISITE, done by hand in the AWS console before this script: IAM Identity Center
# must already be set up. This script only signs in to it; it creates nothing. The browser
# page asks you to sign in as an Identity Center USER (not an IAM user, not the root user),
# so these must exist first:
#   - the AWS Organization with the fleet and TEAM member accounts
#   - IAM Identity Center enabled as an organization instance
#   - the groups, and your user in IoTFleetAdmins and IoTFleetOrgAdmins
#     (accept the invitation email, set a password, register MFA)
#   - permission sets AdministratorAccess and IoTFleetOrgAdministrator, assigned to those groups
# Click-by-click instructions: docs/FIRST-TIME-SETUP.md, Part 2 (Steps 2.1 to 2.9).
#
# You need your AWS access portal URL before you start. Find it in the AWS console:
#   IAM Identity Center > Dashboard > "AWS access portal URL"
#   (it looks like https://d-xxxxxxxxxx.awsapps.com/start or https://<alias>.awsapps.com/start)
# The wizard cannot continue without it.
#
# Answers to the wizard's questions:
#   SSO session name:         fleet                 (any name; reused by `aws sso login`)
#   SSO start URL:            <the access portal URL above>
#   SSO region:               the region IAM Identity Center is enabled in (for example us-east-1)
#   SSO registration scopes:  (press Enter)
# A browser opens: approve the request. Then choose the FLEET member account (for example
# iot-fleet) and the AdministratorAccess role. Never the management account: Step 3.3 refuses it.
#   CLI default region:       us-east-1
#   CLI default output:       json
# The profile name is fixed to "fleet", which the later scripts expect.
#
#   workstation/2_configure_credentials.sh --org
# configures a second profile, "fleet-org", for the Organization's MANAGEMENT account
# (choose that account and the IoTFleetOrgAdministrator permission set in the wizard). Only workstation/setup-org.sh
# uses it. Reuse the same SSO session name (fleet): one sign-in serves both profiles.
#
# Running on a VM, VDI, or over SSH (no local browser)?
#   The normal flow opens a browser and waits for a localhost callback that never arrives.
#   Pass --use-device-code to use the RFC 8628 device authorization flow instead: the script
#   prints a URL and a short code; open the URL in any browser on any machine, enter the
#   code, approve, and the CLI completes — no localhost callback needed.
#
# The session lasts several hours. When commands fail with "Token has expired", run:
#   aws sso login --profile fleet
#   (add --use-device-code if you are on a VM/VDI/SSH session)
#
set -euo pipefail

PROFILE=fleet
DEVICE_CODE=false

for arg in "$@"; do
  case "$arg" in
    --use-device-code) DEVICE_CODE=true ;;
    --org) PROFILE=fleet-org ;;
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

command -v aws >/dev/null || { echo "ERROR: aws not found; run workstation/1_install_aws-cli.sh first" >&2; exit 1; }

if aws configure list-profiles | grep -qx "$PROFILE"; then
  echo "Profile '$PROFILE' already exists; logging in again."
  sso_login
else
  if $DEVICE_CODE; then
    aws configure sso --profile "$PROFILE" --use-device-code
  else
    aws configure sso --profile "$PROFILE"
  fi
fi

aws configure list-profiles | grep -qx "$PROFILE" \
  || { echo "ERROR: profile '$PROFILE' was not created (was the SSO start URL left blank?). Re-run." >&2; exit 1; }

# The CLI default region must not be empty: commands typed by hand would fail with
# "Invalid endpoint: https://iot..amazonaws.com". The scripts use AWS_REGION from env.sh.
if [ -z "$(aws configure get region --profile "$PROFILE" 2>/dev/null || true)" ]; then
  aws configure set region "${AWS_REGION:-us-east-1}" --profile "$PROFILE"
  echo "No default region was set for '$PROFILE'; set it to ${AWS_REGION:-us-east-1}."
fi

# No pager: commands typed by hand would otherwise stop at a ":" prompt until you press q.
aws configure set cli_pager "" --profile "$PROFILE"

# Check it worked
AWS_PROFILE=$PROFILE aws sts get-caller-identity

echo
if [ "$PROFILE" = fleet ]; then
  echo "In each new shell before the next scripts: export AWS_PROFILE=$PROFILE"
  echo "(workstation/3_create_folder-n-environment.sh already defaults to it.)"
else
  echo "Only workstation/setup-org.sh uses this profile (it passes --profile $PROFILE itself)."
fi
