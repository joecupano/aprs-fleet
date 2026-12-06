#!/usr/bin/env python3
"""Station enrollment service: one-time tokens, approval queue, MQTT listener.

Runs as the station service account (iot-fleet); people reach it only
through `iotctl token ...` and `iotctl enroll ...`.

Flow
  1. `token-create` makes a one-time token "<id>.<secret>" for one SD card. The
     station keeps only hashes: sha256 in the token record and a PBKDF2-SHA512
     entry in the Mosquitto password file (username = token id).
  2. The Pi's first-boot agent connects over MQTT/TLS (station CA pinned) with
     that username/password and publishes its request (thing name from the SoC
     serial, CSR, SSH host key, OS) to iotfleet/enroll/<id>/request.
  3. `daemon` validates the request, queues it, and answers on
     iotfleet/enroll/<id>/response: pending | approved (+certificate) | rejected.
     Nothing touches AWS here.
  4. An iot-management member approves (`ops/enroll.sh approve`), which issues
     the certificate in AWS and calls `queue-approve`.
  5. The Pi asks again, receives the certificate, and acknowledges; the token is
     then consumed and its broker login deleted.

CLI
  token-create [--expires-days N] [--note TEXT]   prints the token (only time the secret exists)
  token-list | token-revoke ID | token-purge
  queue-list [--all] | queue-show KEY | queue-export KEY --dir D
  queue-approve KEY --cert FILE --rings BASE[,SERVICE-RING...] | queue-reject KEY --reason TEXT | queue-forget KEY
  daemon                                          MQTT listener (systemd: iot-enrolld)
KEY is a thing name or token id. State lives in $FLEET_STATE_DIR/enroll/.
"""
import argparse
import base64
import datetime as dt
import hashlib
import json
import os
import re
import secrets
import subprocess
import sys
import tempfile
import time

TOKEN_ID_RE = re.compile(r"^[0-9a-f]{16}$")
TOKEN_RE = re.compile(r"^([0-9a-f]{16})\.([A-Za-z0-9_-]{43})$")
THING_RE = re.compile(r"^edge-(rpi|nuc)-[0-9a-f]{8}$")
RING_RE = re.compile(r"^[A-Z][A-Za-z0-9]{1,15}-(Canary|Prod)$")
HOSTKEY_RE = re.compile(r"^ssh-ed25519 [A-Za-z0-9+/]{68}$")
OSFIELD_RE = re.compile(r"^[A-Za-z0-9._ -]{0,64}$")
ACTOR_RE = re.compile(r"^[a-z_][a-z0-9_.-]{0,31}$")
ENDPOINT_RE = re.compile(r"^[a-z0-9.-]+\.amazonaws\.com$")
REGION_RE = re.compile(r"^[a-z]{2}(-gov)?-[a-z]+-[0-9]$")
ALIAS_RE = re.compile(r"^[A-Za-z0-9=,@-]{1,128}$")
MAX_PAYLOAD = 16384
ENROLLD_USER = "iot-enrolld"
REQ_TOPIC = "iotfleet/enroll/+/request"


class Rejected(Exception):
    pass


# --------------------------------------------------------------------------- paths / io
def state_dir():
    return os.environ.get("FLEET_STATE_DIR", "/var/lib/iot-fleet")


def path(*parts):
    p = os.path.join(state_dir(), "enroll", *parts)
    os.makedirs(os.path.dirname(p), mode=0o700, exist_ok=True)
    return p


def passwd_path():
    return os.environ.get("IOT_MQTT_PASSWD", "/etc/iot-fleet/mqtt/passwd")


def now():
    return dt.datetime.now(dt.timezone.utc).replace(microsecond=0)


def iso(t):
    return t.strftime("%Y-%m-%dT%H:%M:%SZ")


def parse_iso(s):
    return dt.datetime.strptime(s, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=dt.timezone.utc)


def write_json(p, doc, mode=0o600):
    d = os.path.dirname(p)
    fd, tmp = tempfile.mkstemp(dir=d, prefix=".tmp.")
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        json.dump(doc, fh, indent=2, sort_keys=True)
        fh.write("\n")
    os.chmod(tmp, mode)
    os.replace(tmp, p)


