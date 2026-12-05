# Testing

This document is for people who change the code in this repository. It covers the local checks, which need no AWS account, network or Pi, and the live acceptance sequence for an AWS sandbox with two Raspberry Pis.

Every script the documentation invokes is committed executable (Git mode `100755`). Maintainers change modes with `git update-index --chmod=+x <file>`; `tests/test_release.sh` checks every script the documents mention.

## Local checks

Run these on the workstation before changing anything on the management station:

```bash
tests/run.sh
```

This runs, without AWS, network or Pi:
- `bash -n` on every script, including the files embedded in `host-prep.sh`
- Python compile checks
- rendering of every deployment, policy and management station configuration
- `git diff --check`
- these suites:

| Suite | Covers |
|---|---|
| `tests/test_release.sh` | release manifests, rendering, publishing, canary gating |
| `tests/test_enroll.sh` | queue approval, collisions, retries |
| `tests/test_policies.sh` | device and management station policy scope |
| `tests/test_host_prep.sh` | Pi baseline, image stage |
| `tests/test_image.sh` | image inputs on the workstation: the station's published public identity, Greengrass pin, bundle checks (baseline match, bad station files), pi-gen hand-off, refusal on the management station |
| `tests/test_station.sh` | management station install, `iotctl` identity and audit |
| `tests/test_certs.sh` | management station certificates: renewal, the try-before-switch step, root-only CA keys, migration from the older layout |
| `tests/test_lifecycle.sh` | patch, rotate, retire over a faked tunnel |
| `tests/test_tokencard.sh` | workstation token writers: format and card checks, batch order, unswapped cards |
| `tests/test_enrollsvc.py` | the full first-boot protocol between the real agent and the real management station service, in-process |

## Sandbox acceptance sequence (two Pis)

Run this only when an AWS sandbox account, a sandbox management station and two test Pis are explicitly available for changes.
- Use synthetic callsigns.
- Record results without secrets: no tokens, keys or account IDs. Certificate IDs may be truncated.

**Setup:**
1. [First-time setup](FIRST-TIME-SETUP.md) Part 2 (AWS steps 1–8) in the sandbox account.
2. First-time setup Part 3: install the management station and run `iotctl endpoints`. Add one administrator, `alice`. Create a second account, `bob`, but do not add it to `iot-management`.
3. Build two images ([DEVICE-SETUP.md](DEVICE-SETUP.md)): Pi A from the build-Pi path, Pi B from pi-gen.
4. `iotctl release prepare r1 --mycall N0CALL-10` (a synthetic callsign), then `iotctl release publish-release r1`.

