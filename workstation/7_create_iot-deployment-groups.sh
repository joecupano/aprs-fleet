#!/bin/bash
#
# 4.5 Thing groups (deployment rings)
# New software goes to the small canary group APRS-Ring0 first, and to APRS-Ring1
# (everything else) once it has proven itself. A device belongs to exactly one
# of these groups; enrollment refuses to change an existing association.
#
# WORKSTATION
set -euo pipefail
cd "$(dirname "$0")" || exit 1
source lib/common.sh
bootstrap_env
create_group() {
  aws iot describe-thing-group --thing-group-name "$1" >/dev/null 2>&1 && { log "$1 exists"; return; }
  aws iot create-thing-group --thing-group-name "$1" --thing-group-properties thingGroupDescription="$2"
}
create_group APRS-Ring0 "Canary APRS receivers"
create_group APRS-Ring1 "Production APRS receivers"