def read_json(p):
    try:
        with open(p, encoding="utf-8") as fh:
            return json.load(fh)
    except FileNotFoundError:
        return None


def actor():
    a = os.environ.get("FLEET_ACTOR", "")
    if not ACTOR_RE.match(a):
        raise SystemExit("ERROR: FLEET_ACTOR (the person running iotctl) is missing or invalid")
    return a


def audit(event, **fields):
    line = " ".join([iso(now()), event] + [f"{k}={v}" for k, v in sorted(fields.items())])
    print(line, file=sys.stderr, flush=True)


# --------------------------------------------------------------------------- mosquitto
def mosquitto_hash(password, salt=None, iterations=101):
    """Mosquitto 2.x password-file hash ($7$ = PBKDF2-SHA512)."""
    salt = salt if salt is not None else secrets.token_bytes(12)
    dk = hashlib.pbkdf2_hmac("sha512", password.encode(), salt, iterations)
    return "$7${}${}${}".format(iterations, base64.b64encode(salt).decode(), base64.b64encode(dk).decode())


def mosquitto_verify(password, encoded):
    m = re.match(r"^\$7\$(\d+)\$([A-Za-z0-9+/=]+)\$([A-Za-z0-9+/=]+)$", encoded)
    if not m:
        return False
    salt = base64.b64decode(m.group(2))
    return secrets.compare_digest(mosquitto_hash(password, salt, int(m.group(1))), encoded)


def passwd_update(set_user=None, password=None, remove_user=None):
    p = passwd_path()
    lines = []
    if os.path.exists(p):
        with open(p, encoding="utf-8") as fh:
            lines = [l.rstrip("\n") for l in fh if l.strip()]
    keep = [l for l in lines if l.split(":", 1)[0] not in {set_user, remove_user}]
    if set_user:
        keep.append(f"{set_user}:{mosquitto_hash(password)}")
    d = os.path.dirname(p)
    os.makedirs(d, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=d, prefix=".passwd.")
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write("\n".join(keep) + ("\n" if keep else ""))
    os.chmod(tmp, 0o640)
    try:
        import grp
        os.chown(tmp, -1, grp.getgrnam("mosquitto").gr_gid)
    except (KeyError, PermissionError, ImportError):
        pass
    os.replace(tmp, p)
    reload_cmd = os.environ.get("IOT_MQTT_RELOAD", "sudo -n /usr/bin/systemctl reload mosquitto.service")
    if subprocess.run(reload_cmd, shell=True).returncode != 0:
        audit("mqtt-reload-failed")


# --------------------------------------------------------------------------- tokens
def token_path(tid):
    return path("tokens", f"{tid}.json")


def load_token(tid):
    return read_json(token_path(tid)) if TOKEN_ID_RE.match(tid or "") else None


def token_create(expires_days, note):
    if not 1 <= expires_days <= 90:
        raise SystemExit("ERROR: --expires-days must be 1-90")
    if note and not re.match(r"^[A-Za-z0-9 ._:/-]{0,80}$", note):
        raise SystemExit("ERROR: --note may contain letters, digits and ' ._:/-' only")
    tid, secret = secrets.token_hex(8), secrets.token_urlsafe(32)
    rec = {"id": tid, "sha256": hashlib.sha256(secret.encode()).hexdigest(), "status": "active",
           "created_at": iso(now()), "created_by": actor(),
           "expires_at": iso(now() + dt.timedelta(days=expires_days)), "note": note or "", "thing": None}
    write_json(token_path(tid), rec)
    passwd_update(set_user=tid, password=secret)
    audit("token-create", id=tid, actor=rec["created_by"], expires=rec["expires_at"])
    return f"{tid}.{secret}"


def token_set_status(rec, status, by=None):
    rec["status"] = status
    rec[f"{status}_at"] = iso(now())
    if by:
        rec[f"{status}_by"] = by
    write_json(token_path(rec["id"]), rec)
    if status in ("consumed", "revoked", "expired"):
        passwd_update(remove_user=rec["id"])


