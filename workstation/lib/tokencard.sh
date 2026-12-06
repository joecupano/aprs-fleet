# shellcheck shell=bash
# Helpers for writing one-time enrollment tokens onto Pi SD cards, on the
# administrator workstation. Sourced by workstation/write-token.sh and
# workstation/write-tokens.sh. Standalone: needs no env.sh, AWS or iotctl.
#
# A token is "<16 hex id>.<43 char secret>", printed once by `iotctl token
# create` on the management station. The Pi's first-boot agent reads it from
# /boot/firmware/iot-enroll.token (the card's "bootfs" partition) and stops on
# anything that does not match TOKEN_RE, so check here, before the card goes
# into a Pi with no screen.

# Must match TOKEN_RE in mgt-station/lib/enrollsvc.py and in the first-boot agent in
# device/host-prep.sh (tests/test_tokencard.sh checks this).
TOKEN_RE='^[0-9a-f]{16}\.[A-Za-z0-9_-]{43}$'
TOKEN_FILE=iot-enroll.token

die()  { echo "ERROR: $*" >&2; exit 1; }
say()  { echo "$*" >&2; }

default_boot_dir() { echo "/media/${USER:-$(id -un)}/bootfs"; }

# token_clean <text>: strip CR, spaces and tabs (pasting adds them).
token_clean() { printf '%s' "$1" | tr -d ' \t\r\n'; }
token_valid() { [[ "$1" =~ $TOKEN_RE ]]; }
token_id()    { printf '%s' "${1%%.*}"; }

# is_boot_dir <dir>: true if dir looks like a Raspberry Pi OS boot partition.
is_boot_dir() { [ -d "$1" ] && [ -f "$1/config.txt" ] && [ -f "$1/cmdline.txt" ]; }

# card_problem <dir>: prints why the card cannot take a token, or nothing.
card_problem() {
  local dir="$1" old
  if ! is_boot_dir "$dir"; then
    echo "$dir is not a Raspberry Pi boot partition (no config.txt and cmdline.txt). Is the card inserted and mounted?"
  elif [ ! -w "$dir" ]; then
    echo "$dir is not writable. Is the card's write-protect switch on?"
  elif [ -e "$dir/$TOKEN_FILE" ]; then
    old="$(token_clean "$(cat "$dir/$TOKEN_FILE" 2>/dev/null)")"
    if token_valid "$old"; then
      echo "this card already has token $(token_id "$old"). Did you swap cards? To replace it, use write-token.sh --force, then run 'iotctl token revoke $(token_id "$old")' on the management station"
    else
      echo "this card already has a $TOKEN_FILE file (not a valid token). To replace it, use write-token.sh --force"
    fi
  fi
}

# read_secret <prompt> <var>: read one line without echoing it on a terminal.
read_secret() {
  local __line=""
  printf '%s' "$1" >&2
  IFS= read -rs __line || [ -n "$__line" ] || return 1
  [ -t 0 ] && echo >&2
  printf -v "$2" '%s' "$__line"
}

# write_token <dir> <token>: write, flush and read back. No trailing newline,
# no byte-order mark. Written to a temporary name first, so a pulled card never
# holds half a token under the real name.
write_token() {
  local dir="$1" tok="$2" tmp="$1/.$TOKEN_FILE.tmp"
  token_valid "$tok" || die "refusing to write a malformed token"
  printf '%s' "$tok" > "$tmp" || die "cannot write $tmp"
  mv -f "$tmp" "$dir/$TOKEN_FILE" || { rm -f "$tmp"; die "cannot create $dir/$TOKEN_FILE"; }
  sync "$dir/$TOKEN_FILE" 2>/dev/null || sync
  [ "$(cat "$dir/$TOKEN_FILE")" = "$tok" ] || die "read-back of $dir/$TOKEN_FILE does not match; write the card again"
}

eject_hint() {
  say "Eject the card before removing it: in the Files app, click the eject icon next to the card,"
  say "or run 'udisksctl unmount -b <device>' for each of its partitions (WSL2: 'sudo umount $1', then eject in Windows)."
}
