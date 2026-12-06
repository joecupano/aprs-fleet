# shellcheck shell=bash
# Shared helpers for the APRS fleet scripts. Source, don't execute.
# Identical copies: mgt-station/lib/common.sh and workstation/lib/common.sh
# (tests/test_layout.sh checks they match; edit one, copy it to the other).
#
#   APRS_ROOT       the folder this lib/ is in: mgt-station/ (or /opt/iot-fleet
#                   once installed) or workstation/
#   APRS_ENV_FILE   environment file (default: /etc/iot-fleet/station.env on the
#                   management station, else $APRS_ROOT/env.sh for AWS bootstrap)
#   APRS_ACTOR      the person acting (set by iotctl from SUDO_USER)
#   APRS_STATE_DIR  where releases/, enrollments/, rotations/, patches/,
#                   retirements/ and build/ live (default: $APRS_ROOT)
#   APRS_POLL_SLEEP seconds between status polls (default 10; tests use 0)

APRS_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APRS_STATE_DIR="${APRS_STATE_DIR:-$APRS_ROOT}"
export APRS_STATE_DIR
APRS_POLL_SLEEP="${APRS_POLL_SLEEP:-10}"
APRS_RINGS=(APRS-Ring0 APRS-Ring1)
APRS_CANARY_RING=APRS-Ring0
APRS_PROD_RING=APRS-Ring1

die()  { echo "ERROR: $*" >&2; exit 1; }
log()  { echo "==> $*" >&2; }
warn() { echo "WARNING: $*" >&2; }

# Stdlib-only Python helper (JSON rendering, validation). -I: ignore user site/env.
fleetpy() { python3 -I "$APRS_ROOT/lib/fleetlib.py" "$@"; }
enrollpy() { python3 -I "$APRS_ROOT/lib/enrollsvc.py" "$@"; }
APRS_ACTOR="${APRS_ACTOR:-$(id -un)}"
export APRS_ACTOR

load_env() {
  local f="${APRS_ENV_FILE:-}"
  if [ -z "$f" ]; then
    if [ -f /etc/iot-fleet/station.env ]; then f=/etc/iot-fleet/station.env; else f="$APRS_ROOT/env.sh"; fi
  fi
  [ -f "$f" ] || die "$f not found"
  set -a
  # shellcheck disable=SC1090
  source "$f"
  # IoT endpoints recorded by `iotctl endpoints`
  [ ! -f "$APRS_STATE_DIR/endpoints.env" ] || source "$APRS_STATE_DIR/endpoints.env"
  set +a
  cd "$APRS_ROOT" || die "cannot cd to $APRS_ROOT"
  DEVICE_POLICY="${DEVICE_POLICY:-APRSCoreDevicePolicy}"
  export DEVICE_POLICY
}

# AWS bootstrap steps (3-8) run on the administrator's workstation with SSO
# credentials, never on the management station, which holds no administrator
# credentials. Refuse there with a clear message, then load env.sh.
bootstrap_env() {
  if [ -e /etc/iot-fleet/station.env ] && [ -z "${APRS_ENV_FILE:-}" ]; then
    die "this is an AWS bootstrap step: run it on the administrator workstation (with your SSO login, in its checkout), not on the management station (docs/FIRST-TIME-SETUP.md, Part 2)"
  fi
  APRS_ENV_FILE="${APRS_ENV_FILE:-$APRS_ROOT/env.sh}"
  [ -f "$APRS_ENV_FILE" ] || die "$APRS_ENV_FILE not found: run workstation/3_create_folder-n-environment.sh first"
  load_env
}

# The fleet lives in a MEMBER account of an AWS Organization: service control
# policies (workstation/setup-org.sh) don't apply to the management account, and TEAM,
# as Identity Center's delegated administrator, can't grant access to it.
# require_member_account <account id>: refuse otherwise. Uses the current profile.
require_member_account() {
  local mgmt
  mgmt="$(aws organizations describe-organization --query Organization.MasterAccountId --output text 2>/dev/null)" \
    || die "account $1 is not in an AWS Organization. The fleet needs its own member account (docs/FIRST-TIME-SETUP.md, Step 2 prerequisites)"
  [ "$mgmt" != "$1" ] \
    || die "account $1 is the Organization's management account. Sign the aprs profile into the fleet member account instead (docs/FIRST-TIME-SETUP.md, Step 2 prerequisites)"
}

require_vars() {
  local v
  for v in "$@"; do [ -n "${!v:-}" ] || die "$v is not set (check env.sh)"; done
}

valid_ring()    { [[ "${1:-}" =~ ^APRS-Ring[01]$ ]]; }
valid_thing()   { [[ "${1:-}" =~ ^aprs-pi-[0-9a-f]{8}$ ]]; }
valid_semver()  { [[ "${1:-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; }
valid_release() { [[ "${1:-}" =~ ^[a-z0-9][a-z0-9._-]{0,31}$ ]]; }

need_ring()  { valid_ring "${1:-}"  || die "invalid ring '${1:-}': expected APRS-Ring0 (canary) or APRS-Ring1 (production)"; }
need_thing() { valid_thing "${1:-}" || die "invalid thing name '${1:-}': expected aprs-pi-<8 lowercase hex>"; }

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

state_dir() { local d="$APRS_STATE_DIR/$1"; mkdir -p "$d"; chmod 700 "$d"; printf '%s' "$d"; }
