# shellcheck shell=bash
# Minimal test harness. Each test file sources this, defines test_* functions,
# and calls run_tests. Every test gets a fresh temporary directory, a fake
# `aws` on PATH, and synthetic environment values (tests/fixtures/env.sh).

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0; FAILED=()

setup() {
  T="$(mktemp -d "${TMPDIR:-/tmp}/aprs-test.XXXXXX")"
  export FLEET_STATE_DIR="$T/state" FLEET_ENV_FILE="$REPO/tests/fixtures/env.sh" FLEET_POLL_SLEEP=0
  export FAKE_AWS_RULES="$T/rules.json" FAKE_AWS_LOG="$T/aws.log" FAKE_AWS_STATE="$T/fake"
  export PATH="$REPO/tests/fakes:$ORIG_PATH"
  unset MYCALL RELEASE
  export FLEET_ROTATE_DEVICE_STEPS=0 FLEET_ACTOR=tester IOT_MQTT_RELOAD=true IOT_MQTT_PASSWD="$T/mqtt-passwd"
  mkdir -p "$FLEET_STATE_DIR/releases/aprs" "$FLEET_STATE_DIR/releases/base" "$FAKE_AWS_STATE"; : > "$FAKE_AWS_LOG"; echo '[]' > "$FAKE_AWS_RULES"
}
teardown() { rm -rf "$T"; }
ORIG_PATH="$PATH"

rules() { cat > "$FAKE_AWS_RULES"; }
# Rule-building helpers for JSON
NF='"stderr": "An error occurred (ResourceNotFoundException) when calling the operation: not found", "exit": 254'

fail() { echo "    ASSERTION FAILED: $*" >&2; return 1; }
assert_eq()       { [ "$1" = "$2" ] || fail "expected '$2', got '$1' ${3:-}"; }
assert_contains() { grep -qF -- "$2" <<<"$1" || fail "expected output to contain '$2'. Output was:
$1"; }
assert_not_contains() { ! grep -qF -- "$2" <<<"$1" || fail "output unexpectedly contains '$2'"; }
assert_file()     { [ -f "$1" ] || fail "missing file $1"; }
assert_no_file()  { [ ! -e "$1" ] || fail "file should not exist: $1"; }
aws_calls()       { cat "$FAKE_AWS_LOG"; }
aws_count()       { grep -cF -- "$1" "$FAKE_AWS_LOG" || true; }
assert_no_aws()   { [ ! -s "$FAKE_AWS_LOG" ] || fail "unexpected AWS calls:
$(cat "$FAKE_AWS_LOG")"; }
assert_aws_count() { local n; n="$(aws_count "$1")"; [ "$n" = "$2" ] || fail "expected $2 call(s) matching '$1', got $n:
$(cat "$FAKE_AWS_LOG")"; }
assert_no_mutation() {
  local m; m="$(grep -E ' (create|update|delete|put|attach|detach|add|remove|deregister|register|send|cancel|close|open)-' "$FAKE_AWS_LOG" || true)"
  [ -z "$m" ] || fail "unexpected mutating AWS calls:
$m"
}
# run_ok/run_fail capture combined output in $OUT
run_ok()   { OUT="$("$@" 2>&1)" || fail "command failed: $*
$OUT"; }
run_fail() { if OUT="$("$@" 2>&1)"; then fail "command unexpectedly succeeded: $*
$OUT"; fi; }

json_get() { python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1]))
for k in sys.argv[2].split("."):
    d = d[int(k)] if k.isdigit() else d[k]
print(d if not isinstance(d,(dict,list)) else json.dumps(d, sort_keys=True))' "$1" "$2"; }

write_manifest() {  # write_manifest <rel> <receiver> <uploader> [mycall]   (an APRS release)
  mkdir -p "$FLEET_STATE_DIR/releases/aprs"
  cat > "$FLEET_STATE_DIR/releases/aprs/$1.env" <<EOF
SERVICE=APRS
RELEASE=$1
COMPONENT=com.ne2z.aprs.Receiver=$2
COMPONENT=com.ne2z.aprs.Uploader=$3
${4:+CONFIG_MYCALL=$4}
EOF
}
write_base_manifest() {  # write_base_manifest <rel> <securetunneling> [logforwarder] [hostupdate] [snapshot]
  mkdir -p "$FLEET_STATE_DIR/releases/base"
  cat > "$FLEET_STATE_DIR/releases/base/$1.env" <<EOF
SERVICE=Base
RELEASE=$1
COMPONENT=aws.greengrass.SecureTunneling=$2
COMPONENT=aws.greengrass.SystemLogForwarder=${3:-1.0.3}
COMPONENT=com.ne2z.platform.HostUpdate=${4:-1.0.0}
CONFIG_SNAPSHOT=${5:-20261201T000000Z}
EOF
}

run_tests() {
  local t
  for t in $(declare -F | awk '{print $3}' | grep '^test_'); do
    setup
    # Not inside if/&&: errexit must stay active in the subshell
    ( set -e; "$t" ); local rc=$?
    if [ "$rc" = 0 ]; then PASS=$((PASS+1)); echo "  ok   $t"
    else FAIL=$((FAIL+1)); FAILED+=("$t"); echo "  FAIL $t"; fi
    teardown
  done
  echo "$(basename "$0"): $PASS passed, $FAIL failed"
  [ "$FAIL" = 0 ]
}
