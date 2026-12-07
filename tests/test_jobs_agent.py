#!/usr/bin/env python3
"""Device jobs agent (iot-jobs-agent, embedded in edge/host-prep.sh): which jobs
it takes, what it reports, reboot completion across boots, and the rotation
hand-off. MQTT is replaced by a list of published messages; the host by a fake."""
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
THING = "edge-rpi-0000abcd"
B = f"$aws/things/{THING}/jobs"
CERT = "-----BEGIN CERTIFICATE-----\n" + ("A" * 64 + "\n") * 3 + "-----END CERTIFICATE-----\n"


def load_agent(tmp):
    src = subprocess.run(["bash", f"{REPO}/edge/host-prep.sh", "show-file", "iot-jobs-agent"],
                         capture_output=True, text=True, check=True).stdout
    path = f"{tmp}/iot_jobs_agent.py"
    open(path, "w").write(src)
    os.environ["IOT_DEVICE_ROOT"] = f"{tmp}/root"
    spec = importlib.util.spec_from_file_location("iot_jobs_agent", path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class FakeSystem:
    def __init__(self):
        self.boot = "boot-1"
        self.calls = []
        self.results = {}          # command name -> (rc, out, err)
        self.rebooted = False

    def run(self, *cmd, data=None):
        self.calls.append((cmd, data))
        name = os.path.basename(cmd[0])
        key = f"{name} {cmd[1]}" if len(cmd) > 1 else name
        return self.results.get(key, self.results.get(name, (0, "", "")))

    def boot_id(self):
        return self.boot

    def reboot(self):
        self.rebooted = True

    def os_release(self):
        return {"ID": "ubuntu", "VERSION_ID": "24.04"}

    def arch(self):
        return "aarch64"


class AgentTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.t = self.tmp.name
        self.m = load_agent(self.t)
        self.sent = []
        self.sys = FakeSystem()
        self.agent = self.new_agent()

    def tearDown(self):
        self.tmp.cleanup()

    def new_agent(self):
        return self.m.Agent(THING, lambda topic, body: self.sent.append((topic, body)), self.sys, state=f"{self.t}/state")

    def job(self, jid, doc, status="QUEUED"):
        self.agent.on_message(f"{B}/{jid}/get/accepted",
                              json.dumps({"execution": {"jobId": jid, "status": status, "jobDocument": doc}}).encode())

    def updates(self, jid):
        return [body for topic, body in self.sent if topic == f"{B}/{jid}/update"]

    def test_only_fleet_jobs_are_fetched(self):
        self.agent.on_message(f"{B}/notify", json.dumps({"timestamp": 1, "jobs": {"QUEUED": [
            {"jobId": "iotfleet-check-edge-rpi-0000abcd-20261206T120000Z"},
            {"jobId": "6c9d8b8e-greengrass-deployment"},
            {"jobId": "iotfleet-bad/../x"}]}}).encode())
        self.assertEqual([t for t, _ in self.sent], [f"{B}/iotfleet-check-edge-rpi-0000abcd-20261206T120000Z/get"])
        self.agent.on_message(f"{B}/get/accepted", json.dumps({"inProgressJobs": [{"jobId": "iotfleet-reboot-1"}],
                                                                "queuedJobs": [{"jobId": "abc"}]}).encode())
        self.assertEqual(self.sent[-1][0], f"{B}/iotfleet-reboot-1/get")
        del self.sent[1:]
        # an execution of a non-fleet job is never touched
        self.job("6c9d8b8e-greengrass-deployment", {"action": "reboot"})
        self.assertFalse(self.sys.rebooted)
        self.assertEqual(len(self.sent), 1)

    def test_unknown_action_is_rejected_and_nothing_runs(self):
        for doc in ({"action": "shell", "command": "rm -rf /"}, {}, ["reboot"]):
            self.job("iotfleet-x-1", doc)
            self.agent.done.clear()
        self.assertEqual([u["status"] for u in self.updates("iotfleet-x-1")], ["REJECTED"] * 3)
        self.assertEqual(self.sys.calls, [])
        self.assertFalse(self.sys.rebooted)

    def test_check_reports_state(self):
        os.makedirs(f"{self.t}/root/var/lib/iot-fleet-device", exist_ok=True)
        open(f"{self.t}/root/var/lib/iot-fleet-device/host-update.state", "w").write(
            "RELEASE=b3\nPACKAGES_TO=" + "c" * 64 + "\nRESULT=ok\nNUCLEUS_STAGED=none\n")
        os.makedirs(f"{self.t}/root/var/run", exist_ok=True)
        open(f"{self.t}/root/var/run/reboot-required", "w").write("*** System restart required ***\n")
        self.sys.results["edge-host-prep check"] = (1, "package iw not installed\n", "")
        self.sys.results["sha256sum"] = (0, "a" * 64 + "  /usr/local/sbin/edge-host-prep\n", "")
        self.sys.results["edge-host-prep package-state"] = (0, "b" * 64 + "\n", "")
        self.job("iotfleet-check-1", {"action": "check"})
        (u,) = self.updates("iotfleet-check-1")
        d = u["statusDetails"]
        self.assertEqual(u["status"], "SUCCEEDED")
        self.assertEqual(d["drift"], "package iw not installed")
        self.assertEqual(d["host_prep_sha256"], "a" * 64)
        self.assertEqual((d["host_update_release"], d["host_update_packages_to"], d["reboot_required"]), ("b3", "c" * 64, "yes"))
        self.assertEqual(d["packages_sha256"], "b" * 64)          # the live state, from edge-host-prep package-state
        self.assertEqual((d["os"], d["arch"], d["boot_id"]), ("ubuntu:24.04", "aarch64", "boot-1"))
        self.assertTrue(all(isinstance(v, str) and len(v) <= 1000 for v in d.values()))

    def test_reboot_completes_after_the_next_boot(self):
        self.job("iotfleet-reboot-1", {"action": "reboot"})
        self.assertTrue(self.sys.rebooted)
        self.assertEqual(self.updates("iotfleet-reboot-1")[-1]["status"], "IN_PROGRESS")
        # after the reboot: a new agent, a new boot id; the IN_PROGRESS job is not rerun
        self.sys.rebooted = False
        self.sys.boot = "boot-2"
        self.agent = self.new_agent()
        self.agent.on_connect()
        self.job("iotfleet-reboot-1", {"action": "reboot"}, status="IN_PROGRESS")
        self.assertFalse(self.sys.rebooted)
        last = self.updates("iotfleet-reboot-1")[-1]
        self.assertEqual(last["status"], "SUCCEEDED")
        self.assertEqual(last["statusDetails"]["previous_boot_id"], "boot-1")

    def test_reboot_that_did_not_happen_fails(self):
        self.job("iotfleet-reboot-1", {"action": "reboot"})
        self.agent = self.new_agent()          # agent restarted, same boot
        self.agent.on_connect()
        self.assertEqual(self.updates("iotfleet-reboot-1")[-1]["status"], "FAILED")

    def test_a_job_runs_once_per_session(self):
        self.job("iotfleet-check-1", {"action": "check"})
        self.job("iotfleet-check-1", {"action": "check"})
        self.assertEqual(len(self.updates("iotfleet-check-1")), 1)

    def test_rotation_hands_off_to_the_device_script(self):
        self.sys.results["iot-rotate-device csr"] = (0, "-----BEGIN CERTIFICATE REQUEST-----\nX\n-----END CERTIFICATE REQUEST-----\n", "")
        self.job("iotfleet-rotate-csr-1", {"action": "rotate-csr"})
        u = self.updates("iotfleet-rotate-csr-1")[-1]
        self.assertEqual(u["status"], "SUCCEEDED")
        self.assertIn("BEGIN CERTIFICATE REQUEST", u["statusDetails"]["csr"])
        self.job("iotfleet-rotate-activate-1", {"action": "rotate-activate", "certificate": CERT})
        cmd, data = self.sys.calls[-1]
        self.assertEqual(os.path.basename(cmd[0]), "iot-rotate-device")
        self.assertEqual((cmd[1], data), ("activate", CERT))
        self.assertEqual(self.updates("iotfleet-rotate-activate-1")[-1]["status"], "SUCCEEDED")

    def test_rotation_failure_and_bad_certificate(self):
        self.sys.results["iot-rotate-device activate"] = (1, "", "ERROR: no connection with the new certificate; previous pair restored\n")
        self.job("iotfleet-rotate-activate-1", {"action": "rotate-activate", "certificate": CERT})
        u = self.updates("iotfleet-rotate-activate-1")[-1]
        self.assertEqual(u["status"], "FAILED")
        self.assertIn("previous pair restored", u["statusDetails"]["reason"])
        n = len(self.sys.calls)
        self.job("iotfleet-rotate-activate-2", {"action": "rotate-activate", "certificate": "not a cert; rm -rf /"})
        self.assertEqual(self.updates("iotfleet-rotate-activate-2")[-1]["status"], "REJECTED")
        self.assertEqual(len(self.sys.calls), n)

    def test_greengrass_config_is_validated(self):
        p = f"{self.t}/config.yaml"
        open(p, "w").write('system:\n  privateKeyPath: "/etc/greengrass/device.key"\n  certificateFilePath: "/etc/greengrass/device.pem.crt"\n'
                           '  rootCaPath: "/etc/greengrass/AmazonRootCA1.pem"\n  thingName: "edge-rpi-0000abcd"\n'
                           'services:\n  aws.greengrass.NucleusLite:\n    configuration:\n      iotDataEndpoint: "abc-ats.iot.us-east-1.amazonaws.com"\n')
        c = self.m.gg_conf(p)
        self.assertEqual((c["thingName"], c["iotDataEndpoint"]), (THING, "abc-ats.iot.us-east-1.amazonaws.com"))
        open(p, "w").write('  thingName: "../../etc"\n  iotDataEndpoint: "evil.example.com"\n')
        with self.assertRaises(SystemExit):
            self.m.gg_conf(p)


if __name__ == "__main__":
    unittest.main()
