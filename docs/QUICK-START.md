# Quick start

The steps alone, for readers who already know AWS Organizations, IAM Identity Center and Linux server administration. For explanations, the security model and the details of every script, see [FIRST-TIME-SETUP.md](FIRST-TIME-SETUP.md) (Parts 1 to 5), [SECURITY-MODEL.md](SECURITY-MODEL.md) and [DEVICE-SETUP.md](DEVICE-SETUP.md) (Part 6).

**Steps are numbered Step P.N** (Part, then step), the same numbers as in FIRST-TIME-SETUP.md, so the two documents can be used side by side. Each step names the machine it runs on. The AWS scripts are named `1_…sh` to `9_…sh`; their file numbers are not step numbers, and Part 3 shows both.

| Part | Where | Steps |
|---|---|---|
| 1. Workstation | workstation | 1.1 to 1.3 |
| 2. AWS console setup (by hand) | AWS console | 2.1 to 2.9 |
| 3. AWS resources (scripts) | workstation | 3.1 to 3.11 |
| 4. Management station | management station, workstation | 4.1 to 4.6 |
| 5. Lock down administrator access | AWS console, TEAM | 5.1 to 5.4 |
| 6. Device images | workstation | 6.1 to 6.4 |

**Two paths.** The steps depend on where the management station runs:

- **EC2:** `CRED_MODE=ec2`. Run Step 3.9 before you build the management station.
- **On-premises VM:** `CRED_MODE=rolesanywhere`. Step 3.9 needs the management station's CA certificate, so it runs after the first install, as Step 4.5.

## Before you start

- **Workstation:** Ubuntu 24.04 (WSL2 works), a browser, and SSH access to the management station.
- **Management station:** a fresh, dedicated Ubuntu Server 24.04 host with outbound HTTPS to AWS. Edge devices must reach it on TCP 443, 8443, 8883 and 8884 and UDP 53 and 123. Allow these only from the device networks.
- **An AWS account that will become the Organization's management account**, with its root user.

## Part 1: Administrator workstation

### Step 1.1: Install the base tools (workstation)

```bash
sudo apt install -y git curl unzip openssl python3 openssh-client
```

### Step 1.2: Clone the repository and run the tests (workstation)

```bash
git clone https://github.com/joecupano/aprs-fleet && cd aprs-fleet
tests/run.sh                                   # offline checks; must pass
```

Run every later workstation command from this `aprs-fleet` directory.

### Step 1.3: Install the image-building tools (workstation; needed for Part 6)

For building edge images and writing Pi cards, NUC disks and token sticks. All image work happens on the workstation; the management station takes no part:

```bash
sudo apt install -y xz-utils qemu-utils qemu-user-static binfmt-support cloud-guest-utils e2fsprogs \
  gpg ubuntu-keyring ubuntu-cloudimage-keyring  # workstation/image/build-image.sh (qemu-user-static: arm64 images on x86_64)
sudo snap install rpi-imager                   # writes each Pi's card; on WSL2, use Raspberry Pi Imager on Windows
sudo apt install -y binutils                   # workstation/components/build-artifact.sh (component artifacts)
```

You also need an SD-card reader for Pis, and for NUCs a USB SSD enclosure or an Ubuntu live USB, plus a USB stick for tokens.

## Part 2: AWS console setup (by hand)

**Do all of Part 2 before any script.** The scripts only sign in to an existing IAM Identity Center; they create no users, groups or accounts. The browser sign-in in Step 3.2 asks for an Identity Center *user* (not an IAM user or the root user), so the user, its group membership, the permission sets and the assignments must exist first, and you must have accepted the invitation email and registered MFA.

