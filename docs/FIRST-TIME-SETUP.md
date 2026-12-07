# First-time setup

This document takes you from nothing to a working management station, connected to AWS and ready to enroll Raspberry devices. Do it once. Work through the three parts in order; each step says which machine it runs on.

1. [Administrator Workstation Setup](#part-1-administrator-workstation-setup): prepare your own machine.
2. [AWS Services Setup](#part-2-aws-services-setup): set up the AWS accounts and create the fleet's resources.
3. [Management Station Setup](#part-3-management-station-setup): build the server that runs the fleet.
4. [Lock Down Administrator Access](#part-4-lock-down-administrator-access): replace standing administrator access with approved, time-limited access (TEAM) once everything works.

When you finish, continue with [What next](#what-next): [DEVICE-SETUP.md](DEVICE-SETUP.md) to build an image and enroll your first device, then [APP-MANAGEMENT.md](APP-MANAGEMENT.md) for your first software release.

## The three machines

| Machine | What it is | Who uses it | Holds |
|---|---|---|---|
| **Administrator workstation** | your own Ubuntu laptop, desktop or VM | the person setting up AWS and the management station | your personal AWS sign-in (short-lived), build tools, a checkout of this repository |
| **Management station** | a dedicated Ubuntu 24.04 server or VM (EC2 or on-premises) | administrators, through `iotctl` only | the fleet's secrets and its AWS role. No build tools, no personal AWS credentials |
| **Raspberry Pi receivers** | the APRS receivers in the field | nobody logs in directly | each device's own private key, created on the device |

## Order at a glance

Each row finishes before the next starts.

| Step | Where | What |
|---|---|---|
| Part 1 | workstation | install tools, clone the repository |
| Part 2, step 2 prerequisites | AWS console (management account) | root MFA, the fleet and TEAM member accounts, IAM Identity Center, MFA for every sign-in, the groups, administrator permission sets |
| Part 2, steps 1–3 | workstation | AWS CLI, the `fleet` (fleet account) and `fleet-org` (management account) profiles, `workstation/env.sh` |
| Part 2, `workstation/setup-org.sh` | workstation (management account) | permission sets for people, the fleet's service control policy, the organization trail, management-account alerts; confirm the alert emails |
| Part 2, steps 4–7 | workstation (fleet account) | create the fleet's AWS resources |
| Part 2, step 8 | workstation (fleet account) | **EC2 management station only**, now. For an on-premises VM it runs in S6 |
| Part 2, step 9 | workstation (fleet account) | fleet-account alerts; confirm the alert emails |
| S1 | management station host, workstation | install Ubuntu Server 24.04, set up SSH from the workstation |
| S3 | management station | clone the repository |
| S4 | management station | create `station.env` |
| S5 | management station | `sudo mgt-station/install.sh --env station.env` |
| S6 | workstation, then management station | Roles Anywhere only: step 8 with the management station's CA, add the `RA_*` lines, run `install.sh` again |
| S7 | management station | add administrators, `iotctl endpoints` |
| Part 4 | TEAM account, AWS console | deploy TEAM, set who may request and who approves, test it, then remove the standing `AdministratorAccess` assignment |

---

## Part 1: Administrator Workstation Setup

### What the workstation is for

The workstation is where you **prepare** things: you set up AWS, build device images and component artifacts, and set up the management station over SSH. It is the only machine that ever holds administrator-level AWS credentials, and only for the one-time AWS setup. Once the management station is running, day-to-day fleet work happens on the management station, not here.

| Function | When | Where documented |
|---|---|---|
| Sign in to AWS as an administrator and create the fleet's AWS resources (S3 buckets, IAM roles, IoT policy and groups, permission sets, the service control policy and alerts) | once, at the start; afterwards only for planned changes, with administrator access requested and approved through TEAM | [Part 2](#part-2-aws-services-setup), [Part 4](#part-4-lock-down-administrator-access) |
| Connect over SSH to a fresh Ubuntu 24.04 server or VM and turn it into the management station: copy files to it and run the installer there | once per management station | [Part 3](#part-3-management-station-setup) |
| Roles Anywhere only: fetch the management station's public CA certificate and register it in AWS | once per management station | [S6](#s6-roles-anywhere-handoff-workstation-then-management-station-rolesanywhere-only) |
| Build edge images (Pi and NUC), start to finish: pin the Ubuntu base images and Greengrass, create a bundle per platform from the management station's public identity (`workstation/image.sh`), then build each image with `workstation/image/build-image.sh`. The management station takes no part | when the device baseline, a base image, Greengrass or the management station's key, CA or address changes | [DEVICE-SETUP.md](DEVICE-SETUP.md) |
| Write each device's image (Pi card or NUC disk) and its one-time enrollment token (`workstation/write-token.sh`, `workstation/write-tokens.sh`) | for each new device | [DEVICE-SETUP.md](DEVICE-SETUP.md) |
| Build a service's self-contained component artifacts (`workstation/components/build-artifact.sh`) | when a component's bundled programs change | [APP-MANAGEMENT.md](APP-MANAGEMENT.md#self-contained-artifacts) |
| Edit and test this repository's code (`tests/run.sh`) before the management station picks it up | whenever you change code | [TESTING.md](TESTING.md) |

**What the workstation never does:**

- It never connects to a device. Devices accept connections only from the management station.
- It never runs `iotctl` or holds fleet secrets (the management station's keys, enrollment tokens or device certificates).
- It is never the management station itself. Keep the two machines separate so your personal administrator credentials and the build tools never sit next to the fleet's secrets.

**What the management station never does:** build device images or component artifacts, or hold their build tools. It only publishes the public files the image needs (`/etc/iot-fleet/public/`).

### Workstation requirements

- **Operating system:** Ubuntu 24.04 (desktop, server, a VM, or WSL2 on Windows). Other recent Debian-based systems usually work, but the commands here are tested on Ubuntu 24.04.
- **Network:** internet access (AWS, GitHub, Ubuntu package mirrors) and SSH access to the management station. The workstation does not need to be on the device network.
- **A web browser** for the AWS sign-in (IAM Identity Center opens a browser page to approve the login).

### Install the software

Grouped by what it is for. Install only the groups you need.

| For | Install | Notes |
|---|---|---|
| Everything (base tools) | `sudo apt install -y git curl unzip openssl python3 openssh-client` | Most are already on Ubuntu. Used by the AWS setup scripts and `tests/run.sh` |
| AWS setup | AWS CLI v2: `workstation/1_install_aws-cli.sh`, run from the checkout in [Part 2, step 1](#step-1-workstation1_install_aws-clish) | The script downloads the official installer from AWS. Do not use the Ubuntu `awscli` package, which is version 1 |
| Edge image build | `sudo apt install -y xz-utils qemu-utils qemu-user-static binfmt-support cloud-guest-utils e2fsprogs gpg ubuntu-keyring ubuntu-cloudimage-keyring` | `workstation/image/build-image.sh` loop-mounts images and chroots into them (needs `sudo`). `qemu-user-static` lets an `x86_64` workstation run the arm64 Pi image's chroot; `qemu-utils` converts the NUC cloud image; the keyrings verify Ubuntu's signed checksums |
| Component artifacts | `sudo apt install -y binutils ubuntu-keyring` (apt, `dpkg-deb` and python3 are already there) | `workstation/components/build-artifact.sh` builds a service's self-contained per-architecture zips ([APP-MANAGEMENT.md](APP-MANAGEMENT.md#self-contained-artifacts)) |
| Writing devices | Pi: [Raspberry Pi Imager](https://www.raspberrypi.com/software/) (`sudo snap install rpi-imager`) and an SD-card reader. NUC: a USB SSD enclosure or an Ubuntu live USB, and a USB stick for tokens | See [DEVICE-SETUP.md](DEVICE-SETUP.md#3-write-the-image-workstation-or-the-nuc) |

**WSL2 note:** WSL2 works for the AWS setup. Image builds need loop devices and binfmt, which a default WSL2 kernel may not offer; a native Ubuntu workstation or VM is the safer choice. WSL2 cannot see SD-card readers by default, so run Raspberry Pi Imager on Windows instead.

### Get the repository

Clone the repository on the workstation. The management station gets its own checkout later, in S3. Everything you run on the workstation is in `workstation/`; the management station never runs or installs those files.

```bash
git clone <repo-url> aprs-fleet && cd aprs-fleet
tests/run.sh                     # all local checks; no AWS, network or device needed
```

Every script the documentation invokes is committed executable (Git mode `100755`). On a filesystem that drops executable bits, run scripts with `bash <script>`.

### What passes between the workstation and the management station

Only these items. The enrollment tokens are the only secrets, and they travel only by copy and paste, never in a file:

| Item | Direction | Why |
|---|---|---|
| AWS names from `workstation/env.sh` (region, account ID, bucket names, role names) | workstation → management station | typed into `station.env` (S4) |
| `rolesanywhere-ca.pem` | management station → workstation | Roles Anywhere only. This is a CA *certificate*: a public file that lets AWS check the management station's identity. Its private key never leaves the management station (S6) |
| `RA_TRUST_ANCHOR_ARN`, `RA_PROFILE_ARN`, `RA_ROLE_ARN` | workstation → management station | Roles Anywhere only. These are AWS resource names, not passwords (S6) |
| the management station's public identity: `/etc/iot-fleet/public/` (`station-ca.pem`, `station-key.pub`, `station.conf`, `host-prep.sha256`) | management station → workstation | copied by `workstation/image.sh bundle` as input to the image build, which happens entirely on the workstation ([DEVICE-SETUP.md](DEVICE-SETUP.md)). All public: no private keys |
| enrollment tokens | management station → workstation | **secret**, one per device. Copied from the `iotctl token create` output and pasted into `workstation/write-token.sh` or `workstation/write-tokens.sh` ([DEVICE-SETUP.md](DEVICE-SETUP.md)) |

---

## Part 2: AWS Services Setup

The AWS setup, also called the bootstrap, is nine scripts, `1_…sh` to `9_…sh`, plus one organization-level script, `workstation/setup-org.sh`. Together they create everything the fleet needs: storage buckets, permissions, the device policy, the deployment groups, access for people, a guardrail policy and alerts. You run them **once**, from the administrator workstation, signed in as an AWS administrator. Afterwards nobody keeps administrator access to the fleet ([Part 4](#part-4-lock-down-administrator-access)). The management station and the devices get their own short-lived credentials. People get read-only or emergency-stop access, and request administrator access through TEAM when a change is planned.

**The fleet lives in its own AWS account.** You use an AWS Organization with three accounts:

| Account | Holds | Who signs in |
|---|---|---|
| **management account** (the Organization's) | the Organization, IAM Identity Center, the service control policy, the organization trail. No fleet resources | rarely: Organization-level changes only |
| **fleet account** (for example `aprs-fleet`), a member | everything steps 4–9 create; the management station's role | the management station (its role); people through their permission sets |
| **TEAM account** (for example `aprs-team`), a member | the TEAM application, which grants time-limited access after approval | TEAM's administrators, during its deployment and updates |

Two AWS rules make this split necessary. A service control policy never applies to the management account, so only a member account can be guarded by one. And TEAM can't grant access to the management account, or manage permission sets provisioned there ([TEAM prerequisites](https://aws-samples.github.io/iam-identity-center-team/docs/deployment/prerequisites.html)).

Read the security model below before you run the steps. Most of what this part creates exists to enforce it, and the step descriptions use its terms.

### Security model

#### Key ideas

You don't need to know PKI (public-key infrastructure) or AWS well to run this project, but these terms come up throughout.

**Keys and certificates (PKI):**

- **Key pair:** a *private key*, which is secret and stays on the machine that created it, plus a matching *public key*, which can be shared freely. A machine proves who it is by using its private key; anyone with the public key can check the proof. Nobody can work out the private key from the public key.
- **Certificate:** a public file that says "this public key belongs to this name", signed by a certificate authority. Certificates are not secret; the private key that goes with one is.
- **Certificate authority (CA):** a key pair whose only job is signing certificates. Trusting a CA means accepting every certificate it has signed. The CA's own certificate is public; its private key must be guarded, because whoever holds it can issue certificates.
- **Certificate signing request (CSR):** a request that carries a new public key to a CA, asking for a certificate. The private key is never part of it, so a machine can get a certificate without its private key ever leaving.
- **Trust anchor:** the CA certificate a party is configured to trust. A device, for example, ships with two built into its image.

**AWS:**

- **IAM role:** a named set of permissions with no password and no long-term key. A trusted person or machine *assumes* the role and receives temporary credentials that expire after minutes or hours. This project never uses *access keys*, the long-lived alternative that can leak and keep working.
- **Policy:** a JSON document listing what is allowed, on which resources. In this project, IAM policies attach to roles, IoT policies attach to device certificates, and bucket policies attach to S3 buckets. Everything not allowed is denied.
- **IAM Identity Center:** AWS's sign-in service for people, also called SSO. It gives you short-lived administrator credentials for this part (step 2). A *permission set* is a named set of permissions; *assigning* it to a group on an account lets that group's members sign in to that account with it.
- **AWS Organization, member account:** a group of AWS accounts under one *management account*. Each member account is fully separate: its own resources, its own permissions.
- **Service control policy (SCP):** a policy the management account attaches to a member account. It sets the most anything in that account can do, even an administrator. It doesn't apply to the management account itself.
- **TEAM (Temporary Elevated Access Management):** an open-source AWS sample application. A person asks for a permission set on an account for a stated time, an approver approves, and TEAM creates the assignment and removes it when the time is up. Every request, approval and session is logged.
- **IoT thing, thing group:** AWS IoT's record for one device, and a named group of them. The fleet uses groups as deployment rings: a canary and a production ring for each service (step 7).
- **Role alias:** a name that lets a device exchange its certificate for temporary credentials for an IAM role (step 5).

#### Who proves what, and how

Every connection in the fleet starts with one side proving its identity to the other. The table shows each one and where its pieces come from.

| Who | Proves itself to | With | Gets permission from | Created in |
|---|---|---|---|---|
| You, the administrator doing this setup | AWS (fleet account) | Identity Center sign-in with MFA; 4-hour sessions during the setup | the `AdministratorAccess` permission set, through the `IoTFleetAdmins` group: standing during the setup, then only through approved TEAM requests (Part 4) | step 2 prerequisites |
| You, for Organization-level changes | AWS (management account) | Identity Center sign-in with MFA | the `IoTFleetOrgAdministrator` permission set, through the `IoTFleetOrgAdmins` group | step 2 prerequisites |
| Operators and break-glass users | AWS console (fleet account) | Identity Center sign-in with MFA | `IoTFleetReadOnly` (8-hour sessions) or `IoTFleetBreakGlass` (1-hour sessions), through their groups | `workstation/setup-org.sh` |
| Management station (EC2) | AWS | the EC2 instance profile: AWS hands the instance temporary credentials through its metadata service (IMDSv2) | `IoTFleetStationRole` | step 8 (`ec2`) |
| Management station (on-premises VM) | AWS | its own certificate, signed by its own Roles Anywhere CA; AWS trusts that CA as a trust anchor | `IoTFleetStationRole` | the CA in S5; the trust anchor in step 8 (`rolesanywhere`), run in S6 |
| Management station | Devices, during enrollment | its MQTT server certificate, signed by the *station CA*. Devices trust that CA because it is built into the image | — | S5; the image in [DEVICE-SETUP.md](DEVICE-SETUP.md) |
| Management station | Devices, for SSH | the `iot-fleet` SSH key, whose public half is built into the image | — | S5; the image in [DEVICE-SETUP.md](DEVICE-SETUP.md) |
| Device | management station, during enrollment | its one-time enrollment token | — | [DEVICE-SETUP.md](DEVICE-SETUP.md) |
| Device | AWS | its device certificate, issued by AWS IoT from the device's CSR when an administrator approves it | the IoT policy `IoTFleetCoreDevicePolicy`, and `GreengrassV2TokenExchangeRole` through the role alias (1-hour credentials) | steps 5 and 6; the certificate in [DEVICE-SETUP.md](DEVICE-SETUP.md) |
| AWS | Device | AWS's own server certificates. The device trusts Amazon Root CA 1, built into the image | — | the image |

The station CA and the Roles Anywhere CA are two separate CAs, both on the management station. The station CA only vouches for the management station to the devices. The Roles Anywhere CA only vouches for the management station to AWS. Neither CA signs device certificates; AWS IoT does that.

#### What each identity holds

| Identity | Where | Holds | Used for |
|---|---|---|---|
| Person (for example `alice`) | management station, own account | nothing secret | `iotctl` through `sudo -u iot-fleet`; every command is logged with the name |
| `iot-fleet` (management station service account) | `/var/lib/iot-fleet` (0700) | device SSH key, broker login, Roles Anywhere client key (if used), enrollment state | all AWS calls (short-lived role credentials) and all device sessions |
| root (management station) | `/etc/iot-fleet/private` (0700) | the station CA key and the Roles Anywhere CA key | signing the management station's own certificates, daily if due ([certificate renewal](DEVICE-MANAGEMENT.md#certificates-on-the-management-station)) |
| `IoTFleetStationRole` | AWS IAM | — | least-privilege fleet operations (`workstation/build/policies/station.json`) |
| Device certificate | device `/etc/greengrass/device.key` | private key generated on the device | AWS IoT Core, Greengrass, the device role (own S3 prefix) |
| `iot-admin` (Pi) | Device | the management station's public key only | SSH from localhost (secure tunnel), `sudo` |
| Enrollment token | Pi boot partition, NUC EFI partition or `IOT-TOKEN` stick, then the device's private state | one-time secret; the management station keeps only hashes | the first MQTT/TLS login to the management station |

#### Security notes

**Credentials**

- **No long-lived AWS keys anywhere.** People sign in through Identity Center, with MFA, and receive short-lived credentials. The management station uses an EC2 instance profile or IAM Roles Anywhere, and devices use 1-hour credentials from their certificates. `iotctl` refuses to run if any static key is configured.
- **Administrator credentials stay on the workstation.** The AWS setup scripts refuse to run on the management station, which only ever holds the least-privilege `IoTFleetStationRole`.
- **No standing administrator access to the fleet.** After the setup, `AdministratorAccess` on the fleet account is granted only through TEAM: requested for a stated time, approved by someone in `IoTFleetApprovers`, and removed automatically ([Part 4](#part-4-lock-down-administrator-access)). Operators get `IoTFleetReadOnly`; a small group gets `IoTFleetBreakGlass`, which can only stop things. Neither can deploy, issue certificates, open tunnels or change IAM. Every administrator or break-glass session, every Identity Center or Organization policy change, and any root user activity sends an alert email.
- **Only the management station starts things on the devices.** The service control policy `IoTFleetGuardrails` on the fleet account denies deploying, publishing components, issuing device certificates, attaching IoT policies, changing rings, creating jobs and opening tunnels to everyone except `IoTFleetStationRole`, **including administrators**. A stolen administrator session can't push software to the fleet. It also keeps the fleet account's alerts and trail out of reach of anything but an administrator session, and the account can't leave the Organization.

**Least privilege: what each step allows.** Each permission is as narrow as the job needs. You can read every policy offline with `workstation/lib/policy.sh render`.

| Resource | Allows only | Step |
|---|---|---|
| S3 data and artifact buckets | no public access, encryption at rest, versioning, HTTPS-only requests; devices cannot write to the artifact bucket | 4 |
| `GreengrassV2TokenExchangeRole` (devices' AWS role) | read fleet component artifacts; upload under the device's own `<prefix>/thing=<thing>/` for each service data prefix; write its own Greengrass log streams | 5 |
| `IoTFleetCoreDevicePolicy` (IoT policy on each device certificate) | connect, publish and subscribe only as the thing the certificate belongs to; receive only its own tunnel notifications; use only the fleet role alias | 6 |
| `IoTFleetStationRole` (management station's AWS role) | fleet operations, with no IAM access, no policy authoring, and SSH tunnels to `edge-*` things only | 8 |
| `IoTFleetReadOnly` (people: operators) | viewing fleet things, rings, certificates, deployments, core devices, fleet logs, the APRS data and CloudTrail; no changes | `workstation/setup-org.sh` |
| `IoTFleetBreakGlass` (people: emergencies) | deactivating or revoking certificates, cancelling deployments, closing tunnels, disabling the station's AWS access; nothing that starts or grants anything | `workstation/setup-org.sh` |
| `IoTFleetGuardrails` (SCP on the fleet account) | denies, to everyone but `IoTFleetStationRole`: deployments, component versions, device certificates, IoT policy and ring changes, jobs and tunnels. Denies changes to the fleet's alerts and trail except from `AdministratorAccess`, and leaving the Organization. Stop actions stay allowed | `workstation/setup-org.sh` |

**Device identity and enrollment**

- **Each device's private key is made on the device and never leaves it.** It is an EC P-256 key, generated on first boot. The management station sees only the device's CSR and the finished, public certificate.
- **Enrollment needs two things:** a one-time, expiring token per device (the management station keeps only hashes), and a person approving the request in the management station's queue. A serial number or claimed ring alone authorizes nothing.
- **The image holds no per-device identity.** It contains no device keys, no certificates and no tokens, only public trust anchors and the management station's public SSH key, so a copied image is not a copied device.
- **Trust anchors on the device:** the station CA, for enrollment, and Amazon Root CA 1, for AWS, end to end. Both come from the image.

**Network**

- **The management station is each device's only peer.** The device drops all inbound traffic and sends traffic only to the management station, by IP, on TCP 443/8443/8883/8884 and UDP 53/123, from its first boot ([DEVICE-SETUP.md](DEVICE-SETUP.md#network-at-first-boot)).
- **Devices never start an update or fetch a package.** They have no package sources, and Ubuntu's update timers are masked. Every package change is a change set built on the workstation and pushed in the HostUpdate component through Greengrass ([DEVICE-MANAGEMENT.md](DEVICE-MANAGEMENT.md#package-change-sets)).
- **The management station's DNS answers only AWS names.** Its TLS pass-through accepts only the device networks and the allow-listed AWS hostnames, with S3 limited to the fleet's two buckets and the AWS-owned Greengrass artifact buckets you list in `DEVICE_EXTRA_BUCKETS`. Every name a device asks for is logged in `/var/log/nginx/iot-fleet-stream.log`; refused ones show the upstream `invalid.invalid`.
- **The pass-through never decrypts.** It forwards the encrypted connection unchanged, so the management station can route AWS traffic and log the hostnames, but cannot read or forge it.

**Accounts**

- **On the device,** `iot-admin` is the only login account: key-only, the management station's key only, and from localhost only, which means only through a secure tunnel. The baseline locks every other login-capable account and reports a new one as drift.
- **On the management station,** people log in with their own accounts, and membership of the `iot-management` group lets them run `iotctl`. Every operational secret belongs to the `iot-fleet` service account (`/var/lib/iot-fleet`, mode 0700). The two CA keys, which can create new identities, are root-only (`/etc/iot-fleet/private`).

**Software on the device**

- **Service components never run as root.** They run as `ggc_user` and change nothing on the host. The host baseline (`edge/host-prep.sh`, applied by the image and afterwards by the Base platform component `com.ne2z.platform.HostUpdate`) owns every package, udev rule and permission. `iotctl release` refuses a root recipe in any service but Base.
- **Every change to a running device arrives through AWS.** Components and host updates through Greengrass deployments; reboots, checks and certificate rotation through AWS IoT Jobs that only the management station can create, and that the device's agent accepts only from a fixed list of actions. The secure tunnel is for interactive shells only.
- **Components bring their own programs.** A service's binaries and libraries ship inside its component, built from pinned, signature-checked Ubuntu packages and checked file by file on the device before use. The baseline installs no service software, so adding a service never changes the host.
- **Hardware access is by group, not root:** `plugdev` (USB), `dialout` (USB serial), `bluetooth` (BlueZ over D-Bus), and one sudo rule for a read-only WiFi scan. WiFi is never associated and Bluetooth networking (`bnep`) is blocked, so neither radio can become a network path.

### Before you start

- **Where:** on the administrator workstation, from its checkout of this repository. Not AWS CloudShell: the scripts expect the `fleet` and `fleet-org` profiles from step 2. Do **not** run the steps on the management station: it never holds administrator credentials, only the least-privilege `IoTFleetStationRole` that step 8 creates. The scripts refuse to run there.
- **What you need:** the workstation's base tools, the checkout, and a browser for the AWS sign-in in step 2. Nothing here touches a device.
- **Who:** someone who can sign in to the Organization's management account as an administrator, or who can set that up (step 2 explains how). After [Part 4](#part-4-lock-down-administrator-access), nobody keeps administrator access to the fleet account.

**Run `workstation/setup-org.sh` between step 3 and step 4.** It needs `workstation/env.sh` (step 3) to know the fleet account, and step 4 onwards then run under its guardrails.

**Order depends on where the management station runs.** Do steps 1 to 7 first in both cases. Step 8 then differs:
- **Management station on EC2:** run `workstation/8_create_station-role.sh ec2` now, then continue to [Part 3](#part-3-management-station-setup).
- **Management station on an on-premises VM (Roles Anywhere):** do **not** run step 8 yet. It needs the management station's Roles Anywhere CA certificate, which the management station creates when it is installed. Continue with Part 3; step 8 runs in S6.

**Step 9 doesn't depend on the management station.** Run it after step 7 (or 8), before Part 3, so the alerts are working while you build the station.

Only steps 1 and 2 are interactive; `workstation/setup-org.sh` and step 9 take the alert email address as an argument. Steps 3 to 9 ask nothing: they read `workstation/env.sh` and your `fleet` SSO session, and they can be re-run safely. Each stops at the first error. Some print little on success, so check AWS or re-run to confirm.

### Step 1: `workstation/1_install_aws-cli.sh`

- **Does:** downloads the official AWS CLI v2 installer for your CPU (x86_64 or aarch64) into a temporary folder, installs or updates it under `/usr/local`, prints `aws --version`, and deletes the temporary files. If `curl` or `unzip` is missing, it installs them with `apt-get` first.
- **Asks:** your `sudo` password (for the install, and for `apt-get` if a tool is missing). Nothing else.
- **Changes in AWS:** nothing. It does not need AWS credentials.

### Step 2: `workstation/2_configure_credentials.sh`, then `workstation/2_configure_credentials.sh --org`

- **Does:** runs `aws configure sso --profile fleet` to create a CLI profile named `fleet` that uses IAM Identity Center and signs in to the **fleet account**. It opens your browser for you to approve the login, then runs `aws sts get-caller-identity` to prove the credentials work. If the `fleet` profile already exists, it only logs in again (`aws sso login`). With `--org` it does the same for a second profile, `fleet-org`, which signs in to the **management account**. Only `workstation/setup-org.sh` uses `fleet-org`.
- **Changes in AWS:** nothing. It only writes `~/.aws/config` and a short-lived token cache on your workstation.

**Prerequisite: the accounts and IAM Identity Center must already be set up.** This script only signs in to an existing Identity Center. It does not create one, and it fails at the first prompt without a start URL. Do the one-time console setup below first, in the account that will be the Organization's management account, signed in as its root user or an existing IAM administrator. This is the only part of the setup that needs those credentials.

These items are done in the console, before any script, because they're about accounts and people: sign-in, MFA and group membership. They aren't fleet resources, and later steps depend on them. These steps assume a fresh start: an AWS account with no fleet resources in it, which becomes the management account.

1. **Secure the root user.** Signed in as root, open **IAM → Security credentials**, assign an MFA device (a hardware key if you have one), and delete any access keys listed. Store the root credentials offline. The root user can't be restricted or locked out, so after this setup it's for emergencies only, and any use of it sends an alert (`workstation/setup-org.sh`).
2. **Create the Organization and the two member accounts.** Open the [AWS Organizations console](https://console.aws.amazon.com/organizations/v2/home) and choose **Create an organization** (all features). This account becomes the **management account**. Then choose **Add an AWS account → Create an AWS account** twice:
   - the **fleet account**, for example `aprs-fleet`
   - the **TEAM account**, for example `aprs-team`

   Each needs its own email address. Leave the IAM role name at its default. Secure each new account's root user as in item 1: use **Forgot password** on its email address to set one, then add MFA.
3. **Enable IAM Identity Center.** Open the [IAM Identity Center console](https://console.aws.amazon.com/singlesignon/home), in the management account, and choose **Enable**.
   - Choose the **organization instance**. Do not choose an account instance. Account instances cannot grant access to AWS accounts, so there would be nothing to sign in to. This is from the AWS documentation, so check it if the console offers other options.
   - **Choose the region carefully.** Identity Center lives in one region. It can't be moved, only deleted and recreated. Pick the region you want people to sign in through. It can differ from the region you deploy the fleet into.
4. **Require MFA at every sign-in.** Go to **Settings → Authentication → Multi-factor authentication → Configure**. Prompt users for MFA **every time they sign in**, and require users without a registered MFA device to register one at sign-in.
5. **Create the groups.** Go to **Groups → Create group**, and create these with exactly these names (`workstation/setup-org.sh` looks up the first four by name):

   | Group | Who belongs | Gets |
   |---|---|---|
   | `IoTFleetAdmins` | the person or people doing this setup and making later planned changes | `AdministratorAccess` on the fleet account: standing during the setup, afterwards only through TEAM |
   | `IoTFleetApprovers` | people who approve administrator requests. Not the same people as `IoTFleetAdmins`, so nobody approves their own request | approval of TEAM requests for the fleet account (Part 4) |
   | `IoTFleetOperators` | people who watch the fleet in the console | `IoTFleetReadOnly` on the fleet account (`workstation/setup-org.sh`) |
   | `IoTFleetBreakGlass` | a small group, ideally not the same people as the operators | `IoTFleetBreakGlass` on the fleet account (`workstation/setup-org.sh`), for emergencies only |
   | `IoTFleetOrgAdmins` | one or two people trusted with the Organization itself | `IoTFleetOrgAdministrator` on the management account |
   | `TEAMAdmins`, `TEAMAuditors` | who configures TEAM, and who reviews its logs | TEAM's own roles; you give these names when you deploy TEAM (Part 4) |

6. **Create users.** Go to **Users → Add user** and enter a username, email address and name for yourself (and anyone else), and add each user to their groups. AWS emails each person an invitation. Accept yours, set a password, and register an MFA device when asked.
7. **Create the two administrator permission sets.** Go to **Permission sets → Create permission set**, choose **Predefined permission set**, and select **AdministratorAccess**:
   - Keep the name `AdministratorAccess`, and set the session duration to **4 hours**: long enough for the setup without a new login. Part 4 lowers it to 1 hour. This is the set TEAM grants on the fleet account.
   - Create it again with the name **`IoTFleetOrgAdministrator`** and a **1-hour** session. This one is for the management account only. TEAM can't manage a permission set that is provisioned to the management account, so the fleet's `AdministratorAccess` must never be assigned there (`workstation/setup-org.sh` warns if it is).
8. **Assign them to groups, not to users.** Go to **AWS accounts**:
   - select the **fleet account**, choose **Assign users or groups**, select the **group** `IoTFleetAdmins`, then **AdministratorAccess**, and submit
   - select the **management account**, and assign **`IoTFleetOrgAdministrator`** to the group `IoTFleetOrgAdmins` (add yourself to `IoTFleetOrgAdmins` for the setup)

   Because these are assigned to groups, Part 4 removes the fleet assignment in one step, and `workstation/setup-org.sh` warns if it finds `AdministratorAccess` assigned directly to a user.
9. **Check it.** Open your **AWS access portal URL** (see below) in a browser, sign in as your user, and confirm that the fleet account with `AdministratorAccess`, and the management account with `IoTFleetOrgAdministrator`, are listed.

**Where to find the answers to the script's prompts:**

| Prompt | What to enter | Where to find it |
|---|---|---|
| SSO session name | any name you like, for example `fleet`. It labels the login session on your workstation only. Use the same name for both profiles, so one sign-in serves both | you choose it |
| SSO start URL | the **AWS access portal URL**, like `https://d-xxxxxxxxxx.awsapps.com/start` | IAM Identity Center console → **Dashboard**, under *Settings summary* (also under **Settings**). Use the access portal URL, not the console sign-in URL. You can change the `d-xxxxxxxxxx` part to a friendlier alias in **Settings** |
| SSO region | the region where you enabled IAM Identity Center | shown at the top right of the IAM Identity Center console, and under **Settings** |
| SSO registration scopes | press Enter to accept the default | none needed |
| *(browser opens)* | sign in as your user and approve the request. Then choose the **fleet account** and `AdministratorAccess` for `fleet`, or the **management account** and `IoTFleetOrgAdministrator` for `fleet-org` | your invitation email set the password and MFA |
| CLI default client Region | the region to deploy the fleet into, for example `us-east-1`. This is separate from the SSO region. Keep it the same as `AWS_REGION` in `workstation/env.sh` (step 3, default `us-east-1`) | you choose it |
| CLI default output format | `json` | you choose it |

```bash
workstation/2_configure_credentials.sh          # aprs: the fleet account
workstation/2_configure_credentials.sh --org    # fleet-org: the management account
```

The session lasts as long as the permission set's session duration. When a later command fails with `Token has expired`, run `aws sso login --profile fleet` (or `--profile fleet-org`).

**Running on a VM, VDI, or over SSH (no local browser):** The normal flow opens a browser and waits for a `localhost` callback that the browser can't deliver when the CLI is running on a remote machine. Add `--use-device-code` to the script:

```bash
workstation/2_configure_credentials.sh --use-device-code
workstation/2_configure_credentials.sh --org --use-device-code
```

The script passes `--use-device-code` to `aws configure sso` (or to `aws sso login` if the profile already exists), which uses the RFC 8628 device authorization flow. The CLI prints a URL and a short code. Open the URL in a browser on any machine, enter the code and approve, and the CLI on your workstation completes. No `localhost` callback is involved.

For subsequent re-logins on a VM/VDI/SSH session:

```bash
aws sso login --profile fleet --use-device-code
```

### Step 3: `workstation/3_create_folder-n-environment.sh`

- **Does:** creates the working folders in `workstation/` (`iam/`, `iot/`, `releases/`, `build/`, and `ssh/` with mode 0700) and writes `workstation/env.sh`, which holds the resource names every later script uses: the `fleet` profile, the region (default `us-east-1`), your account ID (looked up with `aws sts get-caller-identity`), the two bucket names (`iot-fleet-data-<account>` and `iot-fleet-artifacts-<account>`), the token-exchange role and alias names, and the device policy name. An existing `workstation/env.sh` is kept unless you pass `--force`.
- **Asks:** nothing. To use a region other than `us-east-1`, run `export AWS_REGION=<region>` before this script, or edit `workstation/env.sh`.
- **Changes in AWS:** nothing (read-only identity and Organization lookups).
- **Refuses** if the `fleet` profile signs in to the Organization's management account, or to an account that isn't in an Organization. Re-run step 2 and choose the fleet account. Steps 3 and 9 both check this.
- **Note:** `workstation/env.sh` is not committed to Git, because it contains your account ID.

### Organization controls: `workstation/setup-org.sh --alert-email <address>`

Run it now, after step 3 and before step 4. It needs both profiles signed in: `fleet` (the fleet account, through `workstation/env.sh`) and `fleet-org` (the management account). Every change it makes is in the **management account**; it only reads `workstation/env.sh` to learn the fleet account. Don't `export AWS_PROFILE=fleet-org`: it refuses, because `workstation/env.sh` must resolve the fleet account through `fleet`.

- **Checks first, and stops before changing anything if one fails:** `fleet-org` is the Organization's management account; the fleet account is an active member of it and isn't the management account; IAM Identity Center has the groups `IoTFleetAdmins`, `IoTFleetApprovers`, `IoTFleetOperators` and `IoTFleetBreakGlass`.
- **Permission sets** in IAM Identity Center, each assigned to its group **on the fleet account**:

  | Permission set | Group | Session | Allows |
  |---|---|---|---|
  | `IoTFleetReadOnly` | `IoTFleetOperators` | 8 hours | viewing fleet things, rings, certificates, deployments, core devices, the `/aws/greengrass/*` logs, every service's data (its data prefix in the data bucket) and CloudTrail event history |
  | `IoTFleetBreakGlass` | `IoTFleetBreakGlass` | 1 hour | setting certificates INACTIVE or REVOKED, cancelling deployments, closing tunnels, disabling the station's Roles Anywhere trust anchor or detaching its EC2 instance profile |

  Neither can deploy, publish components, issue certificates, open tunnels, or change IAM or policies. One limit: IAM can't restrict `iot:UpdateCertificate` to INACTIVE or REVOKED, so break-glass could also reactivate an INACTIVE certificate. Every break-glass session sends an alert. The policies are generated from `workstation/env.sh` into `workstation/build/policies/access-readonly.json` and `access-breakglass.json`. You can read them offline with `mgt-station/ops/policy.sh render`.
- **Service control policy `IoTFleetGuardrails`**, attached to the fleet account only (it turns on SCPs in the Organization first if they're off). Generated into `workstation/build/policies/fleet-scp.json`:
  - **only `IoTFleetStationRole`** may create deployments or component versions, issue certificates from a CSR, attach IoT policies or thing principals, add things to rings, create jobs, or open tunnels. Administrators can't either, which is the point: the only way to deploy to, enroll or tunnel into the devices is through `iotctl` on the management station. The other ways to get a working device certificate (creating or registering certificates, the older policy-attach call, bulk and fleet provisioning) and taking over an open tunnel are denied to everyone; the station doesn't use them.
  - It doesn't cover what an administrator legitimately changes in steps 5 and 6: the device role, its role alias and the device IoT policy. An administrator session can still widen what devices may do in AWS, but not run code on them.
  - **only an `AdministratorAccess` session** may stop or change `iot-fleet-account-trail`, the `iot-fleet-access-*` rules or the `iot-fleet-access-alerts` topic in the fleet account.
  - the fleet account **can't leave the Organization** (which would shed the policy).

  Stop actions (deactivating certificates, cancelling deployments, closing tunnels, disabling the station's access) aren't denied, so break-glass works with or without the management station.
- **CloudTrail:** an **organization trail** `iot-fleet-org-trail`, writing to a new private, encrypted bucket `iot-fleet-org-cloudtrail-<management account>`, with log file validation. It records every account in the Organization, including the fleet and TEAM accounts, and member accounts can't stop it. It turns on CloudTrail's trusted access in Organizations for this. An existing logging multi-region trail in the management account is used instead.
- **Alerts** in the management account: an SNS topic `iot-fleet-access-alerts` with an email subscription, and four EventBridge rules:

  | Rule | Fires on |
  |---|---|
  | `iot-fleet-access-identity-center` | assignments created or deleted, permission sets created, changed or deleted, group membership changes (made from the management account) |
  | `iot-fleet-access-organization` | service control policies created, changed, attached or detached; SCPs turned off; delegated administrators registered or removed; accounts moved or removed |
  | `iot-fleet-access-elevated-session` | anyone starting an `IoTFleetOrgAdministrator` session in the management account |
  | `iot-fleet-access-root` | any root user API call or console sign-in in the management account |

  AWS records these events in different regions, so the topic and rules are created in `us-east-1`, the Identity Center region and the fleet region (once each, if they're the same).
- **Reports:** how `AdministratorAccess` is assigned on the fleet account (warning if it's assigned directly to a user), a warning if it's assigned on the management account, and whether TEAM's account is registered as Identity Center's delegated administrator yet (it's done in Part 4).
- **Asks:** nothing. Afterwards, **confirm the subscription email** AWS sends to that address, one per region. Until you do, no alerts arrive.
- **Options:** `--profile <name>` if your management-account profile isn't `fleet-org`. `--fleet-account <id>` names the fleet account directly, so the `fleet` profile isn't used: needed when you re-run it after Part 4 without fleet-account access. It reads the Identity Center region from that profile; set `IDC_REGION=<region>` to override.
- **Re-running:** safe. Existing objects are kept and the policies are applied again. Re-running sends Identity Center and Organization alerts, because the policies are written again. That's expected, and it's a useful test that alerts arrive.

### Step 4: `workstation/4_create_s3-buckets-n-policy.sh`

- **Does:** creates the two S3 buckets (or keeps them if they exist) and applies the same settings to both: all public access blocked, default encryption (SSE-S3, AES-256), versioning on, and a bucket policy that refuses non-HTTPS requests. The artifact bucket also denies writes from the device role. The data bucket gets a lifecycle rule for all service data: objects move to Glacier Instant Retrieval after 90 days and are kept, and overwritten versions expire after 30 days. It then reads every setting back and fails if any is missing.
- **Asks:** nothing. `workstation/4_create_s3-buckets-n-policy.sh --verify` only checks the settings and changes nothing.
- **Creates in AWS:** two S3 buckets, their bucket policies and lifecycle rule.

### Step 5: `workstation/5_create-token-exchange-role-n-alias.sh`

- **Does:** creates the IAM role `GreengrassV2TokenExchangeRole`, which the devices use to obtain short-lived AWS credentials from their certificates. Its inline policy `IoTFleetTESScoped` is the complete list of what device software can do in AWS: read fleet component artifacts only, upload only under its own `<prefix>/thing=<thing>/` for each service `DATA_PREFIX` in `mgt-station/services/`, and write only its own Greengrass log streams. Re-run it after adding a service that uploads data. It then creates the IoT role alias `GreengrassV2TokenExchangeRoleAlias` (credentials last 1 hour), which is the name devices use to ask for that role.
- **Asks:** nothing.
- **Creates in AWS:** one IAM role with one inline policy, and one IoT role alias.

### Step 6: `workstation/6_create_iot-core-device-policy.sh`

- **Does:** creates the IoT policy `IoTFleetCoreDevicePolicy`, which is attached to each device's own certificate when it enrolls. Every permission is bound to the thing that certificate is attached to, so a device can connect, publish and subscribe only as itself, receive only its own secure-tunnel notifications, and use only the fleet role alias. If the policy exists and differs, it adds a new default version and prunes the oldest non-default version when the limit of 5 is reached.
- **Asks:** nothing.
- **Creates in AWS:** one IoT policy. It is attached to nothing yet.

### Step 7: `workstation/7_create_iot-deployment-groups.sh`

- **Does:** creates the IoT thing groups used as deployment rings, two for each service in the registry (`mgt-station/services/`).
  - Base gets `Base-Canary` and `Base-Prod`; APRS gets `APRS-Canary` and `APRS-Prod`.
  - Every device belongs to exactly one Base ring, plus exactly one service ring: a device runs one service.
  - Existing groups are left unchanged.
  - Re-run it after adding a service ([APP-MANAGEMENT.md](APP-MANAGEMENT.md#adding-a-service)).
- **Asks:** nothing.
- **Creates in AWS:** empty thing groups, tagged `fleet=iot-fleet`.

### Step 8: `workstation/8_create_station-role.sh ec2` or `workstation/8_create_station-role.sh rolesanywhere ca.pem`

- **Does:** creates the IAM role `IoTFleetStationRole` with the least-privilege policy `workstation/build/policies/station.json` (no IAM access, no policy authoring, and SSH tunnels to `edge-*` only). It then lets the management station obtain short-lived credentials for that role. Which form you run depends on where the management station lives:
  - **`ec2`:** creates the instance profile `IoTFleetStationProfile`. Afterwards, attach it to the management station's EC2 instance, with IMDSv2 required (the script prints a reminder).
  - **`rolesanywhere ca.pem`:** for an on-premises VM. `ca.pem` stands for the path to the management station's CA certificate file; type the real path, without angle brackets (bash treats `<` as a redirect). The script checks that the file is a CA certificate, creates the IAM Roles Anywhere trust anchor `iot-fleet-station` from it, and creates the profile `iot-fleet-station`. It then prints three lines, `RA_TRUST_ANCHOR_ARN`, `RA_PROFILE_ARN` and `RA_ROLE_ARN`, which you put into `station.env` on the management station. **Run this only in S6**, after the management station is installed, because the CA certificate comes from the management station.
- **Asks:** nothing. It takes the CA certificate path as an argument, not as a prompt.
- **Creates in AWS:** one IAM role with one inline policy, plus either an instance profile or a trust anchor and profile. No access keys are created.

### Step 9: `workstation/9_create_access-controls.sh --alert-email <address>`

- **Does:** sets up, in the **fleet account**, the alerts that make any elevated session there visible. Who may sign in, and with what, was set by `workstation/setup-org.sh`.
  - **CloudTrail:** EventBridge only sees API calls while a trail records them. The organization trail from `workstation/setup-org.sh` covers the fleet account, and the script uses it. Without it, an existing logging multi-region trail is used, or the script creates `iot-fleet-account-trail`, writing to a new private, encrypted bucket `iot-fleet-cloudtrail-<account>`, with log file validation.
  - **Alerts:** an SNS topic `iot-fleet-access-alerts` with an email subscription, and two EventBridge rules:

    | Rule | Fires on |
    |---|---|
    | `iot-fleet-access-elevated-session` | anyone starting an `AdministratorAccess` session (granted through TEAM, or the standing assignment during the setup) or an `IoTFleetBreakGlass` session in the fleet account |
    | `iot-fleet-access-root` | any root user API call or console sign-in in the fleet account |

    These are created in `us-east-1` and the fleet region (once, if they're the same).
- **Asks:** nothing. It takes the alert address as an argument. Afterwards, **confirm the subscription email** AWS sends to that address, one per region. This is a different topic from the management account's, so it sends its own.
- **Refuses** to run in the management account or in an account outside an Organization.
- **Creates in AWS:** SNS topics and EventBridge rules, and a trail and bucket only if no trail covers the account. The service control policy lets only an `AdministratorAccess` session change these afterwards.
- **Re-running:** safe.

### Check the result

Run `workstation/lib/policy.sh render` to write every policy this part uses, including the two permission-set policies and the service control policy, to `workstation/build/policies/` and read them offline. It needs no AWS access. `workstation/4_create_s3-buckets-n-policy.sh --verify` re-checks the bucket settings in AWS without changing anything.

---

## Part 3: Management Station Setup

Do these steps in order. Each one says which machine it runs on: the **workstation** or the **management station**. The management station is not a development machine: **never install compilers, `cmake`, `-dev` packages or other build tools on it.**

### Management station requirements

- **Host:** a dedicated Ubuntu 24.04 (or Debian 13) server or VM, either an EC2 instance or an on-premises VM. A fresh install is best: `install.sh` sets it up from scratch.
- **Network:**
  - outbound HTTPS to AWS
  - reachable by the edge devices, at first boot and afterwards, on TCP 443, 8443, 8883 and 8884 and UDP 53 and 123. Restrict these to the device networks (`EDGE_NETWORKS`) in your firewall or security group
  - reachable from the workstation by SSH
- **Software `install.sh` installs from the repository** (all prebuilt, nothing compiled here):
  - AWS IoT [`localproxy`](https://github.com/aws-samples/aws-iot-securetunneling-localproxy) in `/usr/local/bin`, installed automatically by `install.sh` from `mgt-station/bin/localproxy` in the repository (prebuilt for Ubuntu 24.04 x86-64)
  - for an on-premises VM only: [`aws_signing_helper`](https://docs.aws.amazon.com/rolesanywhere/latest/userguide/credential-helper.html) in `/usr/local/bin`, installed automatically by `install.sh` from `mgt-station/bin/aws_signing_helper` in the repository (prebuilt for Ubuntu 24.04 x86-64)
- **Software `install.sh` installs for you:** AWS CLI v2 (the official installer, if `aws` is missing), mosquitto, nginx (stream module), dnsmasq, chrony and python3-paho-mqtt.
- **Package updates for the devices:** the station serves none. Devices reach no package archive, directly or through the station; their packages change only through HostUpdate change sets.

### S1. Prepare the host and SSH access (management station host, then workstation)

You set up the management station from the workstation over SSH.

1. Install Ubuntu Server 24.04 on the management station host and create your own administrator account with `sudo` rights (the installer's first user is fine).
2. On the workstation, create an SSH key if you don't have one, and copy it to the management station:

   ```bash
   ssh-keygen -t ed25519                      # press Enter to accept the default file; set a passphrase
   ssh-copy-id <you>@<management-station>     # asks for your password on the management station once
   ssh <you>@<management-station>             # should now log in without a password
   ```

### S3. Get the repository (management station)

**Get this repository** onto the management station (`git clone <repo-url> aprs-fleet`, then `cd aprs-fleet`). Every later command on the management station runs from this checkout. Install nothing else by hand: `install.sh` (S5) installs AWS CLI v2 and the other tools. Don't run the scripts in `workstation/` here.

### S4. Create `station.env` (management station)

In the checkout: `cp mgt-station/station.env.example station.env`, then edit it. The example's values (account `111122223333`, `iot-mgmt.example.net`, `192.0.2.x`) are placeholders and must all be replaced. The file holds no secrets. `install.sh` refuses it if it contains AWS access keys or a `EDGE_NETWORKS` of `0.0.0.0/0`.

Keep this file in the checkout: it is the master copy. `install.sh` copies it to `/etc/iot-fleet/station.env` on every run, so make later changes here and re-run `install.sh`.

| Setting | Value | Where to get it |
|---|---|---|
| `AWS_REGION`, `ACCOUNT_ID`, `DATA_BUCKET`, `ART_BUCKET`, `TES_ROLE`, `TES_ALIAS`, `DEVICE_POLICY` | the same values as in `workstation/env.sh` | `workstation/env.sh` on the administrator's workstation (written by step 3). Copy those lines; do not copy `workstation/env.sh` itself, which also holds your SSO profile |
| `STATION_HOST` | the management station's own name (or IP), used in its certificates and by administrators. Devices do not use it | your network |
| `STATION_EDGE_IP` | the management station's own address on the edge device network. Devices reach the station only by this IP (it is built into the image); DNS, NTP, enrollment and the TLS pass-through listen here | your network (`ip addr` on the management station) |
| `DEVICE_EXTRA_BUCKETS` (optional) | AWS-owned S3 buckets Greengrass downloads AWS-provided component artifacts from, comma-separated. Leave unset at first; the lab shows the names ([TESTING.md](TESTING.md)) | the SNI log after the first Base deployment |
| `EDGE_NETWORKS` | the networks the edge devices connect from, as comma-separated CIDRs, never `0.0.0.0/0` | your network |
| `STATION_ENROLL_PORT` | `8884`, unless you have a reason to change it | leave as is |
| `CRED_MODE` | `ec2` if the management station is an EC2 instance, `rolesanywhere` if it is an on-premises VM | where it runs; it must match the step 8 form you use |
| `RA_TRUST_ANCHOR_ARN`, `RA_PROFILE_ARN`, `RA_ROLE_ARN` | Roles Anywhere only. **Leave them out of the first run** | printed by step 8 in S6 |
| `SUDO_NOPASSWD` | `0` (default) means administrators type their password for `sudo`; `1` skips it | your policy |

The IoT endpoints are not set here. `iotctl endpoints` looks them up and records them in S7.

### S5. Run the installer (management station)

```bash
sudo mgt-station/install.sh --env station.env
```

- **`CRED_MODE=ec2`:** this run is complete. Make sure the instance profile from step 8 is attached to the instance, then go to S7.
- **`CRED_MODE=rolesanywhere`:** this first run installs everything and creates the management station's Roles Anywhere CA (`/etc/iot-fleet/rolesanywhere-ca.pem`). It ends with a warning that AWS access is not configured yet. That is expected; continue with S6.

The installer also creates the management station's CAs (keys in `/etc/iot-fleet/private`, root only), publishes the public files that Pi images need in `/etc/iot-fleet/public/` (for the workstation to copy; the station builds no images), issues its certificates, and turns on `iot-fleet-renew-certs.timer`, which renews them automatically before they expire ([DEVICE-MANAGEMENT.md](DEVICE-MANAGEMENT.md#certificates-on-the-management-station)).

Re-running `install.sh` is always safe. It keeps the CAs, keys, tokens and state.

### S6. Roles Anywhere handoff (workstation, then management station; `rolesanywhere` only)

Step 8 was deferred until now because it needs the CA that S5 created. Only the public CA certificate and three ARNs cross between the machines; no secrets do.

1. **Workstation:** fetch the CA certificate and run step 8. The file is public (mode 0644), so no `sudo` is needed. `ssh … sudo cat` does not work here, because `sudo` cannot ask for a password without a terminal.

   ```bash
   scp <you>@<management-station>:/etc/iot-fleet/rolesanywhere-ca.pem ca.pem
   workstation/8_create_station-role.sh rolesanywhere ca.pem     # prints RA_TRUST_ANCHOR_ARN, RA_PROFILE_ARN, RA_ROLE_ARN
   ```
2. **Management station:** add the three printed `RA_*` lines to `station.env`, then run the installer again:

   ```bash
   sudo mgt-station/install.sh --env station.env
   ```
   This run writes the AWS configuration for the `iot-fleet` service account and finishes without the warning.

### S7. Add administrators and record the IoT endpoints (management station)

```bash
sudo usermod -aG iot-management alice          # root: each administrator, with their own account
# alice logs out and back in (group membership applies to new logins), then:
iotctl endpoints                               # as alice: looks up and records the IoT endpoints
```

`iotctl endpoints` is the first command that uses AWS from the management station, so it also proves the credentials work: the instance profile for `ec2`, or Roles Anywhere after S6.

Adding and removing administrators later is covered in [DEVICE-MANAGEMENT.md](DEVICE-MANAGEMENT.md#administrators).

## Part 4: Lock Down Administrator Access

Do this once the management station works, after S7 (and S6 for Roles Anywhere). Day-to-day work happens through `iotctl` on the management station, which never uses Identity Center. Administrator access to the fleet account then comes only through **TEAM**: a member of `IoTFleetAdmins` asks for `AdministratorAccess` for a stated time and reason, a member of `IoTFleetApprovers` approves, and TEAM creates the assignment and removes it when the time is up. Nobody needs the root user for it.

TEAM is an open-source AWS sample, not a managed AWS service: you deploy it, and you keep it updated. Its documentation is the reference for deploying and running it. This part only says what to choose for this fleet.

### Deploy TEAM

Follow TEAM's own guide, in order: [Prerequisites](https://aws-samples.github.io/iam-identity-center-team/docs/deployment/prerequisites.html), then [Deployment process](https://aws-samples.github.io/iam-identity-center-team/docs/deployment/deployment_process.html). For this fleet:

- **Deploy into the TEAM account** (`aprs-team`), never the management account or the fleet account. TEAM's prerequisites register it as the delegated administrator for IAM Identity Center, CloudTrail Lake and account management, and create an organization event data store in it. These registrations are made from the management account, with your `IoTFleetOrgAdministrator` access. Registering a delegated administrator through Organizations raises an `iot-fleet-access-organization` alert; whether every registration path is logged as that event is on the [live-validation list](TESTING.md#behavior-that-needs-live-validation).
- **Groups:** give `TEAMAdmins` and `TEAMAuditors` from the step 2 prerequisites when TEAM's deployment asks for its admin and auditor groups.
- **CLI profiles:** TEAM's deployment uses its own profiles for the management account and the TEAM account. `fleet-org` works for the management account. Add one for the TEAM account the same way (`aws configure sso`), choosing the TEAM account.
- Afterwards, `workstation/setup-org.sh` reports the TEAM account as Identity Center's delegated administrator when you re-run it.

### Set who may request and who approves

Sign in to TEAM as a member of `TEAMAdmins` and follow TEAM's [administrator guide](https://aws-samples.github.io/iam-identity-center-team/docs/guides/admin.html):

- **Eligibility policy:** Entity type **Group**, `IoTFleetAdmins`; Accounts: **the fleet account** only; Permissions: **AdministratorAccess**; Max duration: as short as your changes need (for example 2 hours); Approval required: **yes**.
- **Approver policy:** Entity type **Account**, the fleet account; Approver Groups: **`IoTFleetApprovers`**.

Don't make anyone eligible for the management account: TEAM can't grant it. Leave `IoTFleetReadOnly` and `IoTFleetBreakGlass` as standing assignments. Break-glass must work when nobody is around to approve.

### Test a request end to end

Before removing the standing assignment, while you can still fix things:

1. As a member of `IoTFleetAdmins`, request `AdministratorAccess` on the fleet account for a short time.
2. As a member of `IoTFleetApprovers`, approve it.
3. When TEAM shows the request as active, sign in through the AWS access portal and check that `AdministratorAccess` on the fleet account works. An `iot-fleet-access-elevated-session` alert arrives from the fleet account.
4. End the session early in TEAM, or wait for it to expire, and check that the assignment is gone from the access portal.

### Remove the standing assignment

1. **Lower the administrator session to 1 hour:** in the IAM Identity Center console (management account), go to **Permission sets → AdministratorAccess → Edit** and set the session duration to 1 hour.
2. Go to **AWS accounts**, select the **fleet account**, and open **Assigned users and groups**. Select the **`IoTFleetAdmins`** group with **AdministratorAccess**, and choose **Remove access**. Keep the permission set itself: TEAM grants it.
3. **Check:**
   - An alert email (`DeleteAccountAssignment`) arrives within a few minutes.
   - In the AWS access portal, `AdministratorAccess` on the fleet account is gone. Operators see only `IoTFleetReadOnly`, break-glass users only `IoTFleetBreakGlass`.
   - `iotctl endpoints` on the management station still works.

From now on, the bootstrap scripts on the workstation fail with an access error unless you have an active TEAM request. That's expected.

### The management account

TEAM can't grant access to the management account, so `IoTFleetOrgAdministrator` stays a standing assignment for the small `IoTFleetOrgAdmins` group. It's needed only for Organization-level changes: running `workstation/setup-org.sh` again, editing the service control policy, TEAM's deployment and updates, and new accounts. Keep that group to one or two people, keep its sessions at 1 hour, and keep fleet work out of it. It isn't assigned on the fleet account, but because Identity Center lives in the management account, its holders *could* assign themselves fleet access, bypassing TEAM's approval. They can't hide it: the assignment sends an `iot-fleet-access-identity-center` alert, the session in the fleet account sends an `iot-fleet-access-elevated-session` alert, and the organization trail records both. Every `IoTFleetOrgAdministrator` session and Organization policy change sends an alert too. The root user isn't part of any routine procedure.

### When you need administrator access again

- **Fleet account** (steps 4–9 again when an update changes a policy; step 8 for a new or replaced Roles Anywhere CA, or a second management station; undoing a break-glass action): request `AdministratorAccess` in TEAM, get it approved, then on the workstation run `aws sso login --profile fleet` (add `--use-device-code` without a local browser) and make the change. End the request in TEAM when you're done.
- **Organization** (`workstation/setup-org.sh`, the service control policy, TEAM itself): a member of `IoTFleetOrgAdmins`, with `aws sso login --profile fleet-org`. Re-run the script as `workstation/setup-org.sh --alert-email <address> --fleet-account <fleet account id>`, because you hold no fleet-account access.

Even with `AdministratorAccess`, the service control policy stops anyone but the management station from deploying or issuing device certificates. Fleet operations always go through `iotctl`.

Expect alert emails for each session and each assignment change. Alerts you *didn't* expect are the ones to investigate.

### Break-glass, when the management station is down

Members of `IoTFleetBreakGlass` sign in to the AWS access portal and choose `IoTFleetBreakGlass`. Each session sends an alert and lasts at most 1 hour. They can:
- deactivate or revoke a device certificate (IoT Core → Security → Certificates)
- cancel a deployment (IoT Greengrass → Deployments)
- close a tunnel
- cut off the management station's AWS access: disable the Roles Anywhere trust anchor `iot-fleet-station`, or detach `IoTFleetStationProfile` from its EC2 instance

Nothing in break-glass can deploy, issue or grant anything, and the service control policy doesn't block these stop actions. Undoing a break-glass action, such as re-enabling the trust anchor, needs administrator access through TEAM ([above](#when-you-need-administrator-access-again)).

---

## What next

The management station is ready. In this order:

1. **Build an image and enroll your first Pi** into `Base-Canary`: [DEVICE-SETUP.md](DEVICE-SETUP.md).
2. **Publish and deploy your first releases** to the canary rings, Base first: [APP-MANAGEMENT.md](APP-MANAGEMENT.md#your-first-releases). A device enrolled before any deployment exists simply waits, and picks up its rings' deployments as soon as there are some, so either order works.

## Troubleshooting

| Symptom | Check |
|---|---|
| `Token has expired` from an AWS setup script | Your Identity Center session ended. Run `aws sso login --profile fleet`, then re-run the script |
| `this is an AWS bootstrap step: run it on the administrator workstation` | You ran a `1_…sh`–`8_…sh` script on the management station. Run it on the workstation |
| `install.sh` warns that Roles Anywhere ARNs are not set | Expected on the first run with `CRED_MODE=rolesanywhere`. Continue with S6 |
| `iotctl: … is not a member of iot-management` | `id` shows your groups. Log out and in after being added |
| `iotctl: refusing to run with stored AWS keys` | Remove the key files from `/var/lib/iot-fleet/.aws`. The management station uses its instance profile or Roles Anywhere |
| Step 3 or 9: `is the Organization's management account` | The `fleet` profile signs in to the management account. Re-run `workstation/2_configure_credentials.sh` (delete the `fleet` profile from `~/.aws/config` first) and choose the fleet account, then re-run `workstation/3_create_folder-n-environment.sh`. `workstation/env.sh` looks the account up each time it's sourced, so it needn't be regenerated |
| Step 3 or 9: `is not in an AWS Organization` | Create the Organization and the fleet member account first ([step 2 prerequisites](#step-2-workstation2_configure_credentialssh-then-workstation2_configure_credentialssh---org)) |
| `workstation/setup-org.sh`: `Identity Center group(s) missing` | Create the groups with exactly those names in the IAM Identity Center console ([step 2 prerequisites](#step-2-workstation2_configure_credentialssh-then-workstation2_configure_credentialssh---org)), then re-run |
| `workstation/setup-org.sh`: `cannot use the fleet-org profile` or `not the management account` | Run `workstation/2_configure_credentials.sh --org` and choose the management account with `IoTFleetOrgAdministrator` |
| `workstation/setup-org.sh`: `cannot tell the IAM Identity Center region` | Run it as `IDC_REGION=<region> workstation/setup-org.sh --alert-email <address>` |
| No alert emails arrive | Confirm the subscription email for each region and account (SNS sends one per topic). Re-running `workstation/setup-org.sh` should produce an Identity Center alert to test with |
| A bootstrap script fails with `AccessDenied` or `ForbiddenException` after Part 4 | Expected without an active TEAM request. See [When you need administrator access again](#when-you-need-administrator-access-again) |
| An administrator's deployment, certificate or tunnel call fails with an explicit deny from a service control policy | Expected: `IoTFleetGuardrails` lets only the management station do these. Use `iotctl` |