| # | Action | Expected |
|---|---|---|
| 1 | `bob` (not in `iot-management`) runs `iotctl token list` | Refused by sudo or by the membership check. No audit start entry |
| 2 | Flash both cards and write tokens (`alice`). Boot both Pis | Both appear in `iotctl enroll queue` with distinct host-key fingerprints. Nothing created in AWS (`aws iot list-things` unchanged) |
| 3 | Copy Pi A's token to a third card and boot it in another Pi | Its request is refused (token bound to A) or held as a conflict. It never gets a certificate |
| 4 | `alice` approves A into Ring0 and B into Ring0; `iotctl enroll verify` both | Two things with distinct, exclusively attached certificates. Tokens consumed, and their broker logins gone (`mosquitto_sub` with the old token fails) |
| 5 | **Pi isolation:** from a laptop on the Pi network, `nmap` Pi A | All ports filtered. On Pi A (via tunnel), `curl https://example.com` fails and `curl https://<s3 bucket>.s3.<region>.amazonaws.com` reaches AWS |
| 6 | **Management station gateway:** from outside `PI_NETWORKS`, connect to management station 443/8883/53 | Refused. From a Pi network, a non-allow-listed SNI is closed |
| 7 | Deploy r1 to Ring0 and run `verify-canary r1 <A>` | Passes, with all four components running. CloudWatch logs and an S3 object for A exist |
| 8 | **Cross-device:** with A's certificate, subscribe to `$aws/things/<B>/tunnels/notify` and publish `$aws/things/<B>/jobs/x`. With A's TES credentials, write `aprs/thing=<B>/x` and the artifact bucket | All denied |
| 9 | `iotctl tunnel ssh <A>`: `id`, `sudo -n true`, try `ssh-add -l`, try `~C` | Session as `iot-manager` with working sudo. No agent, no escape. Audit shows `actor=alice` and the tunnel is tagged `actor=alice` |
| 10 | On A, `getent passwd` shells; try password SSH to A from the LAN | Only `iot-manager` is login-capable. LAN SSH is refused (firewall and localhost-only sshd) |
| 11 | **Failed rollout:** release r2 with a Receiver whose `Run` exits 1, deploy to Ring0 | Rolls back. `verify-canary r2` fails, so Ring1 promotion is refused |
| 12 | Redeploy r1 to Ring0 | Both back on r1 |
| 13 | **Patch A:** `detect`, `scan`, `apply`, `reboot`, `verify` | `scan` changes nothing. After reboot the firewall is reloaded, the tunnel works, Greengrass is HEALTHY and uploads resume |
| 14 | **Rotate A:** `rotate start`, `verify`, `rollback`; again `start`, `verify`, `finalize`, `verify` | Pi reconnects after rollback on the previous certificate. After finalize the old certificate is refused |
| 15 | **Retire B:** preview, then `--apply` | B's certificate is REVOKED, B is gone from the core devices, its host key is unpinned, and its S3 data is still readable |
| 16 | `gpasswd -d alice iot-management`; `alice` runs `iotctl token list` | Refused immediately. No device change needed |

Capture per step:

```
step | time (UTC) | actor | thing | component versions | baseline sha (patch detect) | core status | observed | pass/fail | notes
```

## Behavior that needs live validation

These are implemented to the documentation available, but only a sandbox can prove them:

1. **Greengrass nucleus lite:**
   - package name and version format of the pinned `.deb` (`GREENGRASS_LITE_PACKAGE`)
   - systemd target name (`greengrass-lite.target`) and the `ggcore` user owning `/etc/greengrass`
   - config keys in the generated `/etc/greengrass/config.yaml`: `runWithDefault.posixUser`, `greengrassDataPlanePort`
   - the reconnect log line `iot-rotate-device` waits for (`APRS_CONNECT_PATTERN`)
2. **Components on nucleus lite:**
   - `aws.greengrass.SecureTunneling` and `aws.greengrass.SystemLogForwarder` deploy and run
   - the Uploader's dependency on `aws.greengrass.TokenExchangeService` resolves to nucleus lite's built-in token service
   - the CloudWatch log group naming used by SystemLogForwarder, against the device role's log scopes
3. **Management station gateway:**
   - Greengrass, the credentials provider, S3 (including AWS-owned artifact buckets) and secure tunneling all work through the nginx SNI pass-through with dnsmasq answering `*.amazonaws.com`
   - the allow-list covers every hostname actually used
4. **Mosquitto:**
   - accepts the `$7$` PBKDF2-SHA512 password-file entries written by `enrollsvc.py`
   - reloads them on `systemctl reload`
   - the `pattern` ACLs isolate tokens from each other
5. **IoT policy variables:** `${iot:Connection.Thing.ThingName}` resolves for all of the nucleus's connections with the `EXCLUSIVE_THING` association. `${credentials-iot:ThingName}` is present in token-service credentials.
6. **Management station role:** the `iot:TunnelDestinationService` condition on `iot:OpenTunnel`, and the resource ARN formats in `station.json` for Greengrass deployments and core devices, are accepted by IAM.
7. **pi-gen:** `FIRST_USER_NAME=iot-manager` with `PUBKEY_ONLY_SSH`, and no `FIRST_USER_PASS`, behaves as expected at the chosen `PIGEN_REF`. `host-prep.sh apply --image` passes its final check in the chroot.
8. **Firewall:** the nftables ruleset loads early (`iot-firewall.service`), the first-boot DNS exception closes, and NetworkManager leaves `resolv.conf` alone (`dns=none`).
