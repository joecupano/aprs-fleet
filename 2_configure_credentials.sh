#!/bin/bash

# WORKSTATION
aws configure sso
#   SSO session name:        aprs
#   SSO start URL:           https://d-xxxxxxxxxx.awsapps.com/start   (from section 3.2)
#   SSO region:              us-east-1
#   SSO registration scopes: (press Enter)
# A browser opens: approve the request. Then choose your account and AdministratorAccess.
#   CLI default region:      us-east-1
#   CLI default output:      json
#   Profile name:            aprs

# Your session lasts several hours. When commands start failing with Token has 
# expired, run aws sso login --profile aprs

# Check it worked
export AWS_PROFILE=aprs
aws sts get-caller-identity
