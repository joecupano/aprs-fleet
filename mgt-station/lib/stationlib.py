#!/usr/bin/env python3
"""Render management-station configuration from /etc/iot-fleet/station.env.

  check-env FILE [--allow-missing-ra]  validate station.env
  render KIND --env FILE         print one config (no system changes):
     mosquitto | mosquitto-acl | nginx | dnsmasq | chrony | sudoers |
     aws-config | enrolld-unit | renew-unit | renew-timer | edge-station-conf |
     apt-cacher-ng
  check-creds DIR                fail if any AWS config/credentials file under DIR
                                 holds static access keys (short-lived only)

The station is the edge devices' only network peer: their DNS server (answers
*.amazonaws.com with the station address, nothing else), NTP server,
enrollment MQTT/TLS broker, a TLS pass-through (SNI allow-list) to the AWS
endpoints Greengrass needs, and an apt cache for the Ubuntu archives (patching).
TLS to AWS stays end to end between device and AWS; apt verifies Ubuntu's
signatures, so neither path lets the station forge content.
"""
import argparse
import ipaddress
import os
import re
import sys

KEYS = {
    "AWS_REGION": r"^[a-z]{2}(-gov)?-[a-z]+-[0-9]$",
    "ACCOUNT_ID": r"^[0-9]{12}$",
    "DATA_BUCKET": r"^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$",
    "ART_BUCKET": r"^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$",
    "TES_ROLE": r"^[A-Za-z0-9+=,.@_-]{1,64}$",
    "TES_ALIAS": r"^[A-Za-z0-9=,@-]{1,128}$",
    "DEVICE_POLICY": r"^[A-Za-z0-9+=,.@_-]{1,128}$",
    "STATION_HOST": r"^[A-Za-z0-9.:-]{1,253}$",
    "STATION_EDGE_IP": None,           # validated as an IP address
    "EDGE_NETWORKS": None,             # comma-separated CIDRs
    "STATION_ENROLL_PORT": r"^[0-9]{2,5}$",
    "CRED_MODE": r"^(ec2|rolesanywhere)$",
}
OPTIONAL = {
    "RA_TRUST_ANCHOR_ARN": r"^arn:aws[a-z-]*:rolesanywhere:[a-z0-9-]+:[0-9]{12}:trust-anchor/[0-9a-f-]{36}$",
    "RA_PROFILE_ARN": r"^arn:aws[a-z-]*:rolesanywhere:[a-z0-9-]+:[0-9]{12}:profile/[0-9a-f-]{36}$",
    "RA_ROLE_ARN": r"^arn:aws[a-z-]*:iam::[0-9]{12}:role/[A-Za-z0-9+=,.@_/-]{1,64}$",
    "GG_SERVICE": r"^[A-Za-z0-9@._-]{1,64}$",
    "SUDO_NOPASSWD": r"^[01]$",
}
APT_PORT = 3142
# Ubuntu 24.04 for amd64 (archive, security) and arm64 (ports)
APT_ARCHIVES = (("archive", "http://archive.ubuntu.com/ubuntu"),
                ("security", "http://security.ubuntu.com/ubuntu"),
                ("ports", "http://ports.ubuntu.com/ubuntu-ports"))
STATE = "/var/lib/iot-fleet"
FLEET = "/opt/iot-fleet"


def fail(msg):
    print(f"ERROR: {msg}", file=sys.stderr)
    sys.exit(2)


