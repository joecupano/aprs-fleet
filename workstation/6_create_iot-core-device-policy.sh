#!/bin/bash
#
# Step 3.7: Scoped IoT policy for core devices ($DEVICE_POLICY)
# Attached to each Pi's own certificate. Every grant is bound to the thing the
# certificate is (exclusively) attached to, via ${iot:Connection.Thing.ThingName}:
#   - connect only as client <thing> / <thing>#N, and only if attached
#   - publish/receive only $aws/things/<thing>/{jobs,shadow,greengrass(v2)/health}
#   - subscribe only to the matching topic filters
#   - receive/subscribe only its own $aws/things/<thing>/tunnels/notify
#     (secure tunneling: the SSH patch transport)
#   - assume only the fleet TES role alias
#   - Greengrass deployment calls only for its own core device
# greengrass:ResolveComponentCandidates has no resource-level permissions, so
# it is the only Allow with Resource "*".
#
# Safe to re-run: if the policy exists and differs, a new default version is
# created (oldest non-default version pruned at the 5-version limit).
#
# WORKSTATION
set -euo pipefail
cd "$(dirname "$0")" || exit 1
source lib/common.sh
bootstrap_env
require_vars DEVICE_POLICY
lib/policy.sh render --out build/policies >/dev/null
P=build/policies/thing.json

if CUR="$(aws iot get-policy --policy-name "$DEVICE_POLICY" --query policyDocument --output text 2>/dev/null)"; then
  printf '%s' "$CUR" > build/policies/thing.current.json
  if fleetpy json-equal build/policies/thing.current.json "$P"; then
    log "$DEVICE_POLICY is up to date"
  else
    VERSIONS="$(aws iot list-policy-versions --policy-name "$DEVICE_POLICY" --query 'length(policyVersions)' --output text)"
    if [ "$VERSIONS" -ge 5 ]; then
      OLD="$(aws iot list-policy-versions --policy-name "$DEVICE_POLICY" --query 'policyVersions[?isDefaultVersion==`false`] | [-1].versionId' --output text)"
      aws iot delete-policy-version --policy-name "$DEVICE_POLICY" --policy-version-id "$OLD"
    fi
    aws iot create-policy-version --policy-name "$DEVICE_POLICY" --policy-document "file://$P" --set-as-default
    log "$DEVICE_POLICY updated"
  fi
else
  aws iot create-policy --policy-name "$DEVICE_POLICY" --policy-document "file://$P"
fi
