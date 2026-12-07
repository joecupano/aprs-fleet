#!/usr/bin/env bash
# Workstation token writers: workstation/write-token.sh and write-tokens.sh
# (no AWS, no real card or stick: temporary directories stand in for the Pi
# boot partition, a NUC EFI partition and a USB stick labelled IOT-TOKEN).
source "$(dirname "$0")/lib.sh"

W1="$REPO/workstation/write-token.sh"
WN="$REPO/workstation/write-tokens.sh"
TOK1="0123456789abcdef.$(printf 'A%.0s' {1..43})"
TOK2="fedcba9876543210.$(printf 'b%.0s' {1..42})_"
TOK3="00112233445566ff.$(printf -- '-%.0s' {1..43})"

card() { mkdir -p "$1"; : > "$1/config.txt"; : > "$1/cmdline.txt"; }
tokfile() { cat "$1/iot-enroll.token"; }

test_token_pattern_matches_station_and_pi() {
  # Same pattern once the Python capture groups are removed.
  local re f py
  re="$(sed -n "s/^TOKEN_RE='\(.*\)'$/\1/p" "$REPO/workstation/lib/tokencard.sh")"
  for f in mgt-station/lib/enrollsvc.py edge/host-prep.sh; do
    py="$(sed -n 's/^TOKEN_RE = re.compile(r"\(.*\)")$/\1/p' "$REPO/$f" | tr -d '()')"
    assert_eq "$py" "$re" "(TOKEN_RE in $f)"
  done
}

test_single_writes_exact_token_and_prints_only_id() {
  card "$T/boot"
  OUT="$(printf ' %s\r\n' "$TOK1" | "$W1" "$T/boot" 2>&1)" || fail "write failed: $OUT"
  assert_eq "$(tokfile "$T/boot")" "$TOK1"
  assert_eq "$(wc -c < "$T/boot/iot-enroll.token" | tr -d ' ')" "${#TOK1}" "(no newline, no BOM)"
  assert_contains "$OUT" "token 0123456789abcdef written"
  assert_not_contains "$OUT" "${TOK1#*.}"
  assert_no_file "$T/boot/.iot-enroll.token.tmp"
}

test_single_rejects_partial_paste() {
  card "$T/boot"
  run_fail bash -c "printf '%s\n' '${TOK1:0:40}' | '$W1' '$T/boot'"
  assert_contains "$OUT" "not a complete token"
  assert_no_file "$T/boot/iot-enroll.token"
}

test_single_rejects_non_boot_dir() {
  mkdir -p "$T/notboot"
  run_fail bash -c "printf '%s\n' '$TOK1' | '$W1' '$T/notboot'"
  assert_contains "$OUT" "not a Raspberry Pi boot partition"
  assert_no_file "$T/notboot/iot-enroll.token"
}

test_single_refuses_existing_token_unless_forced() {
  card "$T/boot"; printf '%s' "$TOK2" > "$T/boot/iot-enroll.token"
  run_fail bash -c "printf '%s\n' '$TOK1' | '$W1' '$T/boot'"
  assert_contains "$OUT" "already has token fedcba9876543210"
  assert_eq "$(tokfile "$T/boot")" "$TOK2"
  run_ok bash -c "printf '%s\n' '$TOK1' | '$W1' --force '$T/boot'"
  assert_contains "$OUT" "iotctl token revoke fedcba9876543210"
  assert_eq "$(tokfile "$T/boot")" "$TOK1"
}

test_batch_rejects_bad_line_before_writing_anything() {
  card "$T/boot"
  run_fail bash -c "printf '%s\n%s\n\n\n' '$TOK1' 'garbage' | '$WN' '$T/boot'"
  assert_contains "$OUT" "line 2 is not a complete token"
  assert_no_file "$T/boot/iot-enroll.token"
}

test_batch_rejects_duplicate_token() {
  card "$T/boot"
  run_fail bash -c "printf '%s\n%s\n\n' '$TOK1' '$TOK1' | '$WN' '$T/boot'"
  assert_contains "$OUT" "repeats an earlier token"
}

