#!/usr/bin/env python3
"""Enrollment protocol tests: station service (mgt-station/lib/enrollsvc.py) and the Pi's
first-boot agent (embedded in edge/host-prep.sh), wired together in-process
instead of over MQTT/TLS. Synthetic identities only; no network, no AWS."""
import importlib.util
import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
import datetime as dt

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(REPO, "mgt-station", "lib"))


def sh(*cmd, data=None):
    return subprocess.run(cmd, input=data, capture_output=True, check=True).stdout


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.t = self.tmp.name
        os.environ.update({"FLEET_STATE_DIR": f"{self.t}/station", "IOT_MQTT_PASSWD": f"{self.t}/passwd",
                           "IOT_MQTT_RELOAD": "true", "FLEET_ACTOR": "alice", "AWS_REGION": "us-east-1",
                           "IOT_DATA_EP": "example0000000-ats.iot.us-east-1.amazonaws.com",
                           "IOT_CRED_EP": "example0000000.credentials.iot.us-east-1.amazonaws.com",
                           "TES_ALIAS": "GreengrassV2TokenExchangeRoleAlias"})
        import enrollsvc
        self.s = importlib.reload(enrollsvc)
        sh("openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", "-nodes",
           "-keyout", f"{self.t}/ca.key", "-out", f"{self.t}/ca.pem", "-subj", "/CN=Test CA", "-days", "2")

    def tearDown(self):
        self.tmp.cleanup()

    def csr(self, cn, name="dev"):
        sh("openssl", "req", "-new", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", "-nodes",
           "-keyout", f"{self.t}/{name}.key", "-out", f"{self.t}/{name}.csr", "-subj", f"/CN={cn}")
        return open(f"{self.t}/{name}.csr").read()

    def sign(self, csr_pem, out):
        with open(f"{self.t}/s.csr", "w") as fh:
            fh.write(csr_pem)
        sh("openssl", "x509", "-req", "-in", f"{self.t}/s.csr", "-CA", f"{self.t}/ca.pem", "-CAkey",
           f"{self.t}/ca.key", "-CAcreateserial", "-days", "2", "-out", out)
        return out

    def hostkey(self):
        self.n = getattr(self, "n", 0) + 1
        f = f"{self.t}/hk{self.n}"
        sh("ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", f)
        return " ".join(open(f + ".pub").read().split()[:2])

    def request(self, thing, csr=None, hk=None):
        return json.dumps({"v": 1, "thing": thing, "csr": csr or self.csr(thing), "ssh_host_key": hk or self.hostkey(),
                           "os": {"id": "raspios", "version_id": "12", "arch": "aarch64"}}).encode()


class TokensAndBroker(Base):
    def test_token_stores_only_hashes_and_broker_login(self):
        token = self.s.token_create(14, "bench 3")
        tid, secret = self.s.TOKEN_RE.match(token).groups()
        rec = json.load(open(self.s.token_path(tid)))
        self.assertEqual(rec["created_by"], "alice")
        self.assertEqual(rec["status"], "active")
        self.assertNotIn(secret, json.dumps(rec))
        line = [l for l in open(os.environ["IOT_MQTT_PASSWD"]) if l.startswith(tid + ":")][0].strip()
        self.assertRegex(line, r"^[0-9a-f]{16}:\$7\$101\$[A-Za-z0-9+/=]+\$[A-Za-z0-9+/=]+$")
        self.assertTrue(self.s.mosquitto_verify(secret, line.split(":", 1)[1]))
        self.assertFalse(self.s.mosquitto_verify("wrong", line.split(":", 1)[1]))
        for f in os.listdir(os.path.dirname(self.s.token_path(tid))):
            self.assertNotIn(secret, open(os.path.join(os.path.dirname(self.s.token_path(tid)), f)).read())

    def test_revoke_and_expiry_remove_broker_login(self):
        tid = self.s.token_create(14, "").split(".")[0]
        rec = self.s.load_token(tid)
        self.s.token_set_status(rec, "revoked", by="alice")
        self.assertNotIn(tid, open(os.environ["IOT_MQTT_PASSWD"]).read())
        tid2 = self.s.token_create(1, "").split(".")[0]
        rec = self.s.load_token(tid2)
        rec["expires_at"] = "2000-01-01T00:00:00Z"
        self.s.write_json(self.s.token_path(tid2), rec)
        resp = self.s.handle_message(tid2, self.request("edge-rpi-0000abcd"))
        self.assertEqual(resp["status"], "rejected")
        self.assertEqual(self.s.load_token(tid2)["status"], "expired")
        self.assertNotIn(tid2, open(os.environ["IOT_MQTT_PASSWD"]).read())

    def test_token_options_validated(self):
        with self.assertRaises(SystemExit):
            self.s.token_create(0, "")
        with self.assertRaises(SystemExit):
            self.s.token_create(14, "bad;note")


