# shellcheck shell=bash
# AWS IoT Jobs for one-off device actions, run on the device by iot-jobs-agent
# (edge/host-prep.sh). Source, don't execute. Requires lib/common.sh, lib/iot.sh
# and load_env.
#
# Job IDs are "iotfleet-<action>-<target>-<UTC time>"; the agent only takes jobs
# with that prefix and an action from its allow-list. Greengrass deployments are
# jobs too, in their own namespace; these helpers never touch them.

JOB_ACTIONS="check reboot restart-greengrass rotate-csr rotate-activate rotate-rollback rotate-finalize"
JOB_ID_RE='^iotfleet-[A-Za-z0-9_-]{1,55}$'
JOB_TERMINAL="SUCCEEDED FAILED REJECTED TIMED_OUT CANCELED REMOVED NONE"
JOB_POLL="${FLEET_POLL_SLEEP:-10}"         # seconds between status polls (tests: 0)

need_job_id() { [[ "${1:-}" =~ $JOB_ID_RE ]] || die "invalid job id '${1:-}'"; }

job_target_arn() {   # job_target_arn <thing|ring>
  if valid_ring "$1"; then printf 'arn:aws:iot:%s:%s:thinggroup/%s' "$AWS_REGION" "$ACCOUNT_ID" "$1"
  else need_thing "$1"; printf 'arn:aws:iot:%s:%s:thing/%s' "$AWS_REGION" "$ACCOUNT_ID" "$1"; fi
}

# job_create <action> <thing|ring> [<document JSON file>]
# Prints the job ID. A ring target gets a slow rollout that stops when too many fail.
job_create() {
  local action="$1" target="$2" doc="${3:-}" id arn tmp extra=()
  grep -qw -- "$action" <<<"$JOB_ACTIONS" || die "unknown job action '$action'"
  require_vars AWS_REGION ACCOUNT_ID
  arn="$(job_target_arn "$target")"
  id="iotfleet-$action-$target-$(date -u +%Y%m%dT%H%M%SZ)"
  need_job_id "$id"
  tmp="$(mktemp)"
  if [ -n "$doc" ]; then
    python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d.get("action")==sys.argv[2]; print(json.dumps(d))' \
      "$doc" "$action" > "$tmp" || { rm -f "$tmp"; die "job document $doc is not JSON for action $action"; }
  else
    printf '{"action": "%s"}\n' "$action" > "$tmp"
  fi
  if valid_ring "$target"; then
    extra=(--job-executions-rollout-config '{"maximumPerMinute": 10}'
           --abort-config '{"criteriaList": [{"failureType": "ALL", "action": "CANCEL", "thresholdPercentage": 20, "minNumberOfExecutedThings": 2}]}')
  fi
  aws iot create-job --job-id "$id" --targets "$arn" --document "file://$tmp" --target-selection SNAPSHOT \
    --description "iotctl device $action by $FLEET_ACTOR" \
    --timeout-config '{"inProgressTimeoutInMinutes": 30}' "${extra[@]}" >/dev/null \
    || { rm -f "$tmp"; die "create-job $id failed"; }
  rm -f "$tmp"
  local d; d="$(state_dir jobs)"; mkdir -p "$d"
  printf '%s\t%s\t%s\t%s\t%s\n' "$(now_iso)" "$id" "$action" "$target" "$FLEET_ACTOR" >> "$d/jobs.tsv"
  log "Created job $id ($action on $target)"
  printf '%s' "$id"
}

job_status() {   # job_status <job> <thing>: execution status, or NONE (no execution for that thing)
  local s rc=0
  s="$(aws_maybe iot describe-job-execution --job-id "$1" --thing-name "$2" --query execution.status --output text)" || rc=$?
  case "$rc" in 0) printf '%s' "$(none_to_empty "$s")" ;; 3) printf NONE ;; *) exit 1 ;; esac
}

# job_wait <job> <thing> <timeout seconds>: prints the final status.
# Returns 0 on SUCCEEDED, 1 on any other terminal status, 2 if still running.
job_wait() {
  local job="$1" thing="$2" timeout="$3" start s
  start="$(date +%s)"
  while :; do
    s="$(job_status "$job" "$thing")" || exit 1
    if grep -qw -- "$s" <<<"$JOB_TERMINAL"; then
      echo "$s"; [ "$s" = SUCCEEDED ]; return
    fi
    if [ $(( $(date +%s) - start )) -ge "$timeout" ]; then echo "${s:-QUEUED}"; return 2; fi
    sleep "$JOB_POLL"
  done
}

# job_details <job> <thing>: statusDetails as key<TAB>value lines (keys validated)
job_details() {
  aws iot describe-job-execution --job-id "$1" --thing-name "$2" --query execution.statusDetails.detailsMap --output json \
    | python3 -I -c '
import json, re, sys
d = json.load(sys.stdin) or {}
for k in sorted(d):
    if re.match(r"^[a-z][a-z0-9_]{0,31}$", k):
        print(k + "\t" + str(d[k]).replace("\n", "\\n"))'
}

job_detail() {   # job_detail <job> <thing> <key>: one statusDetails value, verbatim (may be multi-line)
  [[ "$3" =~ ^[a-z][a-z0-9_]{0,31}$ ]] || die "invalid detail key '$3'"
  aws iot describe-job-execution --job-id "$1" --thing-name "$2" --query execution.statusDetails.detailsMap --output json \
    | python3 -I -c 'import json, sys; v = (json.load(sys.stdin) or {}).get(sys.argv[1]); isinstance(v, str) and print(v.rstrip("\n"))' "$3"
}

# job_run <action> <thing> <timeout> [doc]: create, wait, report. Sets JOB_ID and JOB_RESULT.
# Returns like job_wait.
job_run() {
  local rc=0
  JOB_ID="$(job_create "$1" "$2" "${4:-}")"
  log "Waiting up to $3s for $2 to run it (the device must be online)"
  JOB_RESULT="$(job_wait "$JOB_ID" "$2" "$3")" || rc=$?
  case "$rc" in
    0) log "$JOB_ID: SUCCEEDED" ;;
    1) warn "$JOB_ID: $JOB_RESULT${JOB_RESULT:+ }$(job_detail "$JOB_ID" "$2" reason)" ;;
    2) warn "$JOB_ID is still $JOB_RESULT on $2; it runs when the device is back online. Check: iotctl device jobs $2" ;;
  esac
  return "$rc"
}