def token_usable(rec):
    if not rec or rec["status"] not in ("active", "bound"):
        return False
    if parse_iso(rec["expires_at"]) <= now():
        token_set_status(rec, "expired")
        return False
    return True


def all_tokens():
    d = path("tokens", "x")
    return [read_json(os.path.join(os.path.dirname(d), f)) for f in sorted(os.listdir(os.path.dirname(d)))
            if f.endswith(".json")]


def token_purge():
    n = 0
    for rec in all_tokens():
        if rec["status"] in ("active", "bound") and parse_iso(rec["expires_at"]) <= now():
            token_set_status(rec, "expired")
            n += 1
    return n


# --------------------------------------------------------------------------- queue
def queue_path(tid):
    return path("queue", f"{tid}.json")


def all_entries():
    d = os.path.dirname(path("queue", "x"))
    return [read_json(os.path.join(d, f)) for f in sorted(os.listdir(d)) if f.endswith(".json")]


def find_entry(key):
    if TOKEN_ID_RE.match(key):
        e = read_json(queue_path(key))
        if e:
            return e
    if THING_RE.match(key):
        live = [e for e in all_entries() if e["thing"] == key and e["status"] not in ("rejected", "forgotten")]
        if len(live) > 1:
            raise SystemExit(f"ERROR: {len(live)} open requests claim {key}; use the token id: "
                             + ", ".join(e["token_id"] for e in live))
        if live:
            return live[0]
    raise SystemExit(f"ERROR: no enrollment request for {key}")


def openssl(*args, data=None):
    r = subprocess.run(["openssl", *args], input=data, capture_output=True)
    if r.returncode != 0:
        raise Rejected("invalid CSR")
    return r.stdout


def csr_facts(csr_pem):
    b = csr_pem.encode()
    openssl("req", "-noout", "-verify", data=b)
    subj = openssl("req", "-noout", "-subject", "-nameopt", "multiline", data=b).decode()
    m = re.search(r"commonName\s*=\s*(\S+)", subj)
    pub = openssl("req", "-noout", "-pubkey", data=b)
    der = openssl("pkey", "-pubin", "-outform", "DER", data=pub)
    return (m.group(1) if m else ""), hashlib.sha256(der).hexdigest()


def hostkey_fp(key):
    blob = base64.b64decode(key.split()[1])
    return "SHA256:" + base64.b64encode(hashlib.sha256(blob).digest()).decode().rstrip("=")


def validate_request(msg):
    if msg.get("v") != 1:
        raise Rejected("unsupported request version")
    thing, csr = msg.get("thing", ""), msg.get("csr", "")
    hk = " ".join(str(msg.get("ssh_host_key", "")).split()[:2])
    osinfo = msg.get("os") or {}
    if not THING_RE.match(thing):
        raise Rejected("invalid thing name")
    if not (isinstance(csr, str) and len(csr) <= 4096 and csr.startswith("-----BEGIN CERTIFICATE REQUEST-----")):
        raise Rejected("invalid CSR")
    if not HOSTKEY_RE.match(hk):
        raise Rejected("invalid SSH host key")
    if not isinstance(osinfo, dict) or set(osinfo) - {"id", "version_id", "arch", "kernel", "agent", "platform"}:
        raise Rejected("invalid os info")
    for v in osinfo.values():
        if not (isinstance(v, str) and OSFIELD_RE.match(v)):
            raise Rejected("invalid os info")
    cn, pubsha = csr_facts(csr)
    if cn != thing:
        raise Rejected("CSR common name does not match thing name")
    return thing, csr, hk, pubsha, osinfo


def response_for(e):
    if e["status"] in ("approved", "delivered"):
        return {"status": "approved", "thing": e["thing"], "certificate_pem": e["certificate_pem"],
                "cert_sha256": e["cert_sha256"], "aws_region": e["aws_region"],
                "iot_data_endpoint": e["iot_data_endpoint"], "iot_cred_endpoint": e["iot_cred_endpoint"],
                "iot_role_alias": e["iot_role_alias"]}
    if e["status"] == "rejected":
        return {"status": "rejected", "reason": e.get("reason", "")}
    return {"status": "pending"}


