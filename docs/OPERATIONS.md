# APRS Fleet operations

The README covers setup, enrollment, releases and the day-to-day commands. This document covers:
- the trust model in detail
- building the SD-card image
- recovery procedures
- the live acceptance sequence for an AWS sandbox with two Raspberry Pis
- the behavior that still needs live validation

All administration happens on the management station as `iotctl …` from a personal account in the `iot-management` group.

## Trust model

| Identity | Where | Holds | Used for |
|---|---|---|---|
| Person (for example `alice`) | management station, own account | nothing secret | `iotctl` through `sudo -u iot-manager`; every command is logged with the name |
| `iot-manager` (management station service account) | `/var/lib/iot-fleet` (0700) | management station CA key, device SSH key, broker login, Roles Anywhere key (if used), enrollment state | all AWS calls (short-lived role credentials) and all device sessions |
| `APRSFleetStationRole` | AWS IAM | — | least-privilege fleet operations (`build/policies/station.json`) |
| Device certificate | Pi `/etc/greengrass/device.key` | private key generated on the Pi | AWS IoT Core, Greengrass, the device role (own S3 prefix) |
| `iot-manager` (Pi) | Pi | the management station's public key only | SSH from localhost (secure tunnel), `sudo` |
| Enrollment token | SD card boot partition, then Pi private state | one-time secret; the management station keeps only hashes | the first MQTT/TLS login to the management station |

**What the Pi trusts:**
- the management station CA, from the image, for enrollment
- Amazon Root CA 1, also from the image, for AWS

AWS traffic passes through the management station's TLS pass-through unmodified. The management station can route it and log the hostnames, but it cannot read or impersonate it.

**What the Pi may reach:** only the management station. Inbound traffic is dropped; outbound traffic goes to the management station on TCP 443/8443/8883/8884 and UDP 53/123. The one exception is the very first boot of an image that names the management station by DNS name instead of IP: DNS to the DHCP-provided resolvers is allowed just long enough to learn the management station address, then closed. To avoid even that, use an IP address in `STATION_HOST`.

## Building the SD-card image

Both paths apply the same bundle, so devices from either path converge to the same baseline:

```bash
iotctl image pin-greengrass <version> <deb-url> <sha256>
iotctl image bundle > aprs-image-bundle.tar
```

The bundle contains no secrets.

### Default: apply the bundle on a build Pi

1. Flash Raspberry Pi OS Lite 64-bit (Bookworm), boot a build Pi with network access, and copy `aprs-image-bundle.tar` to it.
2. On the build Pi:
   ```bash
   tar -xf aprs-image-bundle.tar && cd bundle && sha256sum -c SHA256SUMS
   sudo bash host-prep.sh apply --station-conf station.conf --station-ca station-ca.pem \
     --station-key station-key.pub --greengrass greengrass
   ```
   This creates `iot-manager` and locks every other login account, including the one Raspberry Pi Imager created. It also installs the firewall and Greengrass nucleus lite, and enables first-boot enrollment.
3. Remove per-device identity, then shut down and capture the card:
   ```bash
   sudo rm -f /etc/ssh/ssh_host_* && sudo truncate -s0 /etc/machine-id
   ```
4. Record the bundle's sha256. `iotctl patch detect <thing>` later reports which baseline each device runs.

### Optional: reproducible build with pi-gen

```bash
PIGEN_REF=<pi-gen tag or commit> image/build-pi-gen.sh --bundle aprs-image-bundle.tar   # needs git + Docker
```

- **Version:** the pi-gen ref is required and has no default. For 64-bit images, use a release from pi-gen's arm64 line.
- **Accounts:** `iot-manager` is the image's only user. It has no password (`FIRST_USER_PASS` unset, `PUBKEY_ONLY_SSH=1`), and its only key is the management station's.
- **Records:** the build writes `build/image/<image>.manifest` and `/etc/iot-fleet/image-release` with the pi-gen commit, the `host-prep.sh` sha256 and the bundle checksum.
- **Reproducibility:** packages come from the live archives at build time. Point `APT_PROXY` at a snapshot mirror for bit-for-bit reproducibility.

An rpi-image-gen build works the same way: run `host-prep.sh apply --image …` from the bundle in the chroot, then remove the host keys and empty the machine-id, as `image/pi-gen/stage-aprs/00-host-prep/00-run.sh` does. A ready-made layer is not included.

### Per card

After flashing, create the card's token on the management station and write it onto the card on the workstation. See README step 5 for the details and for several cards at once:

```bash
iotctl token create --note "<where this card goes>"     # management station: copy the printed line
workstation/write-token.sh                              # workstation, card in the reader: paste it
```

