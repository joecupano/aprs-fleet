# Quick start

The steps alone, for readers who already know AWS Organizations, IAM Identity Center and Linux server administration. Each step names the machine it runs on. For explanations, the security model and the details of every script, see [FIRST-TIME-SETUP.md](FIRST-TIME-SETUP.md) (Parts 1–3) and [DEVICE-SETUP.md](DEVICE-SETUP.md) (Part 4).

**Two paths.** The steps depend on where the management station runs:

- **EC2:** `CRED_MODE=ec2`. Run step 8 before you build the management station.
- **On-premises VM:** `CRED_MODE=rolesanywhere`. Step 8 needs the management station's CA certificate, so it runs after the first install (step M5).

## Before you start

- **Workstation:** Ubuntu 24.04 (WSL2 works), a browser, and SSH access to the management station.
- **Management station:** a fresh, dedicated Ubuntu Server 24.04 host with outbound HTTPS to AWS. Edge devices must reach it on TCP 443, 8443, 8883 and 8884 and UDP 53 and 123. Allow these only from the device networks.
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
git clone https://github.com/joecupano/aprs-fleet && cd aprs-fleet
tests/run.sh                                   # offline checks; must pass
```

For building edge images and writing Pi cards, NUC disks and token sticks (Part 4). All image work happens on the workstation; the management station takes no part:

```bash
sudo apt install -y xz-utils qemu-utils qemu-user-static binfmt-support cloud-guest-utils e2fsprogs \
  gpg ubuntu-keyring ubuntu-cloudimage-keyring  # workstation/image/build-image.sh (qemu-user-static: arm64 images on x86_64)
sudo snap install rpi-imager                   # writes each Pi's card; on WSL2, use Raspberry Pi Imager on Windows
sudo apt install -y binutils                   # workstation/components/build-artifact.sh (component artifacts)
```

You also need an SD-card reader for Pis, and for NUCs a USB SSD enclosure or an Ubuntu live USB, plus a USB stick for tokens.

## Part 2: AWS resources (workstation)

Run these on the **workstation**, from the `aprs-fleet` directory you cloned in Part 1. Never run them on the management station; the scripts refuse to.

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
| `STATION_HOST` | the management station's own name (or IP); devices do not use it |
| `STATION_EDGE_IP` | the management station's own IP address on the edge device network; devices reach the station only by this IP |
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

On the **workstation**, in the cloned `aprs-fleet` directory:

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

## Part 4: Build the device images (workstation)

Everything here runs on the workstation. The management station builds nothing: `install.sh` already published its public identity (CA certificate, SSH public key, `station.conf`) in `/etc/iot-fleet/public/`, and the bundle step copies it with `scp`. Use a clone at the same commit the station runs. Full details: [DEVICE-SETUP.md, Build the image](DEVICE-SETUP.md#build-the-image).

### I1. Pin the base images and Greengrass (once per version)

```bash
workstation/image.sh pin-base rpi <ubuntu-24.04.N-preinstalled-server-arm64+raspi.img.xz URL> <sha256>
workstation/image.sh pin-base nuc <noble-server-cloudimg-amd64.img URL> <sha256>
workstation/image.sh pin-greengrass --arch arm64 <version> <deb-url> <sha256>
workstation/image.sh pin-greengrass --arch amd64 <version> <deb-url> <sha256>
workstation/image.sh hostupdate-artifact               # the same nucleus lite pins, for host updates (HostUpdate component)
git add workstation/image/base-images.lock workstation/image/greengrass/artifacts.lock mgt-station/services/base/components/com.ne2z.platform.HostUpdate/nucleus-*.zip && git commit -m "Pin edge image inputs"
```

`pin-base` checks the release's signed `SHA256SUMS` against Ubuntu's keyring.

### I2. Create the bundles

```bash
workstation/image.sh bundle --platform rpi --station <you>@<management-station>   # writes edge-image-bundle-rpi.tar
workstation/image.sh bundle --platform nuc --station <you>@<management-station>   # writes edge-image-bundle-nuc.tar
```

They refuse to run if this clone's `edge/host-prep.sh` differs from the station's.

### I3. Build the images

```bash
sudo workstation/image/build-image.sh --platform rpi --bundle edge-image-bundle-rpi.tar
sudo workstation/image/build-image.sh --platform nuc --bundle edge-image-bundle-nuc.tar
```

The images are written to `build/image/edge-<platform>-<date>-<baseline>.img.xz`, each with a manifest and its package state (`.dpkg-status`).

### I4. HostUpdate artifacts (packages reach devices only this way)

```bash
workstation/hostupdate.sh states add arm64 build/image/edge-rpi-<date>-<baseline>.dpkg-status
workstation/hostupdate.sh states add amd64 build/image/edge-nuc-<date>-<baseline>.dpkg-status
workstation/image.sh hostupdate-artifact                         # nucleus lite, from the Greengrass pin
workstation/hostupdate.sh build --snapshot <YYYYMMDDTHHMMSSZ>    # first change set: updates since the images were built
git add mgt-station/services/base/components/com.ne2z.platform.HostUpdate && git commit -m "HostUpdate artifacts"
```

Then update the management station's clone and re-run `install.sh` ([DEVICE-MANAGEMENT.md](DEVICE-MANAGEMENT.md#update-the-management-stations-code)).

## Done

The management station is ready and you have a Pi and a NUC image. Next:

1. Write the image to each device, then create and write its enrollment token, boot it and approve it: [DEVICE-SETUP.md, Prepare and enroll each device](DEVICE-SETUP.md#prepare-and-enroll-each-device).
2. Publish and deploy your first release: [APP-MANAGEMENT.md](APP-MANAGEMENT.md#your-first-releases).

If a step fails, see [Troubleshooting](FIRST-TIME-SETUP.md#troubleshooting).