class RequestValidation(Base):
    def setUp(self):
        super().setUp()
        self.tid = self.s.token_create(14, "").split(".")[0]

    def assertRejected(self, payload, reason):
        resp = self.s.handle_message(self.tid, payload)
        self.assertEqual(resp["status"], "rejected", resp)
        self.assertIn(reason, resp["reason"])
        self.assertEqual(self.s.all_entries(), [])

    def test_invalid_requests_never_reach_the_queue(self):
        self.assertRejected(b"{not json", "malformed")
        self.assertRejected(b"x" * 20000, "too large")
        self.assertRejected(self.request("edge-rpi-XYZ"), "invalid thing name")
        self.assertRejected(self.request("edge-rpi-0000abcd", csr=self.csr("edge-rpi-ffff0000")), "common name")
        self.assertRejected(self.request("edge-rpi-0000abcd", hk="ssh-rsa AAAA"), "SSH host key")
        bad_os = json.loads(self.request("edge-rpi-0000abcd")); bad_os["os"] = {"id": "x; rm -rf /"}
        self.assertRejected(json.dumps(bad_os).encode(), "os info")

    def test_unknown_token_is_rejected(self):
        resp = self.s.handle_message("0123456789abcdef", self.request("edge-rpi-0000abcd"))
        self.assertEqual(resp["status"], "rejected")

    def test_valid_request_is_queued_pending_and_binds_token(self):
        resp = self.s.handle_message(self.tid, self.request("edge-rpi-0000abcd"))
        self.assertEqual(resp, {"status": "pending"})
        e = self.s.find_entry("edge-rpi-0000abcd")
        self.assertEqual((e["status"], e["token_created_by"]), ("pending", "alice"))
        self.assertTrue(e["ssh_host_key_fp"].startswith("SHA256:"))
        self.assertEqual(self.s.load_token(self.tid)["thing"], "edge-rpi-0000abcd")
        # the same token cannot be reused for another device
        resp = self.s.handle_message(self.tid, self.request("edge-rpi-ffff0000"))
        self.assertIn("bound to another device", resp["reason"])

    def test_two_tokens_claiming_one_thing_is_a_conflict(self):
        self.s.handle_message(self.tid, self.request("edge-rpi-0000abcd"))
        tid2 = self.s.token_create(14, "").split(".")[0]
        self.assertEqual(self.s.handle_message(tid2, self.request("edge-rpi-0000abcd", hk=None)), {"status": "pending"})
        e2 = self.s.find_entry(tid2)
        self.assertEqual(e2["status"], "conflict")
        with self.assertRaises(SystemExit):           # ambiguous by thing name
            self.s.find_entry("edge-rpi-0000abcd")
        with self.assertRaises(SystemExit):           # a conflict cannot be approved
            self.s.queue_approve(tid2, self.sign(e2["csr"], f"{self.t}/c.pem"), "Base-Canary")

    def test_changed_request_on_same_token_is_a_conflict(self):
        self.s.handle_message(self.tid, self.request("edge-rpi-0000abcd"))
        self.s.handle_message(self.tid, self.request("edge-rpi-0000abcd"))   # new CSR + host key
        self.assertEqual(self.s.find_entry(self.tid)["status"], "conflict")

    def test_approve_requires_matching_certificate_and_endpoints(self):
        self.s.handle_message(self.tid, self.request("edge-rpi-0000abcd"))
        other = self.sign(self.csr("edge-rpi-0000abcd", name="other"), f"{self.t}/other.pem")
        with self.assertRaises(SystemExit):
            self.s.queue_approve("edge-rpi-0000abcd", other, "Base-Canary")
        good = self.sign(self.s.find_entry(self.tid)["csr"], f"{self.t}/good.pem")
        os.environ["IOT_DATA_EP"] = ""
        with self.assertRaises(SystemExit):
            self.s.queue_approve("edge-rpi-0000abcd", good, "Base-Canary")

    def test_reject_revokes_token(self):
        self.s.handle_message(self.tid, self.request("edge-rpi-0000abcd"))
        self.s.queue_reject("edge-rpi-0000abcd", "unknown device")
        self.assertEqual(self.s.load_token(self.tid)["status"], "revoked")
        resp = self.s.handle_message(self.tid, self.request("edge-rpi-0000abcd"))
        self.assertEqual(resp["status"], "rejected")


