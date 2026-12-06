# shellcheck shell=bash
# SSH to a device over an AWS IoT secure tunnel (MQTT/TLS signalling, TLS
# WebSocket data path). The device side is the aws.greengrass.SecureTunneling
# component, which starts localproxy in destination mode to localhost:22 when
# IoT Core notifies it on $aws/things/<thing>/tunnels/notify.
#
# Trust chain for every connection:
#   - AWS IoT secure tunnel, opened by an authenticated operator, bound to one thing
#   - the device's SSH host key, pinned at enrollment (known_hosts, HostKeyAlias=<thing>)
#   - the station's iot-fleet key: the only key the Pi accepts, only from
#     localhost (the tunnel). People never hold it; iotctl uses it for them.
#
# Source and require lib/common.sh first. The management station needs `localproxy`
# (https://github.com/aws-samples/aws-iot-securetunneling-localproxy), or set
# FLEET_LOCALPROXY to its path.

TUNNEL_MINUTES="${TUNNEL_MINUTES:-30}"
DEVICE_USER=iot-admin

ssh_dir()          { state_dir ssh; }
device_key_path()  { printf '%s/id_ed25519' "$(ssh_dir)"; }
known_hosts_path() { printf '%s/known_hosts' "$(ssh_dir)"; }

# Validate an SSH ed25519 host public key file; prints "<type> <base64>"
read_host_key() {
  local f="$1" line
  [ -f "$f" ] || die "SSH host key file $f not found"
  [ "$(grep -c . "$f")" = 1 ] || die "$f must contain exactly one public key"
  line="$(awk '{print $1" "$2}' "$f")"
  [[ "$line" =~ ^ssh-ed25519\ [A-Za-z0-9+/=]+$ ]] || die "$f is not an ssh-ed25519 public key"
  ssh-keygen -lf "$f" >/dev/null 2>&1 || die "$f is not a valid public key"
  printf '%s' "$line"
}

pinned_host_key() { local kh; kh="$(known_hosts_path)"; [ -f "$kh" ] || return 0; awk -v t="$1" '$1==t {print $2" "$3}' "$kh"; }

# pin_host_key <thing> <pubkey-file>: refuses to replace a different pinned key
pin_host_key() {
  local thing="$1" key cur kh; key="$(read_host_key "$2")"; kh="$(known_hosts_path)"
  cur="$(pinned_host_key "$thing")"
  if [ -n "$cur" ]; then
    [ "$cur" = "$key" ] || die "a different SSH host key is already pinned for $thing"
    return 0
  fi
  echo "$thing $key" >> "$kh"; chmod 600 "$kh"
}

unpin_host_key() {
  local kh; kh="$(known_hosts_path)"
  [ -f "$kh" ] || return 0
  awk -v t="$1" '$1!=t' "$kh" > "$kh.tmp" && mv "$kh.tmp" "$kh" && chmod 600 "$kh"
}

