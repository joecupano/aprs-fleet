# Device management

This document covers looking after the fleet once it is running: the edge devices, Raspberry devices and NUCs alike (shell access, OS patches, certificates, retirement), and the management station itself (administrators, audit, updates, keys, certificates and recovery). Software releases to the devices are in [APP-MANAGEMENT.md](APP-MANAGEMENT.md).

Every command runs as `iotctl …` from your own account on the management station. You must be in the `iot-management` group. Each command is written to the audit log with your account name.

## Command overview

| Workflow | Commands | Approval / rollback points |
|---|---|---|
| **Enrollment tokens** | `iotctl token create [--expires-days N] [--note …]`, `token list`, `token revoke <id>`, `token purge` | The secret is printed once; the management station stores only hashes. Revoking deletes the broker login |
| **Status** | `iotctl status <thing>`, `iotctl health <thing>`, `iotctl data <thing>` | Read-only |
| **Shell on a device** | `iotctl tunnel ssh <thing> [--minutes N]`, `tunnel list [<thing>]`, `tunnel close <tunnel-id>` | Opens a session as `iot-admin`, the device's only account, checking the pinned host key. The management station key is used on your behalf, with no forwarding and no escape character. The tunnel closes on exit |
| **Change a device's rings** | `iotctl rings show <thing>`, `rings add <thing> <ring> [--approve-production]`, `rings remove <thing> <service ring>` | `add` and `remove` ask you to type `<thing>:add:<ring>` or `<thing>:remove:<ring>`. Moving between canary and production adds the new ring before leaving the old one. A Base ring can be moved but never removed. Recorded in `enrollments/<thing>/rings.tsv` |
| **Patch the OS and baseline** | `iotctl patch detect\|scan\|apply\|reboot\|verify <thing> …` | Each command runs over one secure tunnel. `scan` changes nothing. A plan pins the OS target, the `host-prep.sh` SHA-256 and exact package versions. `apply` asks you to type `<thing>:<plan>`. A device in any production ring requires the same plan verified on a `Base-Canary` device and on a canary of each service it runs. Reboots are explicit |
| **Rotate a certificate** | `iotctl rotate start <thing>` → `rotate verify` → `rotate finalize` → `rotate verify` | The device makes the new key. If Greengrass doesn't reconnect, the device restores the previous pair itself. The old certificate stays ACTIVE until `finalize`, then INACTIVE (reversible); `rotate rollback` undoes. Use `rotate inventory` for expiry |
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
iotctl rings show   edge-rpi-1a2b3c4d                          # its Base ring and service rings
iotctl rings add    edge-rpi-1a2b3c4d APRS-Canary              # ◀ type edge-rpi-1a2b3c4d:add:APRS-Canary
iotctl rings add    edge-rpi-1a2b3c4d APRS-Prod --approve-production   # moves it out of APRS-Canary
iotctl rings add    edge-rpi-1a2b3c4d Base-Prod --approve-production   # moves it out of Base-Canary
iotctl rings remove edge-rpi-1a2b3c4d APRS-Prod                # ◀ type edge-rpi-1a2b3c4d:remove:APRS-Prod
```

- **Rules:** exactly one Base ring and at most one ring per service. Adding a ring of a service the device already runs moves it: the new ring is added first, then the old one is left, so the device is never without its Base ring. Any production ring needs `--approve-production`.
- **Base rings** can be moved between canary and production but not removed: the Base ring carries the secure tunnel, the only way to manage the device. Retire the device instead.
- **Only enrolled devices** (`iotctl enroll verify` passed) can be changed, and a device in a group that is not a fleet ring is refused until that is sorted out by hand.
- **When it takes effect:** Greengrass applies the new set of deployments on the device's next deployment check. Removing a service ring removes that service's components. Check with `iotctl status <thing>`.
- **Record:** each change is appended to `/var/lib/iot-fleet/enrollments/<thing>/rings.tsv` (time, action, ring, ring left, who) as well as the audit log.

### Patch the OS and baseline

Greengrass deployments don't touch the operating system. OS packages and the host baseline (`edge/host-prep.sh`) reach enrolled devices only through `iotctl patch`:

| Change | Path |
|---|---|
| OS packages, the baseline libraries components rely on (never a component's own programs: those ship in the component), purged packages, netplan, udev/modprobe, firewall, sshd, first-boot agent, rotation and WiFi-scan helpers | edit `edge/host-prep.sh` (bump `HOST_PREP_VERSION`) → `iotctl patch scan` on a canary → `apply` → `verify` → production |
| Greengrass nucleus lite | not patched: it comes from the `.deb` pinned in the image by `workstation/image.sh pin-greengrass` on the workstation (`workstation/image/greengrass/artifacts.lock`). **Upgrading nucleus lite on enrolled devices is not automated yet**: the patch workflow carries `host-prep.sh` and exact apt versions, not the `.deb`. Until it does, reflash with a new image and re-enroll |

The patch workflow, one device at a time:

```bash
iotctl patch detect edge-rpi-1a2b3c4d           # which OS and baseline it runs
iotctl patch scan   edge-rpi-1a2b3c4d           # what would change (changes nothing)
iotctl patch apply  edge-rpi-1a2b3c4d <plan>    # ◀ APPROVAL POINT: type <thing>:<plan>
iotctl patch reboot edge-rpi-1a2b3c4d           # only when you decide
iotctl patch verify edge-rpi-1a2b3c4d <plan>
```

Patch a canary device first. A device in any production ring is refused until the same plan has a `verified` entry from:
- a device in `Base-Canary`, and
- for each service the production device runs, a device in that service's canary ring (for a device in `Base-Prod` and `APRS-Prod`: an `APRS-Canary` device).

One canary device in `Base-Canary` and `APRS-Canary` covers both. `verify` also requires a fresh upload for each of the device's services that stores data (APRS: `aprs/`).

Devices download packages only through the management station's apt cache (`apt-cacher-ng`, port 3142, Ubuntu archives only); `scan --refresh` and `apply` refresh the package lists through it.

Plans are per OS target, so patch a canary of each architecture you run. The supported targets are `FLEET_OS_TARGETS` (`PATCH_TARGETS` overrides them for patching): `ubuntu:24.04:aarch64` (Pi) and `ubuntu:24.04:x86_64` (NUC). `detect` refuses a device whose reported architecture differs from the `arch` it was enrolled with.

#### Patch recovery

Each plan is recorded in `/var/lib/iot-fleet/patches/<plan>/` with:
- `plan.env`
- `packages.txt` (exact `name=version` pins)
- `host-prep.sh` (the baseline applied)
- `drift-<thing>.txt`
- `apply-<thing>.log`
- `log.tsv` (each scan, apply and verify, with the time, the device, its Base ring and all its rings; who ran it is in the audit log)

Greengrass deployments never revert package or baseline changes.

1. **The device is reachable but a package broke a component:**
   - Open a session with `iotctl tunnel ssh <thing>` and check `/var/log/apt/history.log`.
   - Downgrade the package with `sudo apt-get install <pkg>=<old-version>`, then `sudo systemctl restart greengrass-lite.target`.
   - Run `iotctl patch verify` or `iotctl release verify-canary` again.
2. **A baseline change broke the device:** apply a plan built from the reverted `edge/host-prep.sh`. The previous baseline is kept in the earlier plan directory.
3. **The device does not come back, or the tunnel no longer connects:** the device has no console login with a password, by design.
   - Reflash it from the image and give it a new token.
   - Retire the old identity first: `iotctl retire <thing> --apply --confirm <thing> --skip-drain`.
4. **Stop the rollout:** production applies are refused until canaries covering the device's rings have `verified` entries for that same plan.

### Certificates

Each device's certificate proves its identity to AWS. Rotation replaces it with a new one, made from a new private key that the device generates itself:

```bash
iotctl rotate inventory                        # every device certificate and its expiry
iotctl rotate start    edge-rpi-1a2b3c4d        # device makes a new key; AWS issues a new certificate
iotctl rotate verify   edge-rpi-1a2b3c4d        # the device reconnected with the new certificate
iotctl rotate finalize edge-rpi-1a2b3c4d        # old certificate → INACTIVE; the device destroys the old key
iotctl rotate verify   edge-rpi-1a2b3c4d
```

If Greengrass doesn't reconnect with the new certificate, the device restores the previous pair itself. If anything looks wrong after `start`, run `iotctl rotate rollback <thing>` **before** `finalize`: it reactivates the previous certificate, deactivates the new one and puts the previous key pair back on the device. After `finalize` the previous key no longer exists on the device. `iotctl rotate inventory --days N` flags certificates expiring within N days (default 60).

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

Removing someone is one step. Nothing on the devices changes, because people never hold device keys, and `iotctl` uses the station's own AWS role, not theirs.

**AWS console access** is separate, and managed in IAM Identity Center by group membership: `IoTFleetOperators` (read-only) and `IoTFleetBreakGlass` (emergency stop only). Nobody keeps `AdministratorAccess` on the fleet account after the setup: members of `IoTFleetAdmins` request it through TEAM, and a member of `IoTFleetApprovers` approves ([FIRST-TIME-SETUP.md, Part 4](FIRST-TIME-SETUP.md#part-4-lock-down-administrator-access)). Even then, the fleet's service control policy keeps deployments, device certificates and tunnels to the management station. Every group-membership change sends an alert email.

### Audit

```bash
iotctl audit 50                                # last 50 entries
```

Every `iotctl` command is written to `/var/log/iot-fleet/audit.log` and to syslog (tag `iotctl`) with the person's account name. Tunnels, deployments and approvals are also tagged with it in AWS.

### Update the management station's code

The management station runs a read-only copy of this repository from `/opt/iot-fleet`. To update it, pull the new code into the management station's checkout and re-run the installer:

```bash
cd ~/aprs-fleet && git pull
sudo mgt-station/install.sh --env station.env
```

Re-running `install.sh` is safe: it copies the code, re-renders the configuration from `station.env`, and keeps the CAs, keys, tokens, endpoints and state. Test changes on the workstation first ([TESTING.md](TESTING.md)).

If the update changes `edge/host-prep.sh`, build new images from the same commit: the workstation's `workstation/image.sh bundle` refuses a checkout whose `host-prep.sh` differs from the station's ([DEVICE-SETUP.md](DEVICE-SETUP.md#1-pin-the-inputs-and-create-the-bundles-workstation)).

The checkout's `station.env` is the master copy. `install.sh` copies it over `/etc/iot-fleet/station.env` on every run, so edit the checkout's copy, never the one in `/etc`.

### Management station key or CA change

Every device's `iot-admin` accepts exactly one key: the management station's.

To replace the management station SSH key:
1. Add the new public key as a second line through a baseline change, and roll it out with `iotctl patch`, canary first.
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

**Replacing the Roles Anywhere CA** (not needed within its 10 years) changes what AWS trusts, so it needs step 8 again from the workstation ([FIRST-TIME-SETUP.md, S6](FIRST-TIME-SETUP.md#s6-roles-anywhere-handoff-workstation-then-management-station-rolesanywhere-only)), with administrator access requested through TEAM ([When you need administrator access again](FIRST-TIME-SETUP.md#when-you-need-administrator-access-again)). There is no automated procedure for it.

### Backup and recovery

`/var/lib/iot-fleet` and `/etc/iot-fleet` hold the management station's secrets and state: the SSH key every device trusts, the enrollment records and the Roles Anywhere client key in `/var/lib/iot-fleet`, and the two CA keys in `/etc/iot-fleet/private`. Back up both directories, encrypted, including `/etc/iot-fleet/private`, which only root can read. If the CA keys are lost, `install.sh` refuses to create new ones, because new CAs would match neither the images in use nor the trust anchor in AWS.

If the management station host is lost:
1. Restore `/var/lib/iot-fleet` and `/etc/iot-fleet` from backup onto a new management station.
2. Run `mgt-station/install.sh` again. It also republishes `/etc/iot-fleet/public/`, so existing images keep working with the restored station.

Without a backup, enrolled devices keep running and still accept Greengrass deployments, but nobody can open a shell on them or patch them, because the only SSH key they accept is gone. Getting that access back means building new images and re-enrolling every device.

> **To be written:** a tested backup procedure (what to copy, how often, how to encrypt it) and a restore drill.

## Troubleshooting

| Symptom | Check |
|---|---|
| `iotctl: … is not a member of iot-management` | `id` shows your groups. Log out and in after being added |
| `Host key verification failed` | The device was re-imaged. Do not edit `known_hosts`; retire and re-enroll the device |
| Receiver/Uploader `Install` fails ("not installed") | Baseline drift: `iotctl patch scan <thing>`, then `apply` a plan |
| `patch verification failed` | See [Patch recovery](#patch-recovery) |
| `iotctl: refusing to run with stored AWS keys` | Remove the key files from `/var/lib/iot-fleet/.aws`. The management station uses its instance profile or Roles Anywhere |
| `WARNING: the … certificate expires in N days and automatic renewal has not happened` | The renewal timer has been failing. See [Certificates on the management station](#certificates-on-the-management-station) |
| AWS calls fail on an on-premises management station that worked before | Run `iotctl station certs`. If the Roles Anywhere client certificate has expired, run `iotctl station renew-certs` |