def handle_message(tid, payload):
    """Process one MQTT message from token <tid>. Returns the response dict or None."""
    tok = load_token(tid)
    if not token_usable(tok):
        audit("enroll-refused", token=tid, reason="token not usable")
        return {"status": "rejected", "reason": "enrollment token is not valid"}
    if len(payload) > MAX_PAYLOAD:
        return {"status": "rejected", "reason": "request too large"}
    try:
        msg = json.loads(payload)
        if not isinstance(msg, dict):
            raise ValueError
    except ValueError:
        return {"status": "rejected", "reason": "malformed request"}

    entry = read_json(queue_path(tid))
    if msg.get("type") == "ack":
        if entry and entry["status"] == "approved" and msg.get("cert_sha256") == entry["cert_sha256"]:
            entry["status"], entry["delivered_at"] = "delivered", iso(now())
            write_json(queue_path(tid), entry)
            token_set_status(tok, "consumed")
            audit("enroll-delivered", token=tid, thing=entry["thing"])
        return None

    try:
        thing, csr, hk, pubsha, osinfo = validate_request(msg)
    except Rejected as e:
        audit("enroll-invalid", token=tid, reason=str(e))
        return {"status": "rejected", "reason": str(e)}
    if tok.get("thing") and tok["thing"] != thing:
        audit("enroll-refused", token=tid, reason="token bound to another device", thing=thing)
        return {"status": "rejected", "reason": "enrollment token is bound to another device"}

    if entry is None:
        others = [e for e in all_entries() if e["thing"] == thing and e["token_id"] != tid
                  and e["status"] in ("pending", "approved", "delivered", "conflict")]
        entry = {"token_id": tid, "thing": thing, "csr": csr, "csr_pubkey_sha256": pubsha,
                 "ssh_host_key": hk, "ssh_host_key_fp": hostkey_fp(hk), "os": osinfo,
                 "status": "conflict" if others else "pending", "first_seen": iso(now()), "requests": 0,
                 "token_created_by": tok["created_by"], "token_note": tok.get("note", "")}
        if others:
            entry["conflict"] = "another open request claims this thing: " + ",".join(e["token_id"] for e in others)
            audit("enroll-conflict", token=tid, thing=thing)
        else:
            audit("enroll-queued", token=tid, thing=thing)
        tok["thing"] = thing
        token_set_status(tok, "bound")
    elif (entry["csr"], entry["ssh_host_key"]) != (csr, hk) and entry["status"] in ("pending", "conflict"):
        entry["status"] = "conflict"
        entry["conflict"] = "device sent a different CSR or host key for the same token"
        audit("enroll-conflict", token=tid, thing=thing)
    entry["last_seen"] = iso(now())
    entry["requests"] = entry.get("requests", 0) + 1
    write_json(queue_path(tid), entry)
    return response_for(entry) if entry["status"] != "conflict" else {"status": "pending"}


def check_rings(rings):
    """'Base-Canary,APRS-Canary': exactly one base ring first, then service rings,
    at most one per service. (ops/enroll.sh checks them against the registry.)"""
    names = rings.split(",") if rings else []
    if not names or not all(RING_RE.match(r) for r in names) or len(set(names)) != len(names):
        raise SystemExit("ERROR: invalid rings")
    services = [r.rsplit("-", 1)[0] for r in names]
    if services[0] != "Base" or "Base" in services[1:] or len(set(services)) != len(services):
        raise SystemExit("ERROR: rings must be one base ring followed by at most one ring per service")
    return names