free_port() { python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()'; }
port_open() { python3 -I -c 'import socket,sys; s=socket.socket(); s.settimeout(1); sys.exit(s.connect_ex(("127.0.0.1",int(sys.argv[1]))))' "$1"; }

TUNNEL_ID="" TUNNEL_PORT="" TUNNEL_THING="" TUNNEL_PID="" TUNNEL_TMP=""

# tunnel_open <thing> [minutes]
tunnel_open() {
  local thing="$1" minutes="${2:-$TUNNEL_MINUTES}" lp="${FLEET_LOCALPROXY:-localproxy}" token="" i
  need_thing "$thing"
  [[ "$minutes" =~ ^[0-9]+$ ]] && [ "$minutes" -ge 1 ] && [ "$minutes" -le 720 ] || die "tunnel lifetime must be 1-720 minutes"
  command -v "$lp" >/dev/null || die "localproxy not found (install it or set FLEET_LOCALPROXY)"
  [ -n "$(pinned_host_key "$thing")" ] || die "no pinned SSH host key for $thing (enroll it with --ssh-host-key)"
  TUNNEL_TMP="$(mktemp -d)"; chmod 700 "$TUNNEL_TMP"
  trap tunnel_close EXIT
  trap 'exit 130' INT TERM
  read -r TUNNEL_ID token < <(aws iotsecuretunneling open-tunnel \
      --description "iot-fleet ssh $thing" \
      --destination-config "thingName=$thing,services=SSH" \
      --timeout-config "maxLifetimeTimeoutMinutes=$minutes" \
      --tags Key=fleet,Value=iot-fleet Key=thing,Value="$thing" Key=actor,Value="$FLEET_ACTOR" \
      --query '[tunnelId,sourceAccessToken]' --output text) || true
  [ -n "$TUNNEL_ID" ] && [ -n "$token" ] && [ "$token" != None ] || die "open-tunnel failed for $thing"
  TUNNEL_THING="$thing"; TUNNEL_PORT="$(free_port)"
  log "Opened tunnel $TUNNEL_ID to $thing (closes after $minutes min at most)"
  # Token passed only through the environment of localproxy, never argv or disk
  AWSIOT_TUNNEL_ACCESS_TOKEN="$token" "$lp" -r "$AWS_REGION" -s "$TUNNEL_PORT" \
    >"$TUNNEL_TMP/localproxy.log" 2>&1 &
  TUNNEL_PID=$!
  token=""
  for i in $(seq 1 30); do
    port_open "$TUNNEL_PORT" && return 0
    kill -0 "$TUNNEL_PID" 2>/dev/null || { cat "$TUNNEL_TMP/localproxy.log" >&2; die "localproxy exited"; }
    sleep 1
  done
  die "localproxy did not open port $TUNNEL_PORT"
}

tunnel_close() {
  if [ -n "$TUNNEL_PID" ]; then kill "$TUNNEL_PID" 2>/dev/null || true; wait "$TUNNEL_PID" 2>/dev/null || true; TUNNEL_PID=""; fi
  if [ -n "$TUNNEL_ID" ]; then
    aws iotsecuretunneling close-tunnel --tunnel-id "$TUNNEL_ID" --delete >/dev/null 2>&1 \
      && log "Closed tunnel $TUNNEL_ID" || warn "could not close tunnel $TUNNEL_ID; it expires on its own"
    TUNNEL_ID=""
  fi
  [ -z "$TUNNEL_TMP" ] || rm -rf "$TUNNEL_TMP"; TUNNEL_TMP=""
}

ssh_opts() {
  printf '%s\n' -p "$TUNNEL_PORT" -o StrictHostKeyChecking=yes -o "UserKnownHostsFile=$(known_hosts_path)" \
    -o GlobalKnownHostsFile=/dev/null -o "HostKeyAlias=$TUNNEL_THING" -o ConnectTimeout=15 \
    -o ServerAliveInterval=15 -o ServerAliveCountMax=4 -o LogLevel=ERROR \
    -o IdentitiesOnly=yes -o "IdentityFile=$(device_key_path)" -o IdentityAgent=none \
    -o ForwardAgent=no -o ForwardX11=no -o ClearAllForwardings=yes -o PermitLocalCommand=no \
    -o ControlMaster=no -o ControlPath=none -e none
}

# tunnel_exec <helper> <args...>  runs one root helper on the device as
# iot-admin with sudo. Only these helpers may be run this way:
#   edge-patch (patch workflow), iot-rotate-device (certificate rotation)
# Arguments are validated so the remote shell receives plain words only.
# Remote stdin is the file named by TUNNEL_INPUT (default /dev/null).
# Retries only while the device end of the tunnel is still connecting.
tunnel_exec() {
  local helper="$1"; shift
  case "$helper" in edge-patch|iot-rotate-device) ;; *) die "tunnel_exec: helper '$helper' not allowed" ;; esac
  local a; for a in "$@"; do [[ "$a" =~ ^[A-Za-z0-9=+.~:_-]+$ ]] || die "tunnel_exec: invalid argument '$a'"; done
  [ -f "$(device_key_path)" ] || die "station device key $(device_key_path) missing (mgt-station/install.sh creates it)"
  local opts err i rc out
  mapfile -t opts < <(ssh_opts)
  err="$TUNNEL_TMP/ssh.err"
  local input="${TUNNEL_INPUT:-/dev/null}"
  for i in 1 2 3 4 5 6; do
    out="$(ssh "${opts[@]}" -o BatchMode=yes "$DEVICE_USER@127.0.0.1" sudo -n "/usr/local/sbin/$helper" "$@" <"$input" 2>"$err")" && rc=0 || rc=$?
    if [ "$rc" = 255 ] && ! grep -qE 'Host key verification failed|IDENTIFICATION HAS CHANGED|Permission denied' "$err"; then
      sleep "$FLEET_POLL_SLEEP"; continue
    fi
    break
  done
  cat "$err" >&2
  [ "$rc" = 0 ] || die "remote $helper ${1:-} failed on $TUNNEL_THING (exit $rc)"
  printf '%s\n' "$out"
}
tunnel_ops() { tunnel_exec edge-patch "$@"; }

# Interactive admin session as iot-admin. The station key is used on the
# person's behalf; no agent or port forwarding, no escape character.
tunnel_shell() {
  local opts; mapfile -t opts < <(ssh_opts)
  ssh "${opts[@]}" -t "$DEVICE_USER@127.0.0.1"
}