def read_env(path):
    env = {}
    for n, raw in enumerate(open(path, encoding="utf-8"), 1):
        line = raw.strip()
        if line.startswith("export "):
            line = line[7:]
        if not line or line.startswith("#"):
            continue
        m = re.match(r"^([A-Z_]+)=(.*)$", line)
        if not m:
            fail(f"{path}:{n}: expected KEY=VALUE")
        key, val = m.group(1), m.group(2).strip().strip("'\"")
        if key in ("AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "AWS_SESSION_TOKEN"):
            fail(f"{path}:{n}: static AWS credentials are not allowed on the station")
        env[key] = val
    return env


def check_env(env, allow_missing_ra=False):
    problems = []
    for k, rx in KEYS.items():
        v = env.get(k, "")
        if rx and not re.match(rx, v):
            problems.append(f"{k} missing or malformed")
    try:
        ipaddress.ip_address(env.get("STATION_EDGE_IP", ""))
    except ValueError:
        problems.append("STATION_EDGE_IP must be an IP address the edge devices can reach")
    try:
        nets = [ipaddress.ip_network(c.strip(), strict=False) for c in env.get("EDGE_NETWORKS", "").split(",") if c.strip()]
        if not nets or any(n.prefixlen == 0 for n in nets):
            raise ValueError
    except ValueError:
        problems.append("EDGE_NETWORKS must list the edge device networks as CIDRs (not 0.0.0.0/0)")
    for k, rx in OPTIONAL.items():
        if env.get(k) and not re.match(rx, env[k]):
            problems.append(f"{k} malformed")
    if env.get("CRED_MODE") == "rolesanywhere" and not allow_missing_ra:
        for k in ("RA_TRUST_ANCHOR_ARN", "RA_PROFILE_ARN", "RA_ROLE_ARN"):
            if not env.get(k):
                problems.append(f"{k} required for CRED_MODE=rolesanywhere")
    if problems:
        fail("; ".join(problems))
    return env


def networks(env):
    return [str(ipaddress.ip_network(c.strip(), strict=False)) for c in env["EDGE_NETWORKS"].split(",") if c.strip()]


def sni_allowlist(region):
    r = re.escape(region)
    return [
        rf"^[a-z0-9]+-ats\.iot\.{r}\.amazonaws\.com$",           # IoT Core MQTT (data endpoint)
        rf"^[a-z0-9]+\.credentials\.iot\.{r}\.amazonaws\.com$",  # credentials provider (TES)
        rf"^greengrass-ats\.iot\.{r}\.amazonaws\.com$",          # Greengrass data plane
        rf"^data\.tunneling\.iot\.{r}\.amazonaws\.com$",         # secure tunneling (device side)
        rf"^logs\.{r}\.amazonaws\.com$",                         # CloudWatch Logs
        rf"^([a-z0-9.-]+\.)?s3[.-]{r}\.amazonaws\.com$",         # S3 (uploads, artifacts)
        r"^[a-z0-9.-]+\.s3\.amazonaws\.com$",                    # S3 global virtual-host names
        r"^snapshot\.ubuntu\.com$",                             # Ubuntu snapshots (HostUpdate packages)
    ]


def render(kind, env):
    port = env["STATION_ENROLL_PORT"]
    if kind == "mosquitto":
        return f"""# Managed by iot-fleet station install. Enrollment broker only.
per_listener_settings true

# Edge devices: MQTT over TLS, one-time token login (username = token id)
listener {port}
certfile /etc/iot-fleet/mqtt/server.crt
keyfile /etc/iot-fleet/mqtt/server.key
tls_version tlsv1.2
allow_anonymous false
password_file /etc/iot-fleet/mqtt/passwd
acl_file /etc/iot-fleet/mqtt/acl
max_inflight_messages 5
message_size_limit 16384

# iot-enrolld on the station itself
listener 1884 127.0.0.1
allow_anonymous false
password_file /etc/iot-fleet/mqtt/passwd
acl_file /etc/iot-fleet/mqtt/acl
"""
    if kind == "mosquitto-acl":
        return """# Managed by iot-fleet station install.
# Each token may only publish its own request and read its own response.
pattern write iotfleet/enroll/%u/request
pattern read iotfleet/enroll/%u/response

user iot-enrolld
topic read iotfleet/enroll/+/request
topic write iotfleet/enroll/+/response
"""
    if kind == "nginx":
        allow = "\n".join(f"    allow {n};" for n in networks(env))
        pats = "\n".join(f"    ~{p} $ssl_preread_server_name;" for p in sni_allowlist(env["AWS_REGION"]))
        servers = ""
        for p in ("443", "8443", "8883"):
            servers += f"""
  server {{
    listen {env['STATION_EDGE_IP']}:{p};
{allow}
    deny all;
    ssl_preread on;
    proxy_connect_timeout 10s;
    proxy_pass $iot_fleet_upstream:{p};
  }}
"""
        servers += f"""
  # apt cache (apt-cacher-ng on localhost) for the edge devices only
  server {{
    listen {env['STATION_EDGE_IP']}:{APT_PORT};
{allow}
    deny all;
    proxy_connect_timeout 10s;
    proxy_pass 127.0.0.1:{APT_PORT};
  }}
"""
        return f"""# Managed by iot-fleet station install. TLS pass-through (no decryption) from
# the edge devices to the allow-listed AWS endpoints and the Ubuntu snapshot
# service, and their apt cache;
# everything else is refused.
stream {{
  resolver 127.0.0.53 valid=60s ipv6=off;
  log_format iotfleet '$remote_addr $ssl_preread_server_name $server_port $status $bytes_sent $bytes_received $session_time';
  access_log /var/log/nginx/iot-fleet-stream.log iotfleet;
  map $ssl_preread_server_name $iot_fleet_upstream {{
{pats}
    default invalid.invalid;   # not allow-listed: resolution fails, connection closed
  }}
{servers}}}
"""
    if kind == "dnsmasq":
        return f"""# Managed by iot-fleet station install. DNS for the edge devices only.
listen-address={env['STATION_EDGE_IP']}
bind-interfaces
no-resolv
no-hosts
# AWS names and the Ubuntu snapshot service (HostUpdate) resolve to the
# station's TLS pass-through; nothing else resolves.
address=/amazonaws.com/{env['STATION_EDGE_IP']}
address=/snapshot.ubuntu.com/{env['STATION_EDGE_IP']}
address=/{env['STATION_HOST']}/{env['STATION_EDGE_IP']}
"""
    if kind == "apt-cacher-ng":
        remaps = "\n".join(f"Remap-iot{n}: {u} ; {u}" for n, u in APT_ARCHIVES)
        return f"""# Managed by iot-fleet station install. apt cache for the edge devices.
# Devices reach it through nginx on STATION_EDGE_IP:{APT_PORT} (device networks only).
# Only the Ubuntu archives below are fetched; apt on the devices verifies
# Ubuntu's signatures, so the cache cannot alter packages.
BindAddress: 127.0.0.1
Port: {APT_PORT}
{remaps}
# refuse any URL outside the archives above, and never tunnel (CONNECT)
ForceManaged: 1
PassThroughPattern: ^$
ReportPage:
ExThreshold: 4
"""
    if kind == "chrony":
        return "# Managed by iot-fleet station install: NTP for the edge devices\n" + "".join(f"allow {n}\n" for n in networks(env))
    if kind == "sudoers":
        nopw = "NOPASSWD: " if env.get("SUDO_NOPASSWD") == "1" else ""
        return f"""# Managed by iot-fleet station install.
# Members of iot-management run iotctl as the service account that holds all
# secrets. sudo logs every invocation with the person's account name.
Defaults:%iot-management env_reset
%iot-management ALL=(iot-fleet) {nopw}{FLEET}/iotctl
# The service account may only reload the enrollment broker (password file changes)
# and run certificate renewal (iotctl station renew-certs), with these exact arguments.
iot-fleet ALL=(root) NOPASSWD: /usr/bin/systemctl reload mosquitto.service
iot-fleet ALL=(root) NOPASSWD: {FLEET}/renew-certs.sh renew, {FLEET}/renew-certs.sh renew --force
"""
    if kind == "aws-config":
        if env["CRED_MODE"] == "ec2":
            return f"""# Managed by iot-fleet station install. EC2 instance profile: short-lived
# credentials from the instance metadata service; no keys stored.
[profile iot-fleet]
region = {env['AWS_REGION']}
"""
        return f"""# Managed by iot-fleet station install. IAM Roles Anywhere: short-lived
# credentials from the station's X.509 certificate; no keys stored.
[profile iot-fleet]
region = {env['AWS_REGION']}
credential_process = /usr/local/bin/aws_signing_helper credential-process --certificate {STATE}/rolesanywhere/current/cert.pem --private-key {STATE}/rolesanywhere/current/key.pem --trust-anchor-arn {env['RA_TRUST_ANCHOR_ARN']} --profile-arn {env['RA_PROFILE_ARN']} --role-arn {env['RA_ROLE_ARN']}
"""
    if kind == "enrolld-unit":
        return f"""[Unit]
Description=IoT fleet enrollment listener (MQTT/TLS)
After=mosquitto.service
Requires=mosquitto.service

[Service]
User=iot-fleet
Group=iot-fleet
Environment=FLEET_STATE_DIR={STATE} IOT_MQTT_PASSWD=/etc/iot-fleet/mqtt/passwd
EnvironmentFile=/etc/iot-fleet/station.env
EnvironmentFile=-{STATE}/endpoints.env
ExecStart=/usr/bin/python3 -I {FLEET}/lib/enrollsvc.py daemon
Restart=always
RestartSec=10
NoNewPrivileges=no
ProtectSystem=strict
ReadWritePaths={STATE} /etc/iot-fleet/mqtt
PrivateTmp=yes

[Install]
WantedBy=multi-user.target
"""
    if kind == "renew-unit":
        return f"""[Unit]
Description=IoT fleet: renew the management station's certificates before they expire
Documentation=file://{FLEET}/docs/DEVICE-MANAGEMENT.md
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart={FLEET}/renew-certs.sh renew
"""
    if kind == "renew-timer":
        return """[Unit]
Description=IoT fleet: daily check of the management station's certificates

[Timer]
OnCalendar=daily
RandomizedDelaySec=1h
Persistent=true

[Install]
WantedBy=timers.target
"""
    if kind == "edge-station-conf":
        lines = ["# Baked into the edge image: how to reach the management station",
                 f"STATION_HOST={env['STATION_HOST']}", f"STATION_ENROLL_PORT={port}"]
        if env.get("GG_SERVICE"):
            lines.append(f"GG_SERVICE={env['GG_SERVICE']}")
        return "\n".join(lines) + "\n"
    fail(f"unknown kind {kind}")


def check_creds(d):
    bad = []
    for root, _dirs, files in os.walk(d):
        for f in files:
            if f in ("config", "credentials"):
                p = os.path.join(root, f)
                if re.search(r"(?im)^\s*aws_(access_key_id|secret_access_key|session_token)\s*=", open(p, encoding="utf-8", errors="replace").read()):
                    bad.append(p)
    if bad:
        fail("static AWS credentials found (use the instance profile or Roles Anywhere): " + ", ".join(bad))
    print("ok")


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("check-env"); s.add_argument("file")
    s.add_argument("--allow-missing-ra", action="store_true",
                   help="first install of a Roles Anywhere station: the RA_* ARNs do not exist yet")
    s = sub.add_parser("render"); s.add_argument("kind"); s.add_argument("--env", required=True)
    s = sub.add_parser("check-creds"); s.add_argument("dir")
    a = p.parse_args()
    if a.cmd == "check-env":
        check_env(read_env(a.file), a.allow_missing_ra); print("ok")
    elif a.cmd == "render":
        # only the AWS config needs the RA_* ARNs; everything else can be installed before they exist
        sys.stdout.write(render(a.kind, check_env(read_env(a.env), a.kind != "aws-config")))
    else:
        check_creds(a.dir)


if __name__ == "__main__":
    main()