def queue_approve(key, cert_file, rings):
    e = find_entry(key)
    if e["status"] not in ("pending",):
        raise SystemExit(f"ERROR: request for {e['thing']} is {e['status']}, not pending")
    ring_list = check_rings(rings)
    cert = open(cert_file, encoding="utf-8").read()
    pub = subprocess.run(["openssl", "x509", "-noout", "-pubkey"], input=cert.encode(), capture_output=True, check=True).stdout
    der = subprocess.run(["openssl", "pkey", "-pubin", "-outform", "DER"], input=pub, capture_output=True, check=True).stdout
    if hashlib.sha256(der).hexdigest() != e["csr_pubkey_sha256"]:
        raise SystemExit("ERROR: certificate does not match the queued CSR")
    env = {k: os.environ.get(k, "") for k in ("AWS_REGION", "IOT_DATA_EP", "IOT_CRED_EP", "TES_ALIAS")}
    if not (REGION_RE.match(env["AWS_REGION"]) and ENDPOINT_RE.match(env["IOT_DATA_EP"])
            and ENDPOINT_RE.match(env["IOT_CRED_EP"]) and ALIAS_RE.match(env["TES_ALIAS"])):
        raise SystemExit("ERROR: AWS_REGION/IOT_DATA_EP/IOT_CRED_EP/TES_ALIAS missing in station.env (run: iotctl endpoints)")
    e.update({"status": "approved", "rings": ring_list, "approved_by": actor(), "approved_at": iso(now()),
              "certificate_pem": cert, "cert_sha256": hashlib.sha256(cert.encode()).hexdigest(),
              "aws_region": env["AWS_REGION"], "iot_data_endpoint": env["IOT_DATA_EP"],
              "iot_cred_endpoint": env["IOT_CRED_EP"], "iot_role_alias": env["TES_ALIAS"]})
    write_json(queue_path(e["token_id"]), e)
    audit("enroll-approved", token=e["token_id"], thing=e["thing"], rings=",".join(ring_list), actor=e["approved_by"])


def queue_reject(key, reason):
    e = find_entry(key)
    if e["status"] in ("approved", "delivered"):
        raise SystemExit(f"ERROR: {e['thing']} is already {e['status']}; retire it instead")
    if not re.match(r"^[A-Za-z0-9 ._:,/-]{1,120}$", reason or ""):
        raise SystemExit("ERROR: --reason is required (letters, digits, ' ._:,/-')")
    e.update({"status": "rejected", "reason": reason, "rejected_by": actor(), "rejected_at": iso(now())})
    write_json(queue_path(e["token_id"]), e)
    tok = load_token(e["token_id"])
    if tok and tok["status"] in ("active", "bound"):
        token_set_status(tok, "revoked", by=e["rejected_by"])
    audit("enroll-rejected", token=e["token_id"], thing=e["thing"], actor=e["rejected_by"])


# --------------------------------------------------------------------------- daemon
def daemon():
    import paho.mqtt.client as mqtt  # station package python3-paho-mqtt
    secret = open(os.environ.get("IOT_ENROLLD_SECRET", os.path.join(state_dir(), "mqtt", "enrolld.secret"))).read().strip()
    host = os.environ.get("IOT_MQTT_HOST", "127.0.0.1")
    port = int(os.environ.get("IOT_MQTT_LOCAL_PORT", "1884"))
    try:
        client = mqtt.Client(mqtt.CallbackAPIVersion.VERSION2, client_id=ENROLLD_USER)
    except AttributeError:
        client = mqtt.Client(client_id=ENROLLD_USER)
    client.username_pw_set(ENROLLD_USER, secret)

    def on_connect(c, *_):
        c.subscribe(REQ_TOPIC, qos=1)
        audit("enrolld-connected", broker=f"{host}:{port}")

    def on_message(c, _u, m):
        parts = m.topic.split("/")
        if len(parts) != 4 or not TOKEN_ID_RE.match(parts[2]):
            return
        try:
            resp = handle_message(parts[2], m.payload)
        except Exception as e:  # never let one request stop the service
            audit("enrolld-error", token=parts[2], error=type(e).__name__)
            return
        if resp is not None:
            c.publish(f"iotfleet/enroll/{parts[2]}/response", json.dumps(resp), qos=1)

    client.on_connect, client.on_message = on_connect, on_message
    client.connect(host, port, keepalive=60)
    client.loop_start()
    try:
        while True:
            time.sleep(3600)
            token_purge()
    finally:
        client.loop_stop()


