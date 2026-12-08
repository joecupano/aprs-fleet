# Testing

This document is for people who change the code in this repository. It covers the local checks, which need no AWS account, network or device, and the live acceptance sequence for an AWS sandbox with two Raspberry devices.

Every script the documentation invokes is committed executable (Git mode `100755`). Maintainers change modes with `git update-index --chmod=+x <file>`; `tests/test_release.sh` checks every script the documents mention.

## Local checks

Run these on the workstation before changing anything on the management station:

```bash
tests/run.sh
```

This runs, without AWS, network or device:
- `bash -n` on every script, including the files embedded in `host-prep.sh`
- Python compile checks
- rendering of every deployment, policy and management station configuration
- `git diff --check`
- these suites:

| Suite | Covers |
|---|---|
| `tests/test_release.sh` | per-service release manifests, rendering to Base and service rings, publishing, canary gating (a canary pass for every architecture in the production ring; for Base, every architecture × service, and a passing host report from a `check` job whose package state matches the published change set's `TO`), rollback |
| `tests/test_services.sh` | the service registry: validation rules (component and data prefixes, Base limits, config regexes, templates), ring resolution, and a second service flowing into rings, releases and the device and station policies |
| `tests/test_enroll.sh` | queue approval, collisions, retries; ring sets (exactly one Base ring and exactly one service ring, production needs `--approve-production`); OS, platform and architecture checks for Pi and NUC |
| `tests/test_policies.sh` | device, management station and people (read-only, break-glass) policy scope; the fleet SCP (station-only actions, stop actions left alone, the 10,240-character limit); trail bucket policies; alert patterns |
| `tests/test_host_prep.sh` | device baseline v6 (Ubuntu 24.04, Pi and NUC): the station named by IP only, no network package sources, update timers masked, no package installs on a running device, the `package-state` list and its sha; the jobs agent and staged nucleus lite upgrade units and when they run, platform recorded once, OS refused unless Ubuntu 24.04, purged packages and the apt pin, wired-only netplan, plain `resolv.conf`, USB/serial/Bluetooth access for components, the `iot-wifi` scan helper and its single sudoers line, image stage |
| `tests/test_image.sh` | image inputs and build on the workstation: the station's published public identity, base-image pins (signed `SHA256SUMS`, 24.04 file names), Greengrass pins per architecture (`Architecture` field), one bundle per platform carrying only its architecture, `workstation/image/build-image.sh` input checks and the in-root steps (baseline applied, identity and build state stripped) with a stand-in chroot, refusal on the management station, the image's dpkg status and `PACKAGES_SHA256` recorded; the HostUpdate nucleus zips (deterministic, one architecture each) |
| `tests/test_hostupdate.sh` | package change sets: `workstation/hostupdate.sh` states (add, list, retire), `plan` and `build` against a stand-in apt (every from-state must reach the same state, explicit removals, the baseline's `PACKAGES` and `PURGED` enforced, deterministic `changes-<arch>.zip`); `apply-host-update.sh` on the device (zip and deb hashes checked, a state not in `FROM` refused, apt's simulation must predict `TO`, both refused before any change; install, verify, baseline, nucleus staging, skip on re-run) |
| `tests/test_jobs.sh` | `iotctl device` and `mgt-station/lib/jobs.sh`: job IDs and targets, ring rollout and abort settings, confirmations and production approval, waiting, cancel, AWS errors not mistaken for a missing job |
| `tests/test_jobs_agent.py` | the device's `iot-jobs-agent` against fake MQTT messages: only `iotfleet-` jobs, unknown actions REJECTED, each job once, reboot completed across a boot ID change, rotation actions |
| `tests/check_doc_links.py` | every relative link in `README.md` and `docs/*.md` points at an existing file, and every `#anchor` at a heading in it, so renumbering or renaming a step can't leave a dead link |
| `tests/test_access.sh` | Step 3.10: fleet-account trail (organization trail reused), alert topics and rules; refuses the management account or an account outside an Organization |
| `tests/test_org.sh` | `workstation/setup-org.sh`: every call through the `fleet-org` profile (and none through `fleet` with `--fleet-account`); account checks (management account, active fleet member); permission sets assigned to groups on the fleet account (never users, never the administrator set, never the management account); the SCP created from the rendered file and attached to the fleet account only; organization trail; management-account alerts; stops before any change if a console group is missing |
| `tests/test_layout.sh` | repository layout: the copied shared files are identical (`common.sh`, `fleetlib.py`, `policy.sh`, `host-prep.sh`); `mgt-station/` installs and runs with nothing else from the clone, and a re-install removes stale files; `workstation/` runs with only `edge/` and `mgt-station/services/` beside it; Step 3.9 reads a relative CA path from where you ran it |
| `tests/test_station.sh` | management station install, rendered gateway (DNS and NTP; SNI pass-through to the AWS endpoints and only the fleet's buckets plus `DEVICE_EXTRA_BUCKETS`, path-style S3 refused; no Ubuntu names, no apt cache; devices told the station by IP), `iotctl` identity and audit |
| `tests/test_certs.sh` | management station certificates: renewal, the try-before-switch step, root-only CA keys, migration from the older layout |
| `tests/test_lifecycle.sh` | rotation over faked IoT Jobs (CSR job, certificate job, resume after an offline device, finalize and rollback jobs), retire |
| `tests/test_rings.sh` | `iotctl rings`: show, add, move between canary and production (add before leave), switching service only with `--switch-service`; zero or two service rings refused; production approval; audit record |
| `tests/test_artifacts.sh` | self-contained component artifacts: `build-artifact.sh` lock (baseline and required packages left out) and build (programs checked for the right CPU, libraries by SONAME, reproducible zips, refusal on the station), the recipe architecture rule, the committed Receiver zips against their `build-info`, and the Receiver's device side (unpack checked against `build-info` and swapped whole, run only from the bundled runtime) |
| `tests/test_tokencard.sh` | workstation token writers: format and target checks (Pi boot partition, NUC EFI partition, `IOT-TOKEN` stick), batch order, unswapped cards; the same locations as the first-boot agent |
| `tests/test_enrollsvc.py` | the full first-boot protocol between the real agent and the real management station service, in-process; NUC thing names (SMBIOS plus the built-in wired NIC, duplicate UUIDs, USB adapters ignored); Pi model detection; token search order (boot partition, EFI partition, USB stick) |

## Sandbox acceptance sequence (one Pi and one NUC)

Run this only when an AWS sandbox account, a sandbox management station and two test devices (a Pi and a NUC) are explicitly available for changes. To reset the sandbox afterwards, see [LAB-SETUP.md](LAB-SETUP.md).
- Use synthetic callsigns.
- Record results without secrets: no tokens, keys or account IDs. Certificate IDs may be truncated.

**Setup:**
1. [First-time setup](FIRST-TIME-SETUP.md) Parts 2 and 3 (Steps 2.1 to 3.10) in a sandbox Organization: its management account, a fleet member account and a TEAM member account.
2. First-time setup Part 4: install the management station and run `iotctl endpoints`. Add one administrator, `alice`. Create a second account, `bob`, but do not add it to `iot-management`.
3. Build both images ([DEVICE-SETUP.md](DEVICE-SETUP.md)): device A is a Raspberry Pi (rpi image), device B a NUC (nuc image, token on an `IOT-TOKEN` stick).
4. On the workstation: pin Greengrass; record both images' package states (`workstation/hostupdate.sh states add arm64 build/image/<rpi image>.dpkg-status`, `states add amd64 build/image/<nuc image>.dpkg-status`); `workstation/image.sh hostupdate-artifact`; `workstation/hostupdate.sh build --snapshot <the images' snapshot>` (a change set with nothing to change); commit and update the station. `iotctl release prepare base p1`, `iotctl release publish-release base p1`; `iotctl release prepare aprs r1 --config MYCALL=N0CALL-10` (a synthetic callsign), then `iotctl release publish-release aprs r1`.

| # | Action | Expected |
|---|---|---|
| 1 | `bob` (not in `iot-management`) runs `iotctl token list` | Refused by sudo or by the membership check. No audit start entry |
| 2 | Write both images and tokens (`alice`). Boot both devices | Both appear in `iotctl enroll queue` with distinct host-key fingerprints. Nothing created in AWS (`aws iot list-things` unchanged) |
| 3 | Copy device A's token to a second Pi card and boot it in another Pi | Its request is refused (token bound to A) or held as a conflict. It never gets a certificate |
| 4 | `alice` approves A and B with `--base Base-Canary --service APRS-Canary`; `iotctl enroll verify` both | Two things with distinct, exclusively attached certificates. Tokens consumed, and their broker logins gone (`mosquitto_sub` with the old token fails) |
| 5 | **Device isolation:** from a laptop on the device network, `nmap` device A | All ports filtered. On device A (via tunnel), `curl https://example.com` fails and `curl https://<s3 bucket>.s3.<region>.amazonaws.com` reaches AWS |
| 6 | **Management station gateway:** from outside `EDGE_NETWORKS`, connect to management station 443/8883/8884/53 | Refused. From a device network, port 3142 is closed, a non-allow-listed SNI is closed (`curl https://snapshot.ubuntu.com` and `curl https://<other account's bucket>.s3.<region>.amazonaws.com` fail), and the refusal appears in `/var/log/nginx/iot-fleet-stream.log` as `invalid.invalid` |
| 7 | Deploy `base p1` to `Base-Canary` and `aprs r1` to `APRS-Canary`; run `verify-canary base p1` and `verify-canary aprs r1` on A (`aarch64`) and on B (`x86_64`) | All pass, with SecureTunneling, SystemLogForwarder, HostUpdate (FINISHED), Receiver and Uploader on both architectures, and CloudWatch logs and an S3 object for each. `iotctl device check` on both reports `host_update_result=ok` and `packages_sha256` equal to `host_update_packages_to` |
| 8 | **Cross-device:** with A's certificate, subscribe to `$aws/things/<B>/tunnels/notify` and publish `$aws/things/<B>/jobs/x`. With A's TES credentials, write `aprs/thing=<B>/x` and the artifact bucket | All denied |
| 9 | `iotctl tunnel ssh <A>`: `id`, `sudo -n true`, try `ssh-add -l`, try `~C` | Session as `iot-admin` with working sudo. No agent, no escape. Audit shows `actor=alice` and the tunnel is tagged `actor=alice` |
| 10 | On A, `getent passwd` shells; try password SSH to A from the LAN | Only `iot-admin` is login-capable. LAN SSH is refused (firewall and localhost-only sshd) |
| 11 | **Failed rollout:** APRS release r2 with a Receiver whose `Run` exits 1, deploy to `APRS-Canary` | Rolls back; SecureTunneling (from Base) keeps running. `verify-canary aprs r2` fails, so `APRS-Prod` promotion is refused |
| 12 | Redeploy `aprs r1` to `APRS-Canary` | Both back on r1 |
| 13 | **Host update A and B:** `hostupdate.sh build --snapshot <newer>` (including a kernel upgrade, one `--add` and one `--remove`) and a newer pinned nucleus lite; `base p2` to `Base-Canary`; `device check`; `device reboot`; `verify-canary base p2` on both | Packages change offline from the change set only, and `packages_sha256` equals its `TO`; check shows `reboot_required=yes` and the staged nucleus. After the reboot job completes, `nucleus_result=ok <version>`, the firewall is reloaded, the tunnel works, Greengrass is HEALTHY and uploads resume. `deploy Base-Prod p2` is refused until both pass |
| 14 | **Rotate A** (over IoT Jobs): `rotate start`, `verify`, `rollback`; again `start`, `verify`, `finalize`, `verify` | Device reconnects after rollback on the previous certificate. After finalize the old certificate is refused |
| 15 | **Retire B:** preview, then `--apply` | B's certificate is REVOKED, B is gone from the core devices, its host key is unpinned, and its S3 data is still readable |
| 16 | `gpasswd -d alice iot-management`; `alice` runs `iotctl token list` | Refused immediately. No device change needed |
| 17 | **SCP:** with the standing `AdministratorAccess` (before Step 5.4), try `aws greengrassv2 create-deployment` and `aws iot create-certificate-from-csr` on the workstation; try `aws cloudtrail stop-logging --name iot-fleet-account-trail` (if it exists) with `IoTFleetBreakGlass` | Both fleet calls are denied by a service control policy. The trail call is denied. `iotctl` deployments still work |
| 18 | **Steps 5.1 to 5.3:** deploy TEAM; request `AdministratorAccess` on the fleet account as an `IoTFleetAdmins` member, approve it as an `IoTFleetApprovers` member, sign in, then end the request | The session works while the request is active, and an `iot-fleet-access-elevated-session` alert arrives from the fleet account. After the request ends, the assignment is gone |
| 19 | **Step 5.4:** remove the standing `AdministratorAccess` assignment from `IoTFleetAdmins` | A `DeleteAccountAssignment` alert arrives. `iotctl endpoints` still works. A bootstrap script now fails with access denied |
| 20 | Sign in with `IoTFleetReadOnly`; try to cancel a deployment and revoke a certificate | Views work; both changes are denied |
| 21 | Sign in with `IoTFleetBreakGlass`; deactivate device A's certificate, then try to create a deployment | Session alert arrives. Deactivation works, and the deployment is denied. Reactivate it through a TEAM request afterwards |

Capture per step:

```
step | time (UTC) | actor | thing | component versions | baseline sha (device check) | core status | observed | pass/fail | notes
```

## Behavior that needs live validation

These are implemented to the documentation available, but only a sandbox can prove them:

1. **Greengrass nucleus lite:**
   - package name and version format of the pinned `.deb` (`GREENGRASS_LITE_PACKAGE`)
   - systemd target name (`greengrass-lite.target`) and the `ggcore` user owning `/etc/greengrass`
   - config keys in the generated `/etc/greengrass/config.yaml`: `runWithDefault.posixUser`, `greengrassDataPlanePort`
   - the reconnect log line `iot-rotate-device` and `iot-staged-upgrade` wait for (`FLEET_CONNECT_PATTERN`)
   - installing a nucleus lite `.deb` over the running one from `iot-staged-upgrade` (after `greengrass-lite.target`), and reinstalling the previous version with `--allow-downgrades` when the new one does not reconnect
2. **Components on nucleus lite:**
   - `aws.greengrass.SecureTunneling` and `aws.greengrass.SystemLogForwarder` deploy and run
   - the Uploader's dependency on `aws.greengrass.TokenExchangeService` resolves to nucleus lite's built-in token service
   - the CloudWatch log group naming used by SystemLogForwarder, against the device role's log scopes
   - the platform architecture nucleus lite reports on a NUC: the Receiver's manifests and `check-recipe` assume `amd64` (Pi: `aarch64`). If it reports `x86_64`, change `RECIPE_ARCHES` in `fleetlib.py` and the recipe
   - the Receiver's Install step unpacks its zip into `{work:path}/runtime` (`unpack-runtime.py`), and on both a Pi and a NUC the bundled `rtl_fm` and `direwolf` run with only the baseline's libraries; `edge/aprs_check.sh` finds the runtime under `/var/lib/greengrass`
3. **Management station gateway:**
   - Greengrass, the credentials provider, S3 (including AWS-owned artifact buckets) and secure tunneling all work through the nginx SNI pass-through with dnsmasq answering `*.amazonaws.com`
   - the allow-list covers every hostname actually used. On the first Base and APRS deployments, read the server names marked `invalid.invalid` in `/var/log/nginx/iot-fleet-stream.log`; the AWS-owned Greengrass artifact buckets among them go into `DEVICE_EXTRA_BUCKETS`, then re-run `install.sh` and redeploy
   - a 24-hour capture on the station's device interface shows device traffic only to the station's own services (DNS, NTP, broker, enrollment, SNI pass-through) and, through the pass-through, only allow-listed AWS names
4. **Mosquitto:**
   - accepts the `$7$` PBKDF2-SHA512 password-file entries written by `enrollsvc.py`
   - reloads them on `systemctl reload`
   - the `pattern` ACLs isolate tokens from each other
5. **IoT policy variables:** `${iot:Connection.Thing.ThingName}` resolves for all of the nucleus's connections with the `EXCLUSIVE_THING` association. `${credentials-iot:ThingName}` is present in token-service credentials.
6. **Management station role:** the `iot:TunnelDestinationService` condition on `iot:OpenTunnel`, and the resource ARN formats in `station.json` for Greengrass deployments and core devices, are accepted by IAM.
7. **Image build:** `workstation/image/build-image.sh` on a real workstation for both platforms:
   - `host-prep.sh apply --image` passes its final check in the chroot (arm64 under qemu-user-static); purging snapd and cloud-init inside the chroot leaves no seeded snaps or cloud-init state
   - installing `linux-generic` in the NUC cloud image's chroot updates GRUB, and the image boots on an N100 with UEFI (Secure Boot on and off)
   - the Pi image boots on a Pi 4 and a Pi 5; the root filesystem grows to the card on first boot
8. **Access controls (`workstation/setup-org.sh`, Step 3.10, TEAM):**
   - the organization trail covers the fleet account for EventBridge: a member account's EventBridge receives `AWS API Call via CloudTrail` events with only the organization trail logging, and `describe-trails` in the member lists it with `IsOrganizationTrail` true (Step 3.10 relies on both)
   - `create-trail --is-organization-trail` works after `enable-aws-service-access` for CloudTrail, with the bucket policy's `AWSLogs/<org id>/` prefix
   - each alert fires in the region it's created for: Identity Center changes (Identity Center region), Organizations changes (`us-east-1`), `AssumeRoleWithSAML` for administrator or break-glass sessions, and root activity and console sign-ins (`us-east-1`)
   - Identity Center changes TEAM makes as delegated administrator are recorded in the TEAM account, not the management account, so `iot-fleet-access-identity-center` doesn't see them. The fleet account's `iot-fleet-access-elevated-session` alert is what catches a TEAM-granted session. Confirm, and decide whether TEAM's own notifications are enough for requests and approvals
   - the SCP: `aws:PrincipalArn` with `ArnNotLike` matches `IoTFleetStationRole` for both credential modes (instance profile and Roles Anywhere sessions), and the `AWSReservedSSO_AdministratorAccess_*` pattern matches Identity Center's role path
   - registering TEAM's account as delegated administrator (Identity Center, CloudTrail Lake, account management) shows up as `RegisterDelegatedAdministrator` events that `iot-fleet-access-organization` matches
   - TEAM, as delegated administrator, can assign and remove `AdministratorAccess` on the fleet account (it must not be provisioned to the management account)
   - the `wildcard` role-ARN pattern matches the actual `AWSReservedSSO_…` role ARN, including its region path segment
   - the alert email template renders as intended
   - the console pages operators use work with `IoTFleetReadOnly`, and the break-glass actions work with `IoTFleetBreakGlass` (the console may call actions the policies don't list)
9. **Firewall:** the nftables ruleset loads early (`iot-firewall.service`), first boot works with the station named only by IP (no DNS exception: nothing resolves before the station's dnsmasq), and `/etc/resolv.conf` stays a plain file naming only the station (systemd-resolved is masked).
10. **Updates pushed through AWS, on a Pi and on a NUC:**
   - `iot-jobs-agent` connects as `<thing>#jobs` alongside nucleus lite (same certificate, no disconnects of either client), and nucleus lite ignores `iotfleet-` jobs in the default namespace (it uses only `namespace-aws-gg-deployment`)
   - `jobs/notify` and `jobs/get/accepted` payloads match what the agent parses; a job queued while the device is offline runs when it reconnects
   - HostUpdate runs as root (`RequiresPrivilege`) from its Run step on nucleus lite and shows FINISHED; Greengrass runs it again at each start and it skips the work
   - the offline apt transaction from a change set (local debs only, `SourceList=/dev/null`, `--no-download`) on arm64 and amd64: the simulation predicts the device's real result, including a kernel upgrade, a removal and an added package; it completes without prompts, and the device boots the new kernel after the reboot job
   - change-set size on a Pi: the download from S3 and the free space needed in the Greengrass artifact store and `/var/cache`
   - `packages_sha256` on a freshly flashed device equals the `PACKAGES_SHA256` in its image manifest (first boot changes no package)
   - a reboot job completes as SUCCEEDED from the next boot; a ring reboot respects the rollout rate
   - rotation end to end: the CSR fits in the job's status details, and the certificate fits in the job document
10. **Ubuntu 24.04 baseline, on a Pi and on a NUC:**
   - `ssh.service` (not `ssh.socket`) listens on localhost only, with the host key `iot-hostkey.service` made on first boot
   - `iot-growfs` grows the root filesystem once; WiFi stays unassociated (`iw dev` shows no link) and `sudo -u ggc_user sudo -n /usr/local/sbin/iot-wifi scan` lists access points
   - `ggc_user` can open an RTL-SDR (`plugdev`), a USB serial adapter (`dialout`) and BlueZ over D-Bus (`bluetooth`); check Ubuntu's BlueZ D-Bus policy grants that group what components need
   - no network package sources (`ubuntu.sources` and `sources.list` empty, no apt lists), `apt-daily`, `motd-news`, `fwupd-refresh`, `update-notifier`, `ua-timer` and `esm-cache` masked, and nothing on the device starts apt (`journalctl` over 24 hours)
   - a NUC's thing name stays the same after a reboot and after re-imaging; two NUCs with the same SMBIOS UUID get different names
   - first boot finds the token on the Pi boot partition, the NUC EFI partition and a USB stick labelled `IOT-TOKEN`, and the stick's copy is wiped
