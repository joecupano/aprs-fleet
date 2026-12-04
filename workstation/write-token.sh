#!/usr/bin/env bash
# Write one enrollment token onto one flashed Pi SD card. Run on the
# administrator workstation, with the card in its reader.
#
#   1. Management station:  iotctl token create --note "<where this card goes>"
#      (prints one line; copy it)
#   2. Workstation:         workstation/write-token.sh [--force] [BOOT_DIR]
#      (paste the line when asked; it is not shown)
#
#   BOOT_DIR   the card's boot partition (default /media/$USER/bootfs, where
#              Ubuntu mounts it; WSL2: mount the card's drive letter first,
#              e.g. sudo mount -t drvfs E: /mnt/e, and pass /mnt/e)
#   --force    replace a token file already on the card. Revoke the old token
#              on the management station afterwards (the script prints its id).
#
# Checks the card is a Pi boot partition, checks the token's format (the Pi
# rejects a malformed one, with no screen to tell you), writes it, reads it
# back, and prints only the token id so you can match it with `iotctl token list`.
set -euo pipefail
. "$(cd "$(dirname "$0")/.." && pwd)/lib/tokencard.sh"

usage() { sed -n '2,19s/^# \{0,1\}//p' "$0"; exit 2; }
force=0 dir=""
while [ $# -gt 0 ]; do
  case "$1" in
    --force) force=1; shift ;;
    -h|--help) usage ;;
    -*) die "unknown option $1 (see --help)" ;;
    *) [ -z "$dir" ] || die "only one BOOT_DIR"; dir="$1"; shift ;;
  esac
done
dir="${dir:-$(default_boot_dir)}"

problem="$(card_problem "$dir")"
if [ -n "$problem" ]; then
  if [ "$force" = 1 ] && is_boot_dir "$dir" && [ -w "$dir" ] && [ -e "$dir/$TOKEN_FILE" ]; then
    old="$(token_clean "$(cat "$dir/$TOKEN_FILE" 2>/dev/null)")"
    token_valid "$old" && say "Replacing token $(token_id "$old"). Afterwards, on the management station: iotctl token revoke $(token_id "$old")"
  else
    die "$problem"
  fi
fi

read_secret "Paste the token from 'iotctl token create' and press Enter: " raw || die "no token given"
tok="$(token_clean "$raw")"; raw=""
token_valid "$tok" || die "that is not a complete token. Expected <16 hex characters>.<43 characters>, as one line. Copy the whole line and try again"

write_token "$dir" "$tok"
say "OK: token $(token_id "$tok") written to $dir/$TOKEN_FILE and verified."
say "Check it matches the note you expect: iotctl token list   (on the management station)"
eject_hint "$dir"
