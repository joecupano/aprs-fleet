# shellcheck shell=bash
# CloudTrail and access-alert helpers shared by workstation/9_create_access-controls.sh
# (fleet account) and workstation/setup-org.sh (management account). Source after
# lib/common.sh. Every AWS call goes through "${AWSC[@]}", which the caller sets
# (for example AWSC=(aws) or AWSC=(aws --profile fleet-org)).

# Read the IAM Identity Center region of a CLI profile: its sso_region, or the
# sso_region of its sso-session. IDC_REGION overrides. Prints nothing if unknown.
idc_region_of() {
  if [ -n "${IDC_REGION:-}" ]; then echo "$IDC_REGION"; return; fi
  python3 -I - "${AWS_CONFIG_FILE:-$HOME/.aws/config}" "$1" <<'EOF'
import configparser, sys
c = configparser.RawConfigParser(); c.read(sys.argv[1])
sec = "profile " + sys.argv[2]
r = c.get(sec, "sso_region", fallback="") if c.has_section(sec) else ""
if not r and c.has_option(sec, "sso_session"):
    r = c.get("sso-session " + c.get(sec, "sso_session"), "sso_region", fallback="")
print(r)
EOF
}

# ensure_trail <trail> <bucket> <bucket policy file> [org]
# Make sure CloudTrail records this account's API calls (EventBridge sees them
# only while a trail logs them). An existing multi-region trail that is logging
# is used as is; in a member account, an organization trail counts. Otherwise
# create <bucket> and <trail> (multi-region, global events, log file
# validation); "org" makes it an organization trail (management account only).
ensure_trail() {
  local trail="$1" bucket="$2" pol="$3" org="${4:-}" arn isorg
  while read -r arn isorg; do
    [ -n "$arn" ] && [ "$arn" != None ] || continue
    [ "${arn##*/}" != "$trail" ] || continue
    if [ "$isorg" = True ] && [ -z "$org" ]; then
      log "using the organization trail ${arn##*/}"; return 0
    fi
    if [ "$("${AWSC[@]}" cloudtrail get-trail-status --name "$arn" --query IsLogging --output text)" = True ]; then
      log "using the existing multi-region trail ${arn##*/}"; return 0
    fi
  done < <("${AWSC[@]}" cloudtrail describe-trails \
             --query 'trailList[?IsMultiRegionTrail==`true`].[TrailARN,IsOrganizationTrail]' --output text)
  if "${AWSC[@]}" s3api head-bucket --bucket "$bucket" 2>/dev/null; then
    log "$bucket exists"
  elif [ "$AWS_REGION" = us-east-1 ]; then
    "${AWSC[@]}" s3api create-bucket --bucket "$bucket" --region "$AWS_REGION" >/dev/null
  else
    "${AWSC[@]}" s3api create-bucket --bucket "$bucket" --region "$AWS_REGION" \
      --create-bucket-configuration LocationConstraint="$AWS_REGION" >/dev/null
  fi
  "${AWSC[@]}" s3api put-public-access-block --bucket "$bucket" \
    --public-access-block-configuration BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
  "${AWSC[@]}" s3api put-bucket-encryption --bucket "$bucket" \
    --server-side-encryption-configuration '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"},"BucketKeyEnabled":true}]}'
  "${AWSC[@]}" s3api put-bucket-policy --bucket "$bucket" --policy "file://$pol"
  if [ -z "$("${AWSC[@]}" cloudtrail describe-trails --trail-name-list "$trail" --query 'trailList[0].Name' --output text 2>/dev/null | grep -v None)" ]; then
    "${AWSC[@]}" cloudtrail create-trail --name "$trail" --s3-bucket-name "$bucket" --is-multi-region-trail \
      --include-global-service-events --enable-log-file-validation ${org:+--is-organization-trail} >/dev/null
    log "created ${org:+organization }trail $trail"
  fi
  "${AWSC[@]}" cloudtrail start-logging --name "$trail"
  log "trail $trail is logging to $bucket"
}

# ensure_alerts <email> <alerts dir> <policy dir> "<regions>" <kind>...
# In each region: SNS topic iot-fleet-access-alerts (email subscription) and one
# EventBridge rule iot-fleet-access-<kind> per kind, from <alerts dir>/<kind>.json.
# The topic policy is rendered for ACCOUNT_ID, so set it to this account.
ensure_alerts() {
  local email="$1" A="$2" P="$3" regions="$4" region topic k; shift 4
  for region in $(printf '%s\n' $regions | sort -u); do
    topic="$("${AWSC[@]}" --region "$region" sns create-topic --name iot-fleet-access-alerts --query TopicArn --output text)"
    fleetpy render-policy alert-topic --topic "$topic" --out "$P/alert-topic-$region.json"
    "${AWSC[@]}" --region "$region" sns set-topic-attributes --topic-arn "$topic" --attribute-name Policy \
      --attribute-value "file://$P/alert-topic-$region.json"
    if ! "${AWSC[@]}" --region "$region" sns list-subscriptions-by-topic --topic-arn "$topic" \
           --query "Subscriptions[?Protocol=='email'].Endpoint" --output text | tr '\t' '\n' | grep -qxF "$email"; then
      "${AWSC[@]}" --region "$region" sns subscribe --topic-arn "$topic" --protocol email --notification-endpoint "$email" >/dev/null
      log "$region: confirm the subscription email AWS sent to $email (one per region and account)"
    fi
    for k in "$@"; do
      "${AWSC[@]}" --region "$region" events put-rule --name "iot-fleet-access-$k" --state ENABLED \
        --description "IoT fleet access alert: $k" --event-pattern "file://$A/$k.json" >/dev/null
      cat > "$A/targets-$region-$k.json" <<EOF
[{"Id": "email", "Arn": "$topic",
  "InputTransformer": {
    "InputPathsMap": {"event": "\$.detail.eventName", "who": "\$.detail.userIdentity.arn",
                      "role": "\$.detail.requestParameters.roleArn", "src": "\$.detail.sourceIPAddress",
                      "time": "\$.time", "region": "\$.region", "account": "\$.account"},
    "InputTemplate": "\"IoT fleet access alert ($k): <event> by <who> <role> from <src> at <time> in account <account>, <region>. Check CloudTrail.\""}}]
EOF
      "${AWSC[@]}" --region "$region" events put-targets --rule "iot-fleet-access-$k" --targets "file://$A/targets-$region-$k.json" >/dev/null
    done
    log "$region: alerts enabled ($(printf 'iot-fleet-access-%s ' "$@"| sed 's/ $//'))"
  done
}