# --------------------------------------------------------------------------- CLI
def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("token-create"); s.add_argument("--expires-days", type=int, default=14); s.add_argument("--note", default="")
    sub.add_parser("token-list")
    s = sub.add_parser("token-revoke"); s.add_argument("id")
    sub.add_parser("token-purge")
    s = sub.add_parser("queue-list"); s.add_argument("--all", action="store_true")
    s = sub.add_parser("queue-show"); s.add_argument("key")
    s = sub.add_parser("queue-export"); s.add_argument("key"); s.add_argument("--dir", required=True)
    s = sub.add_parser("queue-approve"); s.add_argument("key"); s.add_argument("--cert", required=True); s.add_argument("--rings", required=True)
    s = sub.add_parser("queue-reject"); s.add_argument("key"); s.add_argument("--reason", required=True)
    s = sub.add_parser("queue-forget"); s.add_argument("key")
    sub.add_parser("daemon")
    sub.add_parser("mosquitto-hash")
    a = p.parse_args()

    if a.cmd == "token-create":
        print(token_create(a.expires_days, a.note))
    elif a.cmd == "token-list":
        print(f"{'TOKEN':16}  {'STATUS':9}  {'THING':16}  {'EXPIRES':20}  CREATED_BY  NOTE")
        for r in all_tokens():
            print(f"{r['id']:16}  {r['status']:9}  {r.get('thing') or '-':16}  {r['expires_at']:20}  {r['created_by']:10}  {r.get('note', '')}")
    elif a.cmd == "token-revoke":
        rec = load_token(a.id)
        if not rec:
            raise SystemExit("ERROR: no such token")
        if rec["status"] in ("active", "bound"):
            token_set_status(rec, "revoked", by=actor())
        audit("token-revoke", id=a.id, actor=actor())
    elif a.cmd == "token-purge":
        print(f"expired {token_purge()} token(s)")
    elif a.cmd == "queue-list":
        print(f"{'THING':16}  {'STATUS':9}  {'TOKEN':16}  {'HOST KEY':50}  {'OS':22}  LAST_SEEN")
        for e in all_entries():
            if a.all or e["status"] in ("pending", "conflict", "approved"):
                osd = f"{e['os'].get('id', '')} {e['os'].get('version_id', '')} {e['os'].get('arch', '')}"
                print(f"{e['thing']:16}  {e['status']:9}  {e['token_id']:16}  {e['ssh_host_key_fp']:50}  {osd:22}  {e.get('last_seen', '')}")
    elif a.cmd == "queue-show":
        e = dict(find_entry(a.key))
        e.pop("certificate_pem", None)
        print(json.dumps(e, indent=2, sort_keys=True))
    elif a.cmd == "queue-export":
        e = find_entry(a.key)
        os.makedirs(a.dir, mode=0o700, exist_ok=True)
        with open(os.path.join(a.dir, "device.csr"), "w") as fh:
            fh.write(e["csr"])
        with open(os.path.join(a.dir, "ssh_host_ed25519_key.pub"), "w") as fh:
            fh.write(e["ssh_host_key"] + "\n")
        osd = e.get("os") or {}
        print(f"THING={e['thing']}\nTOKEN={e['token_id']}\nSTATUS={e['status']}")
        for k in ("id", "version_id", "arch", "platform"):
            print(f"OS_{k.upper()}={osd.get(k, '')}")
    elif a.cmd == "queue-approve":
        queue_approve(a.key, a.cert, a.rings)
    elif a.cmd == "queue-reject":
        queue_reject(a.key, a.reason)
    elif a.cmd == "queue-forget":
        e = find_entry(a.key)
        e.update({"status": "forgotten", "forgotten_by": actor(), "forgotten_at": iso(now())})
        write_json(queue_path(e["token_id"]), e)
        tok = load_token(e["token_id"])
        if tok and tok["status"] in ("active", "bound"):
            token_set_status(tok, "revoked", by=e["forgotten_by"])
    elif a.cmd == "daemon":
        daemon()
    elif a.cmd == "mosquitto-hash":
        print(mosquitto_hash(sys.stdin.readline().rstrip("\n")))


if __name__ == "__main__":
    main()
