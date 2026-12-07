# Quick start

The steps alone, for readers who already know AWS Organizations, IAM Identity Center and Linux server administration. Each step names the machine it runs on. For explanations, the security model and the details of every script, see [FIRST-TIME-SETUP.md](FIRST-TIME-SETUP.md) (Parts 1–3) and [DEVICE-SETUP.md](DEVICE-SETUP.md) (Part 4).

**Two paths.** The steps depend on where the management station runs:

- **EC2:** `CRED_MODE=ec2`. Run step 8 before you build the management station.
- **On-premises VM:** `CRED_MODE=rolesanywhere`. Step 8 needs the management station's CA certificate, so it runs after the first install (step M5).

## Before you start

- **Workstation:** Ubuntu 24.04 (WSL2 works), a browser, and SSH access to the management station.
- **Management station:** a fresh, dedicated Ubuntu Server 24.04 host with outbound HTTPS to AWS. Edge devices must reach it on TCP 443, 3142, 8443, 8883 and 8884 and UDP 53 and 123. Allow these only from the device networks. It also needs outbound HTTP to the Ubuntu archives (the devices' apt cache).
- **AWS console, before anything else**, in the account that becomes the Organization's management account ([Step 2 prerequisites](FIRST-TIME-SETUP.md#step-2-workstation2_configure_credentialssh-then-workstation2_configure_credentialssh---org)):
  1. Root user: MFA on, no access keys.
  2. An AWS Organization (all features) with two new member accounts: the **fleet account** (for example `aprs-fleet`) and the **TEAM account** (for example `aprs-team`). Root MFA on each.
  3. IAM Identity Center enabled as an **organization instance**, with MFA required at every sign-in.
  4. Groups (exact names), with users added: `IoTFleetAdmins`, `IoTFleetApprovers` (different people from the admins), `IoTFleetOperators`, `IoTFleetBreakGlass`, `IoTFleetOrgAdmins`, `TEAMAdmins`, `TEAMAuditors`.
  5. Permission set `AdministratorAccess` (4-hour sessions), assigned to the **group** `IoTFleetAdmins` on the **fleet account** only.
  6. Permission set `IoTFleetOrgAdministrator` (the AdministratorAccess policy, 1-hour sessions), assigned to `IoTFleetOrgAdmins` on the **management account**. Never assign `AdministratorAccess` there: TEAM couldn't manage it.
  7. The AWS access portal URL and the Identity Center region at hand.

## Part 1: Administrator workstation

```bash
sudo apt install -y git curl unzip openssl python3 openssh-client
git clone <repo-url> aprs-fleet && cd aprs-fleet
tests/run.sh                                   # offline checks; must pass
```

For building Pi images and writing SD cards (Part 4). All image work happens on the workstation; the management station takes no part:

```bash
sudo snap install rpi-imager                   # writes the build Pi's card and each receiver's card
                                               # on WSL2, use Raspberry Pi Imager on Windows instead
# only for the optional pi-gen build:
sudo apt install -y docker.io qemu-user-static binfmt-support
sudo usermod -aG docker $USER                  # then log out and back in
```

You also need an SD-card reader.

## Part 2: AWS resources (workstation)

Run these from the checkout. Never run them on the management station; the scripts refuse to.

```bash
workstation/1_install_aws-cli.sh                         # AWS CLI v2
workstation/2_configure_credentials.sh                   # profile "fleet": fleet account, AdministratorAccess
workstation/2_configure_credentials.sh --org             # profile "fleet-org": management account, IoTFleetOrgAdministrator
                                               # (add --use-device-code to either if there's no local browser)
export AWS_REGION=us-east-1                    # optional; this is the default
workstation/3_create_folder-n-environment.sh             # writes workstation/env.sh; refuses the management account
workstation/setup-org.sh --alert-email <address>       # management account: permission sets, SCP, org trail, alerts
workstation/4_create_s3-buckets-n-policy.sh              # data and artifact buckets
workstation/5_create-token-exchange-role-n-alias.sh      # device role and role alias
workstation/6_create_iot-core-device-policy.sh           # IoTFleetCoreDevicePolicy
workstation/7_create_iot-deployment-groups.sh            # Base-Canary/Prod, APRS-Canary/Prod (one pair per service)
workstation/9_create_access-controls.sh --alert-email <address>   # fleet account: session and root alerts
```

Don't `export AWS_PROFILE=fleet-org`; `workstation/setup-org.sh` passes the profile itself. Confirm the subscription emails that `workstation/setup-org.sh` and step 9 trigger, one per region and account. Neither needs the management station, so run them now and the alerts are working while you build the station. From `workstation/setup-org.sh` on, the service control policy `IoTFleetGuardrails` lets only `IoTFleetStationRole` deploy, issue device certificates or open tunnels in the fleet account.

**EC2 only:**

```bash
workstation/8_create_station-role.sh ec2
```

Then attach the instance profile `IoTFleetStationProfile` to the management station's instance, with IMDSv2 required.

**On-premises VM:** skip step 8 for now. It runs in M5.

When the SSO session expires (`Token has expired`), run `aws sso login --profile fleet` (or `fleet-org`), adding `--use-device-code` if there's no local browser. Steps 3 to 9 and `workstation/setup-org.sh` are safe to re-run.

## Part 3: Management station

### M1. Set up SSH access (workstation)

```bash
ssh-keygen -t ed25519                          # if you don't already have a key
ssh-copy-id <you>@<management-station>
ssh <you>@<management-station>
```

### M2. Get the code (management station)

```bash
git clone <repo-url> aprs-fleet && cd aprs-fleet
```

Don't install compilers or `-dev` packages on the management station, and don't run anything in `workstation/` there. `install.sh` installs AWS CLI v2, and `localproxy` and `aws_signing_helper` from `mgt-station/bin/`.

### M3. Create `station.env` (management station)

```bash
cp mgt-station/station.env.example station.env
```

Edit it and replace every placeholder:

| Setting | Value |
|---|---|
| `AWS_REGION`, `ACCOUNT_ID`, `DATA_BUCKET`, `ART_BUCKET`, `TES_ROLE`, `TES_ALIAS`, `DEVICE_POLICY` | copy these values from `workstation/env.sh` on the workstation (not the whole file) |
| `STATION_HOST` | the address the Pis use to reach the management station; an IP address is best |
| `STATION_EDGE_IP` | the management station's own IP address on the edge device network |
| `EDGE_NETWORKS` | the edge device networks as comma-separated CIDRs; never `0.0.0.0/0` |
| `STATION_ENROLL_PORT` | `8884` |
| `CRED_MODE` | `ec2` or `rolesanywhere` |
| `RA_*` | leave these out for now |
| `SUDO_NOPASSWD` | `0` (the default) or `1` |

### M4. Install (management station)

```bash
sudo mgt-station/install.sh --env station.env
```

- **EC2:** the install is complete. Go to M6.
- **On-premises VM:** the run ends with a warning that AWS access isn't configured yet. That is expected. Go to M5.

### M5. Roles Anywhere handoff (on-premises VM only)

On the **workstation**, in the checkout:

```bash
scp <you>@<management-station>:/etc/iot-fleet/rolesanywhere-ca.pem ca.pem
workstation/8_create_station-role.sh rolesanywhere ca.pem   # prints RA_TRUST_ANCHOR_ARN, RA_PROFILE_ARN, RA_ROLE_ARN
```

On the **management station**, add the three `RA_*` lines to `station.env` and run the installer again:

```bash
sudo mgt-station/install.sh --env station.env      # should finish without the warning
```

### M6. Add administrators and check AWS access (management station)

```bash
sudo usermod -aG iot-management <admin>        # once for each administrator
# that administrator logs out and back in, then runs:
iotctl endpoints                               # first AWS call; confirms the station's credentials work
```

### M7. Replace standing administrator access with TEAM

Once `iotctl endpoints` works ([FIRST-TIME-SETUP.md, Part 4](FIRST-TIME-SETUP.md#part-4-lock-down-administrator-access)):

1. **Deploy TEAM into the TEAM account**, following its [prerequisites](https://aws-samples.github.io/iam-identity-center-team/docs/deployment/prerequisites.html) and [deployment process](https://aws-samples.github.io/iam-identity-center-team/docs/deployment/deployment_process.html). Admin and auditor groups: `TEAMAdmins`, `TEAMAuditors`.
2. **In TEAM** ([admin guide](https://aws-samples.github.io/iam-identity-center-team/docs/guides/admin.html)): an eligibility policy for group `IoTFleetAdmins` → fleet account → `AdministratorAccess`, short max duration, approval required; an approver policy for the fleet account → `IoTFleetApprovers`.
3. **Test it:** request, approve, sign in, see the `iot-fleet-access-elevated-session` alert, end the request.
4. **Identity Center console:** set `AdministratorAccess` to 1-hour sessions, then remove its assignment to `IoTFleetAdmins` on the fleet account.
5. Check: a `DeleteAccountAssignment` alert email arrives, and `iotctl endpoints` still works.

From then on, administrator access to the fleet account comes only through an approved TEAM request. Organization-level changes (`workstation/setup-org.sh`, the SCP, TEAM itself) use `IoTFleetOrgAdministrator`, which TEAM can't grant. Every session alerts.

## Part 4: Build the Pi image (workstation)

Everything here runs on the workstation. The management station builds nothing: `install.sh` already published its public identity (CA certificate, SSH public key, `station.conf`) in `/etc/iot-fleet/public/`, and the bundle step copies it with `scp`. Use a checkout at the same commit the station runs. Full details: [DEVICE-SETUP.md, Build the image](DEVICE-SETUP.md#build-the-image).

### I1. Pin Greengrass (once per Greengrass version)

```bash
workstation/image.sh pin-greengrass <version> <deb-url> <sha256>
git add workstation/image/greengrass/artifacts.lock && git commit -m "Pin Greengrass nucleus lite <version>"
```

### I2. Create the bundle

```bash
workstation/image.sh bundle --station <you>@<management-station>   # writes edge-image-bundle.tar
```

It refuses to run if this checkout's `edge/host-prep.sh` differs from the station's.

### I3. Build the image: build Pi (default)

1. **Workstation:** use Raspberry Pi Imager to write Ubuntu Server 24.04 LTS (64-bit) to the build Pi's card, with a user and SSH turned on. Boot the build Pi with internet access and copy the bundle to it: `scp edge-image-bundle.tar <user>@<build-pi>:`.
2. **Build Pi:** one `sudo` command. `apply` locks your Imager account, so a second `sudo` would fail:
   ```bash
   tar -xf edge-image-bundle.tar && cd bundle && sha256sum -c SHA256SUMS
   sudo sh -c 'bash host-prep.sh apply --platform rpi --station-conf station.conf --station-ca station-ca.pem \
       --station-key station-key.pub --greengrass greengrass \
     && rm -f /etc/ssh/ssh_host_* && truncate -s0 /etc/machine-id && poweroff'
   ```
3. **Workstation:** put the build Pi's card in the reader and copy it to an image file:
   ```bash
   lsblk -o NAME,SIZE,MODEL,MOUNTPOINTS            # identify the card (sdX)
   sudo umount /dev/sdX?* 2>/dev/null || true
   sudo dd if=/dev/sdX of=aprs-base.img bs=4M status=progress conv=fsync
   ```
   On WSL2, read the card on Windows instead, for example with Win32 Disk Imager.

### I3 (alternative). Build the image: pi-gen

```bash
PIGEN_REF=<pi-gen tag or commit> workstation/image/build-pi-gen.sh --bundle edge-image-bundle.tar
```

The image is written to `build/image/pi-gen/deploy/`.

## Done

The management station is ready and you have an image. Next:

1. Write the image to each receiver card, then create and write its enrollment token, boot it and approve it: [DEVICE-SETUP.md, Prepare and enroll each Pi](DEVICE-SETUP.md#prepare-and-enroll-each-pi).
2. Publish and deploy your first release: [APP-MANAGEMENT.md](APP-MANAGEMENT.md#your-first-release).

If a step fails, see [Troubleshooting](FIRST-TIME-SETUP.md#troubleshooting).
