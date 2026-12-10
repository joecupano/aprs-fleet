# Device management

This document covers looking after the fleet once it is running: the edge devices, Raspberry devices and NUCs alike (shell access, host updates, device actions, certificates, retirement), and the management station itself (administrators, audit, updates, keys, certificates and recovery). Software releases to the devices are in [APP-MANAGEMENT.md](APP-MANAGEMENT.md).

Every command runs as `iotctl …` from your own account on the management station. You must be in the `iot-management` group. Each command is written to the audit log with your account name.

## Command overview

| Workflow | Commands | Approval / rollback points |
|---|---|---|
| **Enrollment tokens** | `iotctl token create [--expires-days N] [--note …]`, `token list`, `token revoke <id>`, `token purge` | The secret is printed once; the management station stores only hashes. Revoking deletes the broker login |
| **Status** | `iotctl status <thing>`, `iotctl health <thing>`, `iotctl data <thing>` | Read-only |
| **Shell on a device** | `iotctl tunnel ssh <thing> [--minutes N]`, `tunnel list [<thing>]`, `tunnel close <tunnel-id>` | Opens a session as `iot-admin`, the device's only account, checking the pinned host key. The management station key is used on your behalf, with no forwarding and no escape character. The tunnel closes on exit |
| **Change a device's rings** | `iotctl rings show <thing>`, `rings add <thing> <ring> [--approve-production] [--switch-service]` | Asks you to type `<thing>:add:<ring>`, or `<thing>:switch:<ring>` when the device changes service. The new ring is added before the old one is left. Every device keeps exactly one Base ring and one service ring. Recorded in `enrollments/<thing>/rings.tsv` |
| **Host updates** (packages, baseline, nucleus lite) | `workstation/hostupdate.sh build` (a package change set) → a Base release with the new HostUpdate version → deploy `Base-Canary` → `verify-canary` → `Base-Prod` | Carried by the `com.ne2z.platform.HostUpdate` component through Greengrass; devices never fetch packages themselves. `Base-Prod` needs a verified canary for every architecture × service it contains. Never reboots by itself |
| **Device actions** | `iotctl device check\|reboot\|restart-greengrass <thing>`, `device reboot --ring <ring>`, `device jobs <thing>`, `device job <id>`, `device cancel <id>` | AWS IoT Jobs, run by the device's `iot-jobs-agent` from a fixed list of actions. `check` changes nothing. Others ask you to type `<thing>:<action>`; a production ring needs `--approve-production` |
| **Rotate a certificate** | `iotctl rotate start <thing>` → `rotate verify` → `rotate finalize` → `rotate verify` | Runs over AWS IoT Jobs. The device makes the new key. If Greengrass doesn't reconnect, the device restores the previous pair itself. The old certificate stays ACTIVE until `finalize`, then INACTIVE (reversible); `rotate rollback` undoes. Use `rotate inventory` for expiry |
| **Revoke on compromise** | `iotctl rotate revoke <thing> <cert-id>` | Immediate and irreversible |
| **Retire a device** | `iotctl retire <thing>` (preview) → `iotctl retire <thing> --apply --confirm <thing>` | Revokes certificates, removes associations, ring membership and the core device, closes tunnels, unpins the host key and closes the enrollment record. Safe to re-run; S3 data is kept |
| **Administrators** | `usermod -aG iot-management <user>` / `gpasswd -d <user> iot-management` (root) | Removing someone takes one step and needs no device change |
| **Station certificates** | `iotctl station certs`, `iotctl station renew-certs [--force]` | Renewal is automatic (daily timer); these show status and renew on demand |
| **Audit** | `iotctl audit [N]`, `/var/log/iot-fleet/audit.log`, syslog `iotctl` | Every command, with the person's account name. Tunnels, deployments and approvals are also tagged with it in AWS |

---

## The edge devices

