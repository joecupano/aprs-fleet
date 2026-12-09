# shellcheck shell=bash
# Shared helpers for the IoT fleet scripts. Source, don't execute.
# Identical copies: mgt-station/lib/common.sh and workstation/lib/common.sh
# (tests/test_layout.sh checks they match; edit one, copy it to the other).
#
#   FLEET_ROOT       the folder this lib/ is in: mgt-station/ (or /opt/iot-fleet
#                   once installed) or workstation/
#   FLEET_ENV_FILE   environment file (default: /etc/iot-fleet/station.env on the
#                   management station, else $FLEET_ROOT/env.sh for AWS bootstrap)
#   FLEET_ACTOR      the person acting (set by iotctl from SUDO_USER)
#   FLEET_STATE_DIR  where releases/, enrollments/, rotations/, jobs/,
#                   retirements/ and build/ live (default: $FLEET_ROOT)
#   FLEET_POLL_SLEEP seconds between status polls (default 10; tests use 0)

FLEET_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FLEET_STATE_DIR="${FLEET_STATE_DIR:-$FLEET_ROOT}"
export FLEET_STATE_DIR
FLEET_POLL_SLEEP="${FLEET_POLL_SLEEP:-10}"
# Never open the AWS CLI pager (the "less" prompt that waits for q) in scripts.
export AWS_PAGER=""
# Service registry (one folder per service: service.conf, deployment template,
# components). On the station it is $FLEET_ROOT/services; the workstation reads
# the checkout's mgt-station/services.
if [ -z "${FLEET_SERVICES_DIR:-}" ]; then
  if [ -d "$FLEET_ROOT/services" ]; then FLEET_SERVICES_DIR="$FLEET_ROOT/services"
  else FLEET_SERVICES_DIR="$(cd "$FLEET_ROOT/.." && pwd)/mgt-station/services"; fi
fi
export FLEET_SERVICES_DIR
# Every device is in exactly one base ring (platform components) and exactly
# one service ring: a device runs one service.
BASE_CANARY_RING=Base-Canary
BASE_PROD_RING=Base-Prod
# Edge device OS targets ("os:version_id:arch") accepted at enrollment and for
# patching: Ubuntu 24.04 on Raspberry Pi 4/5 (aarch64) and Intel N100 (x86_64).
# They must match what the host baseline (edge/host-prep.sh) supports.
FLEET_OS_TARGETS="${FLEET_OS_TARGETS:-ubuntu:24.04:aarch64 ubuntu:24.04:x86_64}"

die()  { echo "ERROR: $*" >&2; exit 1; }
log()  { echo "==> $*" >&2; }
warn() { echo "WARNING: $*" >&2; }

# Stdlib-only Python helper (JSON rendering, validation). -I: ignore user site/env.
fleetpy() { python3 -I "$FLEET_ROOT/lib/fleetlib.py" "$@"; }
enrollpy() { python3 -I "$FLEET_ROOT/lib/enrollsvc.py" "$@"; }
FLEET_ACTOR="${FLEET_ACTOR:-$(id -un)}"
export FLEET_ACTOR

load_env() {
  local f="${FLEET_ENV_FILE:-}"
  if [ -z "$f" ]; then
    if [ -f /etc/iot-fleet/station.env ]; then f=/etc/iot-fleet/station.env; else f="$FLEET_ROOT/env.sh"; fi
  fi
  [ -f "$f" ] || die "$f not found"
  set -a
  # shellcheck disable=SC1090
  source "$f"
  # IoT endpoints recorded by `iotctl endpoints`
  [ ! -f "$FLEET_STATE_DIR/endpoints.env" ] || source "$FLEET_STATE_DIR/endpoints.env"
  set +a
  cd "$FLEET_ROOT" || die "cannot cd to $FLEET_ROOT"
  DEVICE_POLICY="${DEVICE_POLICY:-IoTFleetCoreDevicePolicy}"
  export DEVICE_POLICY
}

# AWS bootstrap steps (3-8) run on the administrator's workstation with SSO
# credentials, never on the management station, which holds no administrator
# credentials. Refuse there with a clear message, then load env.sh.
bootstrap_env() {
  if [ -e /etc/iot-fleet/station.env ] && [ -z "${FLEET_ENV_FILE:-}" ]; then
    die "this is an AWS bootstrap step: run it on the administrator workstation (with your SSO login, in its clone), not on the management station (docs/FIRST-TIME-SETUP.md, Part 3)"
  fi
  FLEET_ENV_FILE="${FLEET_ENV_FILE:-$FLEET_ROOT/env.sh}"
  [ -f "$FLEET_ENV_FILE" ] || die "$FLEET_ENV_FILE not found: run workstation/3_create_folder-n-environment.sh first"
  load_env
}

