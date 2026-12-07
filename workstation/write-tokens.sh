#!/usr/bin/env bash
# Write enrollment tokens onto several flashed Pi SD cards or token sticks, one at a time,
# using a single card reader on the administrator workstation.
#
#   1. Management station: create one token per card, numbered to match labels
#      you put on the cards:
#        for n in 1 2 3; do iotctl token create --note "batch 2026-12-04 card $n"; done
#      Copy all the printed lines at once.
#   2. Workstation:        workstation/write-tokens.sh [BOOT_DIR]
#      Paste the lines (not shown), then press Enter on an empty line. For each
#      token in order, insert the card with that number and press Enter.
#
#   BOOT_DIR   where each card or stick is mounted (default /media/$USER/system-boot,
#              or /media/$USER/IOT-TOKEN for sticks; WSL2: mount each card's
#              drive letter, e.g. sudo mount -t drvfs E: /mnt/e)
#
# At each card prompt: Enter = write this card, s = skip this token, q = quit.
# A card that already holds a token is refused (that catches a card that was
# not swapped); use write-token.sh --force for a deliberate replacement.
# At the end it lists which card got which token id, and any token ids not
# written, so you can revoke them (iotctl token revoke <id>) or use them later.
set -euo pipefail
. "$(cd "$(dirname "$0")" && pwd)/lib/tokencard.sh"

usage() { sed -n '2,21s/^# \{0,1\}//p' "$0"; exit 2; }
dir=""
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) usage ;;
    -*) die "unknown option $1 (see --help)" ;;
    *) [ -z "$dir" ] || die "only one BOOT_DIR"; dir="$1"; shift ;;
  esac
done
dir="${dir:-$(default_boot_dir)}"

# ---- read and check every token before touching any card
say "Paste the tokens from 'iotctl token create', one per line (they are not shown)."
say "Then press Enter on an empty line."
tokens=() n=0
while read_secret "" raw; do
  tok="$(token_clean "$raw")"; raw=""
  [ -n "$tok" ] || break
  n=$((n+1))
  token_valid "$tok" || die "line $n is not a complete token (expected <16 hex characters>.<43 characters>). Nothing was written; copy the lines again"
  for t in "${tokens[@]}"; do [ "$t" != "$tok" ] || die "line $n repeats an earlier token. Nothing was written"; done
  tokens+=("$tok")
done
total=${#tokens[@]}
[ "$total" -gt 0 ] || die "no tokens given"
say "Read $total token(s): $(for t in "${tokens[@]}"; do printf '%s ' "$(token_id "$t")"; done)"

# ---- one card per token
done_lines=() left=()
i=0
while [ "$i" -lt "$total" ]; do
  tok="${tokens[$i]}" k=$((i+1))
  printf '\nCard %d of %d (token %s): insert it, then press Enter [s = skip, q = quit]: ' "$k" "$total" "$(token_id "$tok")" >&2
  ans=""; IFS= read -r ans || ans=q
  case "$ans" in
    q|Q) for ((j=i; j<total; j++)); do left+=("$(token_id "${tokens[$j]}")"); done; break ;;
    s|S) left+=("$(token_id "$tok")"); say "Skipped token $(token_id "$tok")."; i=$k; continue ;;
  esac
  problem="$(card_problem "$dir")"
  if [ -n "$problem" ]; then say "Not written: $problem"; continue; fi
  write_token "$dir" "$tok"
  done_lines+=("card $k: token $(token_id "$tok")")
  say "OK: card $k has token $(token_id "$tok"), verified."
  eject_hint "$dir"
  i=$k
done
tokens=()

say ""
say "Summary (match against 'iotctl token list' on the management station):"
for l in "${done_lines[@]}"; do say "  $l"; done
if [ "${#left[@]}" -gt 0 ]; then
  say "Not written: ${left[*]}"
  say "These stay valid until they expire. Revoke any you won't use: iotctl token revoke <id>"
  exit 1
fi