Everything in this section works the same on a Raspberry Pi (`edge-rpi-…`) and a NUC (`edge-nuc-…`).

### Check a device

```bash
iotctl status edge-rpi-1a2b3c4d                 # deployments and installed components
iotctl health edge-rpi-1a2b3c4d                 # core device status and recent logs
iotctl data   edge-rpi-1a2b3c4d                 # S3 objects and today's CSV
```

### Shell on a device

```bash
iotctl tunnel ssh edge-rpi-1a2b3c4d             # opens a secure tunnel and an SSH session as iot-admin
```

The device accepts SSH only from localhost, so the only way in is through an AWS IoT secure tunnel opened by the management station. The session checks the device's host key, pinned at enrollment. `iot-admin` has `sudo`. `edge/aprs_check.sh` holds checks you can run in the session on a device that runs APRS.

In the session, a service's components run as `ggc_user` from Greengrass's work folders, and keep their data under `/var/lib/iot-services/<service>/`. `sudo journalctl -u 'ggl.*'` shows Greengrass and component logs.

### Enrollment tokens

Creating tokens is part of [device setup](DEVICE-SETUP.md#4-create-tokens-management-station). Housekeeping:

```bash
iotctl token list                              # every token and its status
iotctl token revoke <id>                       # an unused token you no longer need
iotctl token purge                             # mark tokens past their expiry date as expired
```

### Change a device's rings

A device's rings decide which services it runs. Enrollment sets them; afterwards change them here. Only membership changes: the device keeps its certificate and host key.

```bash
iotctl rings show edge-rpi-1a2b3c4d                            # its Base ring and its service ring
iotctl rings add  edge-rpi-1a2b3c4d APRS-Prod --approve-production   # ◀ type edge-rpi-1a2b3c4d:add:APRS-Prod; leaves APRS-Canary
iotctl rings add  edge-rpi-1a2b3c4d Base-Prod --approve-production   # leaves Base-Canary
iotctl rings add  edge-rpi-1a2b3c4d ADSB-Canary --switch-service     # ◀ type edge-rpi-1a2b3c4d:switch:ADSB-Canary
```

- **Rules:** every device is in exactly one Base ring and exactly one service ring, because a device runs one service. Adding a ring always replaces the ring of the same kind: the new ring is added first, then the old one is left, so the device is never without a Base ring or a service. Any production ring needs `--approve-production`.
- **Switching service** (for example APRS → ADSB) needs `--switch-service`: Greengrass removes the old service's components and installs the new one's. The old service's data stays in S3; its local folder under `/var/lib/iot-services/` is left on the device.
- **There is no remove.** The Base ring carries the secure tunnel and host updates, and a device without a service has no purpose. Retire the device instead.
- **Only enrolled devices** (`iotctl enroll verify` passed) can be changed, and a device in a group that is not a fleet ring, or in no service ring or two, is refused until that is sorted out by hand.
- **When it takes effect:** Greengrass applies the new set of deployments on the device's next deployment check. Check with `iotctl status <thing>`.
- **Record:** each change is appended to `/var/lib/iot-fleet/enrollments/<thing>/rings.tsv` (time, action, ring, ring left, who) as well as the audit log.

### Host updates

Edge devices never start an update and never fetch a package. They have no package sources, Ubuntu's update timers are masked, and their only network peer is the management station, which passes traffic only to authorized AWS endpoints. Every change to a running device is pushed through AWS: service components in the service's Greengrass deployment, and the host itself in the Base deployment's root component, `com.ne2z.platform.HostUpdate`, which carries:

| Change | How |
|---|---|
| **Packages**: OS, libraries, programs; added, upgraded or removed | a **change set** built on the workstation: `workstation/hostupdate.sh build --snapshot 20261208T000000Z [--add PKG]... [--remove PKG]...` writes `changes-aarch64.zip` and `changes-x86_64.zip` into the component: the `.deb` files to add or upgrade, and the names of the packages to remove. Bump the component version, publish a Base release |
| **The host baseline**: netplan, udev/modprobe, firewall, sshd, the first-boot, jobs and rotation agents, the list of packages the baseline requires and purges | edit `edge/host-prep.sh` (bump `HOST_PREP_VERSION`), copy it into the component (`cp edge/host-prep.sh mgt-station/services/base/components/com.ne2z.platform.HostUpdate/`), bump the component version, publish a Base release. A package the baseline newly requires must also be added by a change set |
| **Greengrass nucleus lite** | pin the new `.deb` on the workstation (`workstation/image.sh pin-greengrass`), run `workstation/image.sh hostupdate-artifact`, bump the component version, publish a Base release. Nucleus lite cannot replace itself during a deployment, so the package is staged and installed at the next reboot |

#### Package change sets

A device's **package state** is the sorted list of its installed packages and versions (leaving out nucleus lite), identified by its SHA-256. `iotctl device check` reports it as `packages_sha256`. The workstation keeps every state devices can be in, under the component's `states/` folder:
- each image build records its state: `workstation/image/build-image.sh` writes `build/image/<image>.dpkg-status`, and you record it with `workstation/hostupdate.sh states add <arm64|amd64> <file>`;
- each change set records the state it produces.

`hostupdate.sh plan` and `build` take each recorded state of each architecture and, in a private apt setup on the workstation, upgrade every package to the [Ubuntu snapshot](https://snapshot.ubuntu.com/) you name, install the `--add` packages and remove the `--remove` ones. apt checks Ubuntu's signatures and every package's hash. Then:
- **Removals are explicit.** If apt would remove anything you did not list (a package that depends on a removed one, say), it refuses and names it.
- **One result.** Every recorded state of an architecture must end up identical; if two would differ, use `--from <sha>` for one of them or retire the older one (`states retire`).
- **The baseline holds.** The result must contain every package `host-prep.sh` requires and none it purges.

`plan` prints what would change and writes nothing. `build` downloads the `.deb` files and writes, per architecture, `changes.lock` (the states it applies to, the resulting state, the removals and each `.deb`'s SHA-256), `to.list` (the resulting package list) and the `.deb` files. Commit the component, including `states/`.

```bash
workstation/hostupdate.sh plan  --snapshot 20261215T000000Z                       # security updates only
workstation/hostupdate.sh build --snapshot 20261215T000000Z --add jq --remove telnet
# bump ComponentVersion and the artifact URIs in .../com.ne2z.platform.HostUpdate/recipe.yaml, commit, update the station
iotctl release prepare base b-2026-12 --component com.ne2z.platform.HostUpdate=1.0.1
iotctl release publish-release base b-2026-12
iotctl release deploy Base-Canary b-2026-12          # ◀ type Base-Canary:b-2026-12
iotctl device check  edge-rpi-1a2b3c4d               # packages_sha256 = host_update_packages_to; reboot_required?
iotctl device reboot edge-rpi-1a2b3c4d               # only if check reports reboot_required=yes
iotctl release verify-canary base b-2026-12 edge-rpi-1a2b3c4d
iotctl release deploy Base-Prod b-2026-12            # ◀ type Base-Prod:b-2026-12
```

**On the device**, HostUpdate:
1. checks the change set: only the files `changes.lock` lists, each with its SHA-256;
2. reads the device's package state. If it is already the resulting state there is nothing to do. If it is not one of the states the change set was built from (for example, a package was installed by hand in a shell session), it fails and changes nothing;
3. asks apt to simulate installing the needed `.deb` files and removing the listed packages, from the local files only. If the simulated result is not exactly the change set's state, it fails and changes nothing;
4. applies it, and checks the result;
5. runs `host-prep.sh apply` (which installs nothing itself), then stages a new nucleus lite package if its version differs.

It records the outcome in `/var/lib/iot-fleet-device/host-update.state`, which `iotctl device check` reports. A failure fails the Greengrass deployment. It never reboots: when the kernel, a library or nucleus lite needs one, `check` shows `reboot_required=yes`, and you reboot with `iotctl device reboot` when it suits you. Old kernels stay installed until a change set removes them (`--remove linux-image-<version>`).

**The Base production gate.** For a Base release, `verify-canary` also runs a `check` job on the canary. It requires the release applied with `result=ok`, the live package state equal to the change set's resulting state (and, for the current component version, to the station's own `changes-<arch>.zip`), no baseline drift, no pending reboot, the station's `host-prep.sh`, and no rolled-back nucleus lite. `deploy Base-Prod` then needs a verified canary for every architecture × service present in `Base-Prod`: a Pi running APRS and a NUC running ADSB in production need an APRS Pi canary and an ADSB NUC canary.

**Nucleus lite upgrade at boot.** `iot-staged-upgrade.service` runs after Greengrass starts. It installs the staged package, and if Greengrass does not reconnect within 5 minutes it reinstalls the previous one. `check` reports `nucleus_result` (`ok <version>` or `rolled-back <version>`). A rolled-back version is not staged again on that device. A new nucleus lite version that needs new libraries needs them added by a change set first.

#### Host update recovery

Greengrass rollbacks never revert packages or baseline changes.

1. **A package broke a component:** build a change set that pins the previous version, at a snapshot that still has it: `workstation/hostupdate.sh build --snapshot <earlier time> --add <pkg>=<good version>`. Deploy it to the canary and verify before production. Hold production until then (`iotctl release cancel Base-Prod`).
2. **A baseline change broke the device:** revert `edge/host-prep.sh`, bump `HOST_PREP_VERSION` and the component version, and deploy that Base release to the canary.
3. **A device's package state is not covered** (`check` shows a `packages_sha256` no recorded state has, after hand changes in a shell): record its state, or reflash it. To record it, copy `/var/lib/dpkg/status` from a tunnel session, `states add` it on the workstation, and build a change set that covers it.
4. **The device does not come back, or the tunnel no longer connects:** the device has no console login with a password, by design.
   - Reflash it from the image and give it a new token.
   - Retire the old identity first: `iotctl retire <thing> --apply --confirm <thing> --skip-drain`.
5. **Stop the rollout:** `iotctl release cancel Base-Canary` (or `Base-Prod`). Production deployments are refused until a canary of each architecture × service has verified the release.

### Device actions

One-off actions go to the device as AWS IoT Jobs. The device's `iot-jobs-agent` (client ID `<thing>#jobs`, the device's own certificate) accepts only jobs whose ID starts with `iotfleet-` and whose action is on its fixed list. It never runs arbitrary commands. Only the management station can create jobs.

```bash
iotctl device check   edge-rpi-1a2b3c4d             # read-only: drift, host update, reboot_required, nucleus, OS, arch
iotctl device reboot  edge-rpi-1a2b3c4d             # ◀ type edge-rpi-1a2b3c4d:reboot; waits for the next boot
iotctl device reboot  --ring APRS-Canary            # ◀ type APRS-Canary:reboot; 10 per minute, stops at 20% failures
iotctl device restart-greengrass edge-rpi-1a2b3c4d
iotctl device jobs    edge-rpi-1a2b3c4d             # its fleet jobs and their status
iotctl device job     <job-id>
iotctl device cancel  <job-id>                      # ◀ type <job-id>:cancel
```

A device that is offline runs the job when it reconnects; `--wait SECONDS` only limits how long the command watches. A reboot completes when the device reports from a new boot. Rebooting a production ring needs `--approve-production`. Each job is recorded in `/var/lib/iot-fleet/jobs/jobs.tsv` as well as the audit log.

### Certificates

Each device's certificate proves its identity to AWS. Rotation replaces it with a new one, made from a new private key that the device generates itself:

```bash
iotctl rotate inventory                        # every device certificate and its expiry
iotctl rotate start    edge-rpi-1a2b3c4d        # job: device makes a new key; AWS issues a certificate; job: device switches
iotctl rotate verify   edge-rpi-1a2b3c4d        # the device reconnected with the new certificate
iotctl rotate finalize edge-rpi-1a2b3c4d        # old certificate → INACTIVE; the device destroys the old key
iotctl rotate verify   edge-rpi-1a2b3c4d
```

Rotation runs over AWS IoT Jobs: the device returns a CSR (the key never leaves it), and the certificate goes back in a second job. If the device is offline, run `start` again later: it resumes the same jobs. If Greengrass doesn't reconnect with the new certificate, the device restores the previous pair itself. If anything looks wrong after `start`, run `iotctl rotate rollback <thing>` **before** `finalize`: it reactivates the previous certificate, deactivates the new one and puts the previous key pair back on the device. After `finalize` the previous key no longer exists on the device. `iotctl rotate inventory --days N` flags certificates expiring within N days (default 60).

#### Certificate compromise

1. Run `iotctl rotate revoke <thing> <cert-id>`. This is immediate and irreversible, and the device also loses its tunnel path. If the management station is down, a member of `IoTFleetBreakGlass` can revoke the certificate in the AWS console instead ([break-glass](FIRST-TIME-SETUP.md#break-glass-when-the-management-station-is-down)).
2. Either retire the device (`iotctl retire <thing> --apply --confirm <thing> --skip-drain`), or reflash it and enroll it again with a new token.
3. Review CloudTrail and the S3 access history for `<prefix>/thing=<thing>/` under each service's data prefix.

### Retire a device

`iotctl retire <thing>` is read-only by default. It previews:
- the certificates, and refuses if any certificate is shared with another thing
- the ring groups and the core device record
- any open tunnels and the pinned host key
- the S3 prefix

`iotctl retire <thing> --apply --confirm <thing>` takes these steps, and re-running it finishes any partial state:
1. revokes the identity
2. removes associations and records
3. closes tunnels
4. unpins the host key
5. closes the enrollment record and revokes its token if one is still open

S3 data is kept, with Glacier Instant Retrieval after 90 days and no expiration.

**Returned hardware:** reflash the Pi's card or the NUC's disk before reuse. For disposal, physically destroy it. Flash storage cannot be reliably wiped file by file.

---

## The management station

### Administrators

```bash
sudo usermod -aG iot-management alice          # add: alice logs out and back in, then can run iotctl
sudo gpasswd -d alice iot-management           # remove: takes effect immediately
```

A new administrator also needs their own workstation, if they build images or run AWS changes: [ADD-WORKSTATION.md](ADD-WORKSTATION.md). Removing someone is one step. Nothing on the devices changes, because people never hold device keys, and `iotctl` uses the station's own AWS role, not theirs.

**AWS console access** is separate, and managed in IAM Identity Center by group membership: `IoTFleetOperators` (read-only) and `IoTFleetBreakGlass` (emergency stop only). Members of `IoTFleetAdmins` hold `AdministratorAccess` on the fleet account, and every session sends an alert ([FIRST-TIME-SETUP.md, Part 5](FIRST-TIME-SETUP.md#part-5-track-administrator-access)). Even then, the fleet's service control policy keeps deployments, device certificates and tunnels to the management station. Every group-membership change sends an alert email.

### Audit

```bash
iotctl audit 50                                # last 50 entries
```

Every `iotctl` command is written to `/var/log/iot-fleet/audit.log` and to syslog (tag `iotctl`) with the person's account name. Tunnels, deployments and approvals are also tagged with it in AWS.

### Update the management station's code

The management station runs a read-only copy of this repository from `/opt/iot-fleet`. To update it, pull the new code into the management station's clone and re-run the installer:

```bash
cd ~/aprs-fleet && git pull
sudo mgt-station/install.sh --env station.env
```

Re-running `install.sh` is safe: it copies the code, re-renders the configuration from `station.env`, and keeps the CAs, keys, tokens, endpoints and state. Test changes on the workstation first ([TESTING.md](TESTING.md)).

If the update changes `edge/host-prep.sh`, roll it out as a Base release ([Host updates](#host-updates)) and build new images from the same commit: the workstation's `workstation/image.sh bundle` refuses a clone whose `host-prep.sh` differs from the station's ([DEVICE-SETUP.md](DEVICE-SETUP.md#1-pin-the-inputs-and-create-the-bundles-workstation)).

The clone's `station.env` is the master copy. `install.sh` copies it over `/etc/iot-fleet/station.env` on every run, so edit the clone's copy, never the one in `/etc`.

### Management station key or CA change

Every device's `iot-admin` accepts exactly one key: the management station's.

To replace the management station SSH key:
1. Add the new public key as a second line through a baseline change, and roll it out as a Base release ([Host updates](#host-updates)), canary first.
2. Switch the management station to the new key, then re-run `mgt-station/install.sh` so it republishes the public key in `/etc/iot-fleet/public/`.
3. Remove the old line with another baseline change.

The baseline check accepts exactly one localhost-only key, so this is the one change that needs a deliberate two-step baseline edit. Build new images afterwards, on the workstation, so new devices get the new key ([DEVICE-SETUP.md](DEVICE-SETUP.md#build-the-image)).

The station CA matters only for enrollment, so rebuild the image to change it: re-run `mgt-station/install.sh` to republish the CA in `/etc/iot-fleet/public/`, then build the image on the workstation ([DEVICE-SETUP.md](DEVICE-SETUP.md#build-the-image)). Enrolled devices are unaffected.

### Certificates on the management station

The management station has two CAs of its own and two certificates they sign. The CA keys are kept in `/etc/iot-fleet/private`, readable only by root: not even the `iot-fleet` service account can read them.

| Certificate | Lifetime | Used for | Renewal |
|---|---|---|---|
| Station CA (`/etc/iot-fleet/station-ca.pem`) | 10 years | signs the enrollment broker's certificate; built into images | rebuild the image ([above](#management-station-key-or-ca-change)) |
| Enrollment broker server certificate (`/etc/iot-fleet/mqtt/server.crt`) | 825 days | Devices check it when they enroll | **automatic** |
| Roles Anywhere CA (`/etc/iot-fleet/rolesanywhere-ca.pem`) | 10 years | AWS trusts it, as the trust anchor, to vouch for the management station | not needed within its lifetime |
| Roles Anywhere client certificate (`/var/lib/iot-fleet/rolesanywhere/current/`, `CRED_MODE=rolesanywhere` only) | 365 days | the management station's AWS sign-in | **automatic** |

**How automatic renewal works.** A systemd timer, `iot-fleet-renew-certs.timer`, runs `mgt-station/renew-certs.sh renew` as root once a day. It renews a certificate when fewer than 30 days remain, and does nothing otherwise. Renewal happens entirely on the management station: AWS and the devices trust the CAs, not the individual certificates, so nothing changes in AWS and no administrator credentials are needed.

- **Roles Anywhere client certificate:** a new private key and certificate are made, then tried against AWS first (`aws sts get-caller-identity` as `iot-fleet`). Only if AWS accepts them does the management station switch to them, in one step. The previous pair is kept. If AWS refuses the new pair or can't be reached, the current pair stays in use and the timer tries again the next day.
- **Enrollment broker certificate:** reissued, then mosquitto is restarted. It is also reissued straight away when the management station's address (`STATION_HOST`, `STATION_EDGE_IP`) changes.
- **Every renewal and failure** is written to the audit log (`/var/log/iot-fleet/audit.log`) and to syslog (tag `iot-fleet-renew-certs`).

**Commands:**

```bash
iotctl station certs                           # each certificate, its expiry and its state
iotctl station renew-certs                     # renew now whatever is due (what the timer does)
iotctl station renew-certs --force             # renew both now, due or not
systemctl list-timers iot-fleet-renew-certs.timer   # when the timer last ran and runs next
journalctl -u iot-fleet-renew-certs.service    # the timer's output
```

**If renewal stops working,** every `iotctl` command (except `iotctl station …` and `iotctl help`) prints a warning once a certificate has fewer than 21 days left: the timer has then failed for 9 days in a row. Run `iotctl station certs` to see which certificate, and `journalctl -u iot-fleet-renew-certs.service` to see why. A Roles Anywhere renewal that AWS keeps refusing usually means the trust anchor in AWS no longer matches `/etc/iot-fleet/rolesanywhere-ca.pem`.

**If a certificate has already expired,** run `iotctl station renew-certs`. An expired Roles Anywhere certificate can still be renewed: the new pair is signed locally by the station's own CA, so no working AWS credentials are needed. AWS must be reachable, though, because the new pair is tested against it before the station switches to it.

**Replacing the Roles Anywhere CA** (not needed within its 10 years) changes what AWS trusts, so it needs Step 3.9 again from the workstation ([FIRST-TIME-SETUP.md, Step 4.5](FIRST-TIME-SETUP.md#step-45-roles-anywhere-handoff-on-premises-vm-only)), with an `AdministratorAccess` session ([Administrator access for later changes](FIRST-TIME-SETUP.md#administrator-access-for-later-changes)). There is no automated procedure for it.

### Backup and recovery

`/var/lib/iot-fleet` and `/etc/iot-fleet` hold the management station's secrets and state: the SSH key every device trusts, the enrollment records and the Roles Anywhere client key in `/var/lib/iot-fleet`, and the two CA keys in `/etc/iot-fleet/private`. Back up both directories, encrypted, including `/etc/iot-fleet/private`, which only root can read. If the CA keys are lost, `install.sh` refuses to create new ones, because new CAs would match neither the images in use nor the trust anchor in AWS.

If the management station host is lost:
1. Restore `/var/lib/iot-fleet` and `/etc/iot-fleet` from backup onto a new management station.
2. Run `mgt-station/install.sh` again. It also republishes `/etc/iot-fleet/public/`, so existing images keep working with the restored station.

Without a backup, enrolled devices keep running and still accept Greengrass deployments, but nobody can open a shell on them, because the only SSH key they accept is gone. Getting that access back means building new images and re-enrolling every device.

> **To be written:** a tested backup procedure (what to copy, how often, how to encrypt it) and a restore drill.

## Troubleshooting

| Symptom | Check |
|---|---|
| `iotctl: … is not a member of iot-management` | `id` shows your groups. Log out and in after being added |
| `Host key verification failed` | The device was re-imaged. Do not edit `known_hosts`; retire and re-enroll the device |
| Receiver/Uploader `Install` fails ("not installed") | Baseline drift: `iotctl device check <thing>`; deploy a Base release with the current baseline |
| HostUpdate deployment FAILED | `iotctl device check <thing>` shows `host_update_detail`; see [Host update recovery](#host-update-recovery) |
| A job stays QUEUED | The device is offline or `iot-jobs-agent` is not running: `iotctl health <thing>`, then `systemctl status iot-jobs-agent` in a tunnel session |
| `iotctl: refusing to run with stored AWS keys` | Remove the key files from `/var/lib/iot-fleet/.aws`. The management station uses its instance profile or Roles Anywhere |
| `WARNING: the … certificate expires in N days and automatic renewal has not happened` | The renewal timer has been failing. See [Certificates on the management station](#certificates-on-the-management-station) |
| AWS calls fail on an on-premises management station that worked before | Run `iotctl station certs`. If the Roles Anywhere client certificate has expired, run `iotctl station renew-certs` |