# The fleet lives in a MEMBER account of an AWS Organization: service control
# policies (workstation/setup-org.sh) don't apply to the management account, and TEAM,
# as Identity Center's delegated administrator, can't grant access to it.
# require_member_account <account id>: refuse otherwise. Uses the current profile.
require_member_account() {
  local mgmt
  mgmt="$(aws organizations describe-organization --query Organization.MasterAccountId --output text 2>/dev/null)" \
    || die "account $1 is not in an AWS Organization. The fleet needs its own member account (docs/FIRST-TIME-SETUP.md, Part 2)"
  [ "$mgmt" != "$1" ] \
    || die "account $1 is the Organization's management account. Sign the fleet profile into the fleet member account instead (docs/FIRST-TIME-SETUP.md, Part 2)"
}

require_vars() {
  local v
  for v in "$@"; do [ -n "${!v:-}" ] || die "$v is not set (check env.sh)"; done
}

# Rings are <Service>-Canary and <Service>-Prod for each registered service.
valid_ring()    { [[ "${1:-}" =~ ^[A-Z][A-Za-z0-9]{1,15}-(Canary|Prod)$ ]] && fleetpy ring-info "$1" >/dev/null 2>&1; }
valid_thing()   { [[ "${1:-}" =~ ^edge-(rpi|nuc)-[0-9a-f]{8}$ ]]; }
valid_semver()  { [[ "${1:-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; }
valid_release() { [[ "${1:-}" =~ ^[a-z0-9][a-z0-9._-]{0,31}$ ]]; }

need_ring()  { valid_ring "${1:-}"  || die "invalid ring '${1:-}': expected one of: $(fleet_rings | tr '\n' ' ')"; }
fleet_rings()  { fleetpy rings; }
ring_stage()   { printf '%s' "${1##*-}"; }                                   # Canary | Prod
ring_service() { fleetpy ring-info "$1" | sed -n 's/^SERVICE_DIR=//p'; }      # service folder
is_base_ring() { [ "${1:-}" = "$BASE_CANARY_RING" ] || [ "${1:-}" = "$BASE_PROD_RING" ]; }
# need_service <folder or name>: prints the service folder (aprs, base, ...)
need_service() {
  local d; d="$(fleetpy service-info "${1:-}" 2>/dev/null | sed -n 's/^SERVICE_DIR=//p')"
  [ -n "$d" ] || die "unknown service '${1:-}' (registered: $(fleetpy services | cut -f2 | tr '\n' ' '))"
  printf '%s' "$d"
}
service_fact() { fleetpy service-info "$1" | sed -n "s/^$2=//p"; }           # service_fact <svc> CANARY_RING
need_thing() { valid_thing "${1:-}" || die "invalid thing name '${1:-}': expected edge-rpi-<8 hex> or edge-nuc-<8 hex>"; }

# Operator approval. Pass the exact token the operator must confirm, plus the
# value they supplied with --confirm (may be empty). Without --confirm the
# operator must type the token on a terminal.
require_confirmation() {
  local token="$1" supplied="${2:-}" answer
  if [ -n "$supplied" ]; then
    [ "$supplied" = "$token" ] || die "--confirm '$supplied' does not match '$token'"
    return 0
  fi
  [ -t 0 ] || die "approval required: re-run with --confirm $token"
  read -r -p "Type '$token' to approve: " answer
  [ "$answer" = "$token" ] || die "not approved"
}

sha256_file() { sha256sum "$1" | awk '{print $1}'; }
now_iso()     { date -u +%Y-%m-%dT%H:%M:%SZ; }
iso_to_epoch() { date -u -d "$1" +%s; }

# Run an AWS CLI call whose "not found" outcome is expected.
# Prints stdout; returns 0 found, 3 not found, dies on any other error.
aws_maybe() {
  local out err rc
  err="$(mktemp)"
  out="$(aws "$@" 2>"$err")" && rc=0 || rc=$?
  if [ "$rc" -eq 0 ]; then rm -f "$err"; printf '%s' "$out"; return 0; fi
  if grep -qE 'ResourceNotFound|NoSuchEntity|NotFound|Not Found|404|DoesNotExist|InvalidInstanceId' "$err"; then
    rm -f "$err"; return 3
  fi
  cat "$err" >&2; rm -f "$err"
  die "aws $1 $2 failed (exit $rc)"
}

state_dir() { local d="$FLEET_STATE_DIR/$1"; mkdir -p "$d"; chmod 700 "$d"; printf '%s' "$d"; }