# Drives write-tokens.sh like a person: answers each prompt, swapping the
# "card" (moving the written file aside) in between.
test_batch_writes_each_card_in_order_and_catches_unswapped_card() {
  card "$T/boot"; mkfifo "$T/in"
  "$WN" "$T/boot" < "$T/in" > "$T/out" 2>&1 & local pid=$!
  exec 3> "$T/in"
  printf '%s\n%s\n%s\n\n' "$TOK1" "$TOK2" "$TOK3" >&3
  echo >&3                                                  # card 1
  waitfile() { local n=0; until [ -f "$1" ]; do sleep 0.1; n=$((n+1)); [ "$n" -lt 50 ] || fail "timed out waiting for $1"; done; }
  waitfile "$T/boot/iot-enroll.token"
  echo >&3                                                  # card 1 still inserted: must be refused
  local n=0; until grep -q "Did you swap cards" "$T/out"; do sleep 0.1; n=$((n+1)); [ "$n" -lt 50 ] || fail "no refusal"; done
  mv "$T/boot/iot-enroll.token" "$T/card1"                  # swap in card 2
  echo >&3; waitfile "$T/boot/iot-enroll.token"; mv "$T/boot/iot-enroll.token" "$T/card2"
  echo s >&3                                                # skip token 3
  exec 3>&-
  local rc=0; wait "$pid" || rc=$?
  OUT="$(cat "$T/out")"
  assert_eq "$rc" 1 "(a token was not written)"
  assert_eq "$(cat "$T/card1")" "$TOK1"
  assert_eq "$(cat "$T/card2")" "$TOK2"
  assert_contains "$OUT" "card 1: token 0123456789abcdef"
  assert_contains "$OUT" "card 2: token fedcba9876543210"
  assert_contains "$OUT" "Not written: 00112233445566ff"
  assert_not_contains "$OUT" "${TOK1#*.}"
}

test_batch_quit_lists_remaining_tokens() {
  card "$T/boot"
  run_fail bash -c "printf '%s\n%s\n\nq\n' '$TOK1' '$TOK2' | '$WN' '$T/boot'"
  assert_contains "$OUT" "Not written: 0123456789abcdef fedcba9876543210"
  assert_no_file "$T/boot/iot-enroll.token"
}

test_nuc_efi_partition_and_token_stick_are_targets() {
  mkdir -p "$T/esp/EFI/ubuntu"
  OUT="$(printf '%s\n' "$TOK1" | "$W1" "$T/esp" 2>&1)" || fail "EFI write failed: $OUT"
  assert_eq "$(tokfile "$T/esp")" "$TOK1"
  # a stick: an empty vfat filesystem labelled IOT-TOKEN (findmnt is a stand-in)
  mkdir -p "$T/bin" "$T/stick" "$T/other"
  cat > "$T/bin/findmnt" <<EOF
#!/bin/bash
# findmnt -no LABEL|FSTYPE --mountpoint DIR
case "\$2:\$4" in "LABEL:$T/stick") echo IOT-TOKEN ;; "FSTYPE:$T/stick") echo vfat ;; "LABEL:$T/other") echo DATA ;; "FSTYPE:$T/other") echo vfat ;; *) exit 1 ;; esac
EOF
  chmod +x "$T/bin/findmnt"
  OUT="$(printf '%s\n' "$TOK2" | PATH="$T/bin:$PATH" "$W1" "$T/stick" 2>&1)" || fail "stick write failed: $OUT"
  assert_eq "$(tokfile "$T/stick")" "$TOK2"
  # any other USB stick is refused
  run_fail bash -c "printf '%s\n' '$TOK3' | PATH='$T/bin:$PATH' '$W1' '$T/other'"
  assert_contains "$OUT" "labelled IOT-TOKEN"
  assert_no_file "$T/other/iot-enroll.token"
}

test_token_targets_match_the_first_boot_agent() {
  local agent; agent="$(bash "$REPO/edge/host-prep.sh" show-file iot-firstboot)"
  assert_contains "$agent" '"/boot/firmware/iot-enroll.token"'
  assert_contains "$agent" '"/boot/efi/iot-enroll.token"'
  assert_contains "$agent" '"/dev/disk/by-label/IOT-TOKEN"'
  grep -qx 'STICK_LABEL=IOT-TOKEN' "$REPO/workstation/lib/tokencard.sh"
  grep -qx 'TOKEN_FILE=iot-enroll.token' "$REPO/workstation/lib/tokencard.sh"
}

run_tests
