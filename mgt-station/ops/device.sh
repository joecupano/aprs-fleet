#!/usr/bin/env bash
# One-off device actions through AWS IoT Jobs (run through: iotctl device ...).
# The device's iot-jobs-agent runs them from a fixed allow-list; nothing here
# opens a tunnel or runs a command on the device.
#
#   check <thing> [--wait SECONDS]
#       Host baseline drift, host update release/result, package state, pending
#       reboot, Greengrass nucleus lite version, OS and arch (read-only).
#   reboot <thing> [--wait SECONDS] [--confirm <thing>:reboot]
#       Reboots the device and waits until it reports from its next boot.
#   reboot --ring <ring> [--approve-production] [--confirm <ring>:reboot]
#       Reboots every device in a ring, 10 per minute; the job stops by itself
#       if 20% of the devices (at least 2) fail. Does not wait.
#   restart-greengrass <thing> [--confirm <thing>:restart-greengrass]
#   jobs <thing>                       the device's fleet jobs and their status
#   job <job-id>                       one job: status and per-device counts
#   cancel <job-id> [--confirm <job-id>:cancel]
#
# Devices that are offline run a job when they reconnect; --wait only limits how
# long this command watches (default: check 300s, reboot 900s).
set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(cd "$(dirname "$0")/.." && pwd)/lib/common.sh"
# shellcheck source=../lib/iot.sh
source "$FLEET_ROOT/lib/iot.sh"
# shellcheck source=../lib/jobs.sh
source "$FLEET_ROOT/lib/jobs.sh"
usage() { sed -n '2,21s/^# \{0,1\}//p' "$0"; exit 2; }

opts() {   # sets WAIT, CONFIRM, RING, PROD_OK from the remaining arguments
  WAIT="$1"; CONFIRM=""; RING=""; PROD_OK=0; shift
  while [ $# -gt 0 ]; do
    case "$1" in
      --wait) WAIT="${2:-}"; shift 2; [[ "$WAIT" =~ ^[0-9]{1,5}$ ]] || die "--wait needs seconds" ;;
      --confirm) CONFIRM="${2:-}"; shift 2 ;;
      --ring) RING="${2:-}"; shift 2 ;;
      --approve-production) PROD_OK=1; shift ;;
      *) die "unknown option $1" ;;
    esac
  done
}

cmd_check() {
  local thing="${1:-}"; shift || usage
  opts 300 "$@"; need_enrolled "$thing"
  local rc=0; job_run check "$thing" "$WAIT" || rc=$?
  [ "$rc" = 0 ] || exit 1
  job_details "$JOB_ID" "$thing" | awk -F'\t' '{printf "%-22s %s\n", $1":", $2}'
}

cmd_reboot() {
  if [ "${1:-}" = "--ring" ]; then
    opts 0 "$@"
    need_ring "$RING"; load_env
    [ "$(ring_stage "$RING")" != Prod ] || [ "$PROD_OK" = 1 ] || die "rebooting $RING (production) needs --approve-production"
    echo "Reboot every device in $RING (10 per minute; stops if 20% fail)"
    require_confirmation "$RING:reboot" "$CONFIRM"
    local id; id="$(job_create reboot "$RING")"
    echo "$id"
    log "Follow it with: iotctl device job $id"
    return 0
  fi
  local thing="${1:-}"; shift || usage
  opts 900 "$@"; need_enrolled "$thing"
  echo "Reboot $thing"
  require_confirmation "$thing:reboot" "$CONFIRM"
  job_run reboot "$thing" "$WAIT" || exit 1
  log "$thing rebooted ($(job_detail "$JOB_ID" "$thing" previous_boot_id) -> $(job_detail "$JOB_ID" "$thing" boot_id))"
}

cmd_restart_greengrass() {
  local thing="${1:-}"; shift || usage
  opts 300 "$@"; need_enrolled "$thing"
  echo "Restart Greengrass on $thing"
  require_confirmation "$thing:restart-greengrass" "$CONFIRM"
  job_run restart-greengrass "$thing" "$WAIT" || exit 1
}

cmd_jobs() {
  local thing="${1:-}"; need_thing "$thing"; load_env
  printf '%-58s %-12s %s\n' JOB STATUS UPDATED
  aws iot list-job-executions-for-thing --thing-name "$thing" \
    --query 'executionSummaries[].[jobId,jobExecutionSummary.status,jobExecutionSummary.lastUpdatedAt]' --output text \
    | awk -F'\t' '$1 ~ /^iotfleet-/ {printf "%-58s %-12s %s\n", $1, $2, $3}'
}

cmd_job() {
  local id="${1:-}"; need_job_id "$id"; load_env
  aws iot describe-job --job-id "$id" \
    --query 'job.[status,targets[0],jobProcessDetails.numberOfSucceededThings,jobProcessDetails.numberOfFailedThings,jobProcessDetails.numberOfQueuedThings,jobProcessDetails.numberOfInProgressThings]' \
    --output text | awk -F'\t' '{printf "status: %s\ntarget: %s\nsucceeded: %s  failed: %s  queued: %s  in progress: %s\n", $1, $2, $3, $4, $5, $6}'
}

cmd_cancel() {
  local id="${1:-}" confirm=""; need_job_id "$id"; shift
  [ "${1:-}" = "--confirm" ] && confirm="${2:-}"
  load_env
  echo "Cancel job $id (devices that already ran it are not affected)"
  require_confirmation "$id:cancel" "$confirm"
  aws iot cancel-job --job-id "$id" --comment "cancelled by $FLEET_ACTOR" >/dev/null || die "cancel-job failed"
  log "Cancelled $id"
}

cmd="${1:-}"; shift || usage
case "$cmd" in
  check) cmd_check "$@" ;;
  reboot) cmd_reboot "$@" ;;
  restart-greengrass) cmd_restart_greengrass "$@" ;;
  jobs) cmd_jobs "$@" ;;
  job) cmd_job "$@" ;;
  cancel) cmd_cancel "$@" ;;
  *) usage ;;
esac