class FirstBootEndToEnd(Base):
    """The real agent against the real station service, minus MQTT."""

    def setUp(self):
        super().setUp()
        d = self.dev = f"{self.t}/pi"
        for p in ("etc/iot-fleet", "sys/firmware/devicetree/base", "boot/firmware", "etc/ssh"):
            os.makedirs(f"{d}/{p}")
        open(f"{d}/etc/iot-fleet/station.conf", "w").write("STATION_HOST=192.0.2.10\nSTATION_ENROLL_PORT=8884\n")
        open(f"{d}/sys/firmware/devicetree/base/serial-number", "wb").write(b"100000000000abcd\0")
        open(f"{d}/etc/os-release", "w").write('ID=debian\nVERSION_ID="12"\n')
        open(f"{d}/etc/rpi-issue", "w").write("Raspberry Pi reference\n")
        os.environ["IOT_DEVICE_ROOT"] = d
        src = sh("bash", f"{REPO}/edge/host-prep.sh", "show-file", "iot-firstboot")
        open(f"{self.t}/iot_firstboot.py", "wb").write(src)
        spec = importlib.util.spec_from_file_location("iot_firstboot", f"{self.t}/iot_firstboot.py")
        self.a = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.a)
        station = self.s

        class InProcess:
            def __init__(self, c, tid, secret):
                # Same check the broker makes: username/password against the password file
                self.tid = tid
                lines = [l.strip().split(":", 1) for l in open(os.environ["IOT_MQTT_PASSWD"]) if l.strip()]
                if not any(u == tid and station.mosquitto_verify(secret, h) for u, h in lines):
                    raise OSError("broker login refused")

            def exchange(self, payload, wait=True):
                return station.handle_message(self.tid, json.dumps(payload).encode())
        self.T = InProcess

    def test_pending_then_approved_then_delivered(self):
        token = self.s.token_create(14, "card 7")
        tid = token.split(".")[0]
        boot = f"{self.dev}/boot/firmware/iot-enroll.token"
        open(boot, "w").write(token + "\n")
        noop = lambda _s: None
        # round 1: request queued, nothing in AWS yet, token moved off the boot partition
        self.assertEqual(self.a.enroll(self.T, sleep=noop, max_rounds=1), 1)
        self.assertFalse(os.path.exists(boot))
        saved = f"{self.dev}/var/lib/iot-fleet-device/token"
        self.assertEqual(oct(os.stat(saved).st_mode & 0o777), "0o600")
        key = f"{self.dev}/etc/greengrass/device.key"
        self.assertEqual(oct(os.stat(key).st_mode & 0o777), "0o600")
        e = self.s.find_entry("edge-rpi-0000abcd")
        self.assertEqual(e["status"], "pending")
        self.assertEqual(e["os"]["id"], "raspios")
        # the private key never left the device: the queue holds only the CSR
        self.assertNotIn("PRIVATE KEY", json.dumps(e))
        # an iot-management member approves (AWS half faked by signing the CSR)
        self.s.queue_approve("edge-rpi-0000abcd", self.sign(e["csr"], f"{self.t}/cert.pem"), "Base-Canary")
        # round 2: certificate delivered, Greengrass configured, token consumed
        self.assertEqual(self.a.enroll(self.T, sleep=noop, max_rounds=1), 0)
        gg = open(f"{self.dev}/etc/greengrass/config.yaml").read()
        self.assertIn('thingName: "edge-rpi-0000abcd"', gg)
        self.assertIn('iotDataEndpoint: "example0000000-ats.iot.us-east-1.amazonaws.com"', gg)
        self.assertIn('privateKeyPath: "/etc/greengrass/device.key"', gg)
        self.assertTrue(os.path.exists(f"{self.dev}/var/lib/iot-fleet-device/enrolled"))
        self.assertFalse(os.path.exists(saved))
        self.assertEqual(self.s.find_entry(tid)["status"], "delivered")
        self.assertEqual(self.s.load_token(tid)["status"], "consumed")
        self.assertNotIn(tid, open(os.environ["IOT_MQTT_PASSWD"]).read())

    def test_rejected_device_stops(self):
        token = self.s.token_create(14, "")
        open(f"{self.dev}/boot/firmware/iot-enroll.token", "w").write(token)
        self.a.enroll(self.T, sleep=lambda _s: None, max_rounds=1)
        self.s.queue_reject("edge-rpi-0000abcd", "not ours")
        with self.assertRaises(OSError):              # revoked token: broker refuses the login
            self.a.enroll(self.T, sleep=lambda _s: None, max_rounds=1)

    def test_approval_for_another_key_is_refused_by_the_device(self):
        token = self.s.token_create(14, "")
        open(f"{self.dev}/boot/firmware/iot-enroll.token", "w").write(token)
        self.a.enroll(self.T, sleep=lambda _s: None, max_rounds=1)
        tid = token.split(".")[0]
        e = self.s.find_entry(tid)
        # simulate a tampered approval: certificate for some other key
        forged = self.sign(self.csr("edge-rpi-0000abcd", name="forged"), f"{self.t}/forged.pem")
        e.update({"status": "approved", "certificate_pem": open(forged).read(), "aws_region": "us-east-1",
                  "iot_data_endpoint": os.environ["IOT_DATA_EP"], "iot_cred_endpoint": os.environ["IOT_CRED_EP"],
                  "iot_role_alias": "GreengrassV2TokenExchangeRoleAlias", "ring": "Base-Canary"})
        e["cert_sha256"] = __import__("hashlib").sha256(e["certificate_pem"].encode()).hexdigest()
        self.s.write_json(self.s.queue_path(tid), e)
        with self.assertRaises(ValueError):
            self.a.enroll(self.T, sleep=lambda _s: None, max_rounds=1)
        self.assertFalse(os.path.exists(f"{self.dev}/etc/greengrass/device.pem.crt"))
        self.assertFalse(os.path.exists(f"{self.dev}/var/lib/iot-fleet-device/enrolled"))

    def test_missing_or_malformed_token(self):
        with self.assertRaises(FileNotFoundError):
            self.a.enroll(self.T, sleep=lambda _s: None, max_rounds=1)
        open(f"{self.dev}/boot/firmware/iot-enroll.token", "w").write("not-a-token")
        with self.assertRaises(SystemExit):
            self.a.enroll(self.T, sleep=lambda _s: None, max_rounds=1)


if __name__ == "__main__":
    unittest.main(verbosity=1)