Everything is done in the AWS console, in the management account. Click-by-click instructions for each step: [FIRST-TIME-SETUP.md, Part 2](FIRST-TIME-SETUP.md#part-2-aws-console-setup-by-hand).

| Step | Do this | Done when |
|---|---|---|
| [2.1](FIRST-TIME-SETUP.md#step-21-secure-the-root-user) | Root user: MFA on, no access keys | root has MFA and no keys |
| [2.2](FIRST-TIME-SETUP.md#step-22-create-the-organization-and-the-two-member-accounts) | An AWS Organization (all features) with two new member accounts: the **fleet account** (for example `aprs-fleet`) and the **TEAM account** (for example `aprs-team`). Root MFA on each | both accounts are listed |
| [2.3](FIRST-TIME-SETUP.md#step-23-enable-iam-identity-center) | IAM Identity Center enabled as an **organization instance** | the dashboard shows it; note its region |
| [2.4](FIRST-TIME-SETUP.md#step-24-require-mfa-at-every-sign-in) | MFA required at every sign-in | the setting shows "every time" |
| [2.5](FIRST-TIME-SETUP.md#step-25-create-the-groups) | Groups (exact names): `IoTFleetAdmins`, `IoTFleetApprovers` (different people from the admins), `IoTFleetOperators`, `IoTFleetBreakGlass`, `IoTFleetOrgAdmins`, `TEAMAdmins`, `TEAMAuditors` | all seven exist |
| [2.6](FIRST-TIME-SETUP.md#step-26-create-users) | Users, added to their groups (you in `IoTFleetAdmins` and `IoTFleetOrgAdmins`) | you accepted the invitation and registered MFA |
| [2.7](FIRST-TIME-SETUP.md#step-27-create-the-two-administrator-permission-sets) | Permission sets `AdministratorAccess` (4-hour sessions) and `IoTFleetOrgAdministrator` (the AdministratorAccess policy, 1-hour sessions) | both exist |
| [2.8](FIRST-TIME-SETUP.md#step-28-assign-them-to-groups-not-to-users) | `AdministratorAccess` assigned to the **group** `IoTFleetAdmins` on the **fleet account** only; `IoTFleetOrgAdministrator` assigned to `IoTFleetOrgAdmins` on the **management account**. Never assign `AdministratorAccess` to the management account: TEAM couldn't manage it | both assignments are listed |
| [2.9](FIRST-TIME-SETUP.md#step-29-check-it) | Open the AWS access portal URL and sign in | the portal lists both accounts. Keep the access portal URL and the Identity Center region at hand |

## Part 3: AWS resources (workstation)

Run these on the **workstation**, from the `aprs-fleet` directory you cloned in Step 1.2. Never run them on the management station; the scripts refuse to.

```bash
workstation/1_install_aws-cli.sh                         # Step 3.1  AWS CLI v2
workstation/2_configure_credentials.sh                   # Step 3.2  profile "fleet": fleet account, AdministratorAccess
workstation/2_configure_credentials.sh --org             # Step 3.2  profile "fleet-org": management account, IoTFleetOrgAdministrator
                                               #           (add --use-device-code to either if there's no local browser)
export AWS_REGION=us-east-1                    #           optional; this is the default
workstation/3_create_folder-n-environment.sh             # Step 3.3  writes workstation/env.sh; refuses the management account
workstation/setup-org.sh --alert-email <address>       # Step 3.4  management account: permission sets, SCP, org trail, alerts
workstation/4_create_s3-buckets-n-policy.sh              # Step 3.5  data and artifact buckets
workstation/5_create-token-exchange-role-n-alias.sh      # Step 3.6  device role and role alias
workstation/6_create_iot-core-device-policy.sh           # Step 3.7  IoTFleetCoreDevicePolicy
workstation/7_create_iot-deployment-groups.sh            # Step 3.8  Base-Canary/Prod, APRS-Canary/Prod (one pair per service)
workstation/9_create_access-controls.sh --alert-email <address>   # Step 3.10 fleet account: session and root alerts
```

Don't `export AWS_PROFILE=fleet-org`; `workstation/setup-org.sh` passes the profile itself. Confirm the subscription emails that Steps 3.4 and 3.10 trigger, one per region and account. Neither needs the management station, so run them now and the alerts are working while you build the station. From Step 3.4 on, the service control policy `IoTFleetGuardrails` lets only `IoTFleetStationRole` deploy, issue device certificates or open tunnels in the fleet account.

### Step 3.9: The station's AWS role (EC2 only now)

```bash
workstation/8_create_station-role.sh ec2
```

Then attach the instance profile `IoTFleetStationProfile` to the management station's instance, with IMDSv2 required.

**On-premises VM:** skip Step 3.9 for now. It runs as Step 4.5.

### Step 3.11: Check the result (optional)

```bash
workstation/lib/policy.sh render                         # every policy, offline, into workstation/build/policies/
```

When the SSO session expires (`Token has expired`), run `aws sso login --profile fleet` (or `fleet-org`), adding `--use-device-code` if there's no local browser. Steps 3.3 to 3.10 are safe to re-run.

## Part 4: Management station

### Step 4.1: Set up SSH access (workstation)

```bash
ssh-keygen -t ed25519                          # if you don't already have a key
ssh-copy-id <you>@<management-station>
ssh <you>@<management-station>
```

### Step 4.2: Get the code (management station)

```bash
git clone <repo-url> aprs-fleet && cd aprs-fleet
```

Don't install compilers or `-dev` packages on the management station, and don't run anything in `workstation/` there. `install.sh` installs AWS CLI v2, and `localproxy` and `aws_signing_helper` from `mgt-station/bin/`.

### Step 4.3: Create `station.env` (management station)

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

### Step 4.4: Install (management station)

```bash
sudo mgt-station/install.sh --env station.env
```

- **EC2:** the install is complete. Go to Step 4.6.
- **On-premises VM:** the run ends with a warning that AWS access isn't configured yet. That is expected. Go to Step 4.5.

### Step 4.5: Roles Anywhere handoff (on-premises VM only)

This is Step 3.9 for an on-premises station. On the **workstation**, in the cloned `aprs-fleet` directory:

```bash
scp <you>@<management-station>:/etc/iot-fleet/rolesanywhere-ca.pem ca.pem
workstation/8_create_station-role.sh rolesanywhere ca.pem   # prints RA_TRUST_ANCHOR_ARN, RA_PROFILE_ARN, RA_ROLE_ARN
```

On the **management station**, add the three `RA_*` lines to `station.env` and run the installer again:

```bash
sudo mgt-station/install.sh --env station.env      # should finish without the warning
```

### Step 4.6: Add administrators and check AWS access (management station)

```bash
sudo usermod -aG iot-management <admin>        # once for each administrator
# that administrator logs out and back in, then runs:
iotctl endpoints                               # first AWS call; confirms the station's credentials work
```

## Part 5: Lock down administrator access

Once `iotctl endpoints` works ([FIRST-TIME-SETUP.md, Part 5](FIRST-TIME-SETUP.md#part-5-lock-down-administrator-access)):

1. **Step 5.1, deploy TEAM into the TEAM account**, following its [prerequisites](https://aws-samples.github.io/iam-identity-center-team/docs/deployment/prerequisites.html) and [deployment process](https://aws-samples.github.io/iam-identity-center-team/docs/deployment/deployment_process.html). Admin and auditor groups: `TEAMAdmins`, `TEAMAuditors`.
2. **Step 5.2, in TEAM** ([admin guide](https://aws-samples.github.io/iam-identity-center-team/docs/guides/admin.html)): an eligibility policy for group `IoTFleetAdmins` → fleet account → `AdministratorAccess`, short max duration, approval required; an approver policy for the fleet account → `IoTFleetApprovers`.
3. **Step 5.3, test it:** request, approve, sign in, see the `iot-fleet-access-elevated-session` alert, end the request.
4. **Step 5.4, Identity Center console:** set `AdministratorAccess` to 1-hour sessions, then remove its assignment to `IoTFleetAdmins` on the fleet account. Check: a `DeleteAccountAssignment` alert email arrives, and `iotctl endpoints` still works.

From then on, administrator access to the fleet account comes only through an approved TEAM request. Organization-level changes (`workstation/setup-org.sh`, the SCP, TEAM itself) use `IoTFleetOrgAdministrator`, which TEAM can't grant. Every session alerts.

## Part 6: Build the device images (workstation)

Everything here runs on the workstation. The management station builds nothing: `install.sh` already published its public identity (CA certificate, SSH public key, `station.conf`) in `/etc/iot-fleet/public/`, and the bundle step copies it with `scp`. Use a clone at the same commit the station runs. Full details: [DEVICE-SETUP.md, Build the image](DEVICE-SETUP.md#build-the-image).

### Step 6.1: Pin the base images and Greengrass (once per version)

```bash
workstation/image.sh pin-base rpi <ubuntu-24.04.N-preinstalled-server-arm64+raspi.img.xz URL> <sha256>
workstation/image.sh pin-base nuc <noble-server-cloudimg-amd64.img URL> <sha256>
workstation/image.sh pin-greengrass --arch arm64 <version> <deb-url> <sha256>
workstation/image.sh pin-greengrass --arch amd64 <version> <deb-url> <sha256>
workstation/image.sh hostupdate-artifact               # the same nucleus lite pins, for host updates (HostUpdate component)
git add workstation/image/base-images.lock workstation/image/greengrass/artifacts.lock mgt-station/services/base/components/com.ne2z.platform.HostUpdate/nucleus-*.zip && git commit -m "Pin edge image inputs"
```

`pin-base` checks the release's signed `SHA256SUMS` against Ubuntu's keyring.

### Step 6.2: Create the bundles

```bash
workstation/image.sh bundle --platform rpi --station <you>@<management-station>   # writes edge-image-bundle-rpi.tar
workstation/image.sh bundle --platform nuc --station <you>@<management-station>   # writes edge-image-bundle-nuc.tar
```

They refuse to run if this clone's `edge/host-prep.sh` differs from the station's.

### Step 6.3: Build the images

```bash
sudo workstation/image/build-image.sh --platform rpi --bundle edge-image-bundle-rpi.tar
sudo workstation/image/build-image.sh --platform nuc --bundle edge-image-bundle-nuc.tar
```

The images are written to `build/image/edge-<platform>-<date>-<baseline>.img.xz`, each with a manifest and its package state (`.dpkg-status`).

### Step 6.4: HostUpdate artifacts (packages reach devices only this way)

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

If a step fails, see [TROUBLESHOOTING.md](TROUBLESHOOTING.md).