## How changes reach devices

| Change | Path |
|---|---|
| Component (Receiver, Uploader) or AWS component versions | release manifest → canary → production (`iotctl release`) |
| OS packages, rtl-sdr/direwolf/boto3, udev/modprobe, firewall, sshd, first-boot agent, rotation helper | edit `device/host-prep.sh` (bump `HOST_PREP_VERSION`) → `iotctl patch scan` on a canary → `apply` → `verify` → production |
| Greengrass nucleus lite | not a deployable component: it is installed from the `.deb` pinned by `iotctl image pin-greengrass` (`artifacts.lock`). New images get the new version. **Upgrading nucleus lite on enrolled devices is not automated yet**: the patch workflow carries `host-prep.sh` and exact apt versions, not the `.deb`. Until it does, reflash with a new image and re-enroll |
| Management station key, CA and address | rebuild the image. Running devices: see "Management station key or CA change" |

## Patch recovery

Each plan is recorded in `/var/lib/iot-fleet/patches/<plan>/` with:
- `plan.env`
- `packages.txt` (exact `name=version` pins)
- `host-prep.sh` (the baseline applied)
- `drift-<thing>.txt`
- `apply-<thing>.log`
- `log.tsv` (who did what, and when)

Greengrass deployments never revert package or baseline changes.

1. **The device is reachable but a package broke a component:**
   - Open a session with `iotctl tunnel ssh <thing>` and check `/var/log/apt/history.log`.
   - Downgrade the package with `sudo apt-get install <pkg>=<old-version>`, then `sudo systemctl restart greengrass-lite.target`.
   - Run `iotctl patch verify` or `iotctl release verify-canary` again.
2. **A baseline change broke the device:** apply a plan built from the reverted `device/host-prep.sh`. The previous baseline is kept in the earlier plan directory.
3. **The device does not come back, or the tunnel no longer connects:** the Pi has no console login with a password, by design.
   - Reflash it from the image and give it a new token.
   - Retire the old identity first: `iotctl retire <thing> --apply --confirm <thing> --skip-drain`.
4. **Stop the rollout:** production applies are refused until a canary has a `verified` entry for that same plan.

## Certificate compromise

1. Run `iotctl rotate revoke <thing> <cert-id>`. This is immediate and irreversible, and the device also loses its tunnel path.
2. Either retire the device (`iotctl retire <thing> --apply --confirm <thing> --skip-drain`), or reflash it and enroll it again with a new token.
3. Review CloudTrail and the S3 access history for `aprs/thing=<thing>/`.

## Management station key or CA change

Every Pi's `iot-manager` accepts exactly one key: the management station's.

To replace the management station SSH key:
1. Add the new public key as a second line through a baseline change, and roll it out with `iotctl patch`, canary first.
2. Switch the management station to the new key.
3. Remove the old line with another baseline change.

The baseline check accepts exactly one localhost-only key, so this is the one change that needs a deliberate two-step baseline edit.

The management station CA matters only for enrollment, so rebuild the image to change it. Enrolled devices are unaffected.

If the management station host is lost:
1. Restore `/var/lib/iot-fleet` and `/etc/iot-fleet` from backup onto a new management station.
2. Run `station/install.sh` again.

Back up both directories, encrypted, because they contain the management station's secrets.

## Retirement

`iotctl retire <thing>` is read-only by default. It previews:
- the certificates, and refuses if any certificate is shared with another thing
- the ring groups and the core device record
- any open tunnels and the pinned host key
- the S3 prefix

`--apply` takes these steps, and re-running it finishes any partial state:
1. revokes the identity
2. removes associations and records
3. closes tunnels
4. unpins the host key
5. closes the enrollment record and revokes its token if one is still open

S3 data is kept, with Glacier Instant Retrieval after 90 days and no expiration.

**Returned hardware:** reflash the SD card before reuse. For disposal, physically destroy it. Flash storage cannot be reliably wiped file by file.

## Sandbox acceptance sequence (two Pis)

Run this only when an AWS sandbox account, a sandbox management station and two test Pis are explicitly available for changes.
- Use synthetic callsigns.
- Record results without secrets: no tokens, keys or account IDs. Certificate IDs may be truncated.

**Setup:**
1. AWS bootstrap steps 1–11 in the sandbox account.
2. Install the management station. Add two administrators, `alice` and `bob`.
3. Run `iotctl endpoints`.
4. Build two images: Pi A from the build-Pi path, Pi B from pi-gen.
5. `iotctl release prepare r1`, then `publish-release r1`.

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
