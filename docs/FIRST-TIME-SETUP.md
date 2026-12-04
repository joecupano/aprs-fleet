# First-time setup

This document takes you from nothing to a working management station, connected to AWS and ready to enroll Raspberry Pis. Do it once. Work through the three parts in order; each step says which machine it runs on.

1. [Administrator Workstation Setup](#part-1-administrator-workstation-setup): prepare your own machine.
2. [AWS Services Setup](#part-2-aws-services-setup): create the fleet's resources in your AWS account.
3. [Management Station Setup](#part-3-management-station-setup): build the server that runs the fleet.

When you finish, continue with [What next](#what-next): [DEVICE-SETUP.md](DEVICE-SETUP.md) to build an image and enroll your first Pi, then [APP-MANAGEMENT.md](APP-MANAGEMENT.md) for your first software release.

## The three machines

| Machine | What it is | Who uses it | Holds |
|---|---|---|---|
| **Administrator workstation** | your own Ubuntu laptop, desktop or VM | the person setting up AWS and the management station | your personal AWS sign-in (short-lived), build tools, a checkout of this repository |
| **Management station** | a dedicated Ubuntu 24.04 server or VM (EC2 or on-premises) | administrators, through `iotctl` only | the fleet's secrets and its AWS role. No build tools, no personal AWS credentials |
| **Raspberry Pi receivers** | the APRS receivers in the field | nobody logs in directly | each Pi's own private key, created on the Pi |

## Order at a glance

Each row finishes before the next starts.

| Step | Where | What |
|---|---|---|
| Part 1 | workstation | install tools, clone the repository |
| Part 2, steps 1–7 | workstation | create the AWS resources |
| Part 2, step 8 | workstation | **EC2 management station only**, now. For an on-premises VM it runs in S6 |
| S1 | management station host, workstation | install Ubuntu Server 24.04, set up SSH from the workstation |
| S2 | workstation | build `localproxy` |
| S3 | management station | clone the repository; install the AWS CLI, `localproxy` and, for Roles Anywhere, `aws_signing_helper` |
| S4 | management station | create `station.env` |
| S5 | management station | `sudo station/install.sh --env station.env` |
| S6 | workstation, then management station | Roles Anywhere only: step 8 with the management station's CA, add the `RA_*` lines, run `install.sh` again |
| S7 | management station | add administrators, `iotctl endpoints` |

---

## Part 1: Administrator Workstation Setup

### What the workstation is for

The workstation is where you **prepare** things: you set up AWS, compile software, build SD-card images and set up the management station over SSH. It is the only machine that ever holds administrator-level AWS credentials, and only for the one-time AWS setup. Once the management station is running, day-to-day fleet work happens on the management station, not here.

| Function | When | Where documented |
|---|---|---|
| Sign in to AWS as an administrator and create the fleet's AWS resources (S3 buckets, IAM roles, IoT policy and groups) | once, at the start | [Part 2](#part-2-aws-services-setup) |
| Compile `localproxy` (the AWS Secure Tunneling client) for the management station, which has no compilers | once, and again when you upgrade `localproxy` | [S2](#s2-build-localproxy-workstation) |
| Connect over SSH to a fresh Ubuntu 24.04 server or VM and turn it into the management station: copy files to it and run the installer there | once per management station | [Part 3](#part-3-management-station-setup) |
| Roles Anywhere only: fetch the management station's public CA certificate and register it in AWS | once per management station | [S6](#s6-roles-anywhere-handoff-workstation-then-management-station-rolesanywhere-only) |
| Build Pi SD-card images: flash a build Pi with Raspberry Pi Imager, or run the optional pi-gen build in Docker | when the Pi baseline or Greengrass changes | [DEVICE-SETUP.md](DEVICE-SETUP.md) |
| Flash each receiver's SD card and write its one-time enrollment token onto it (`workstation/write-token.sh`, `workstation/write-tokens.sh`) | for each new Pi | [DEVICE-SETUP.md](DEVICE-SETUP.md) |
| Edit and test this repository's code (`tests/run.sh`) before the management station picks it up | whenever you change code | [TESTING.md](TESTING.md) |

**What the workstation never does:**

- It never connects to a Pi. Pis accept connections only from the management station.
- It never runs `iotctl` or holds fleet secrets (the management station's keys, enrollment tokens or device certificates).
- It is never the management station itself. Keep the two machines separate so your personal administrator credentials and the build tools never sit next to the fleet's secrets.

### Workstation requirements

- **Operating system:** Ubuntu 24.04 (desktop, server, a VM, or WSL2 on Windows). Other recent Debian-based systems usually work, but the commands here are tested on Ubuntu 24.04.
- **CPU architecture:** `localproxy` must be compiled for the **same CPU architecture and Ubuntu release as the management station**, because it uses the system's shared libraries. Run `uname -m` on both machines: `x86_64` and `aarch64` are different. If they differ, build `localproxy` in a throwaway Ubuntu 24.04 VM or container with the management station's architecture.
- **Network:** internet access (AWS, GitHub, Ubuntu package mirrors) and SSH access to the management station. The workstation does not need to be on the Pi network.
- **A web browser** for the AWS sign-in (IAM Identity Center opens a browser page to approve the login).

### Install the software

Grouped by what it is for. Install only the groups you need.

| For | Install | Notes |
|---|---|---|
| Everything (base tools) | `sudo apt install -y git curl unzip openssl python3 openssh-client` | Most are already on Ubuntu. Used by the AWS setup scripts and `tests/run.sh` |
| AWS setup | AWS CLI v2: `./1_install_aws-cli.sh`, run from the checkout in [Part 2, step 1](#step-1-1_install_aws-clish) | The script downloads the official installer from AWS. Do not use the Ubuntu `awscli` package, which is version 1 |
| Building `localproxy` | `sudo apt install -y build-essential cmake libssl-dev zlib1g-dev` | Compilers and `-dev` packages belong here, never on the management station |
| pi-gen image build (optional) | `sudo apt install -y docker.io qemu-user-static binfmt-support`, then `sudo usermod -aG docker $USER` and log out and back in | `qemu-user-static` lets an `x86_64` workstation build the 64-bit ARM image. Not needed on an `aarch64` workstation |
| Writing SD cards | [Raspberry Pi Imager](https://www.raspberrypi.com/software/) (`sudo snap install rpi-imager`) and an SD-card reader | For the build Pi and for each receiver's card |

**WSL2 note:** WSL2 works for the AWS setup, the `localproxy` build (when the management station is `x86_64`) and pi-gen (with Docker running inside WSL2 or Docker Desktop). WSL2 cannot see SD-card readers by default, so run Raspberry Pi Imager on Windows instead.

### Get the repository

Clone the repository on the workstation. The management station gets its own checkout later, in S3.

```bash
git clone <repo-url> aprs-fleet && cd aprs-fleet
tests/run.sh                     # all local checks; no AWS, network or Pi needed
```

Every script the documentation invokes is committed executable (Git mode `100755`). On a filesystem that drops executable bits, run scripts with `bash <script>`.

### What passes between the workstation and the management station

Only these items. The enrollment tokens are the only secrets, and they travel only by copy and paste, never in a file:

| Item | Direction | Why |
|---|---|---|
| `localproxy` binary | workstation → management station | the management station has no compilers (S3) |
| AWS names from `env.sh` (region, account ID, bucket names, role names) | workstation → management station | typed into `station.env` (S4) |
| `rolesanywhere-ca.pem` | management station → workstation | Roles Anywhere only. This is a CA *certificate*: a public file that lets AWS check the management station's identity. Its private key never leaves the management station (S6) |
| `RA_TRUST_ANCHOR_ARN`, `RA_PROFILE_ARN`, `RA_ROLE_ARN` | workstation → management station | Roles Anywhere only. These are AWS resource names, not passwords (S6) |
| `aprs-image-bundle.tar` | management station → workstation | input to the image build ([DEVICE-SETUP.md](DEVICE-SETUP.md)). It holds only public keys and certificates |
| enrollment tokens | management station → workstation | **secret**, one per SD card. Copied from the `iotctl token create` output and pasted into `workstation/write-token.sh` or `write-tokens.sh` ([DEVICE-SETUP.md](DEVICE-SETUP.md)) |

---

## Part 2: AWS Services Setup

The AWS setup, also called the bootstrap, is eight scripts, `1_…sh` to `8_…sh`, that create everything the fleet needs in your AWS account: storage buckets, permissions, the device policy and the deployment groups. You run them **once**, from the administrator workstation, signed in as an AWS administrator. Afterwards no person needs AWS credentials again: the management station and the Pis get their own short-lived credentials.

Read the security model below before you run the steps. Most of what this part creates exists to enforce it, and the step descriptions use its terms.

### Security model

#### Key ideas

You don't need to know PKI (public-key infrastructure) or AWS well to run this project, but these terms come up throughout.

**Keys and certificates (PKI):**

- **Key pair:** a *private key*, which is secret and stays on the machine that created it, plus a matching *public key*, which can be shared freely. A machine proves who it is by using its private key; anyone with the public key can check the proof. Nobody can work out the private key from the public key.
- **Certificate:** a public file that says "this public key belongs to this name", signed by a certificate authority. Certificates are not secret; the private key that goes with one is.
- **Certificate authority (CA):** a key pair whose only job is signing certificates. Trusting a CA means accepting every certificate it has signed. The CA's own certificate is public; its private key must be guarded, because whoever holds it can issue certificates.
- **Certificate signing request (CSR):** a request that carries a new public key to a CA, asking for a certificate. The private key is never part of it, so a machine can get a certificate without its private key ever leaving.
- **Trust anchor:** the CA certificate a party is configured to trust. A Pi, for example, ships with two built into its image.

**AWS:**

- **IAM role:** a named set of permissions with no password and no long-term key. A trusted person or machine *assumes* the role and receives temporary credentials that expire after minutes or hours. This project never uses *access keys*, the long-lived alternative that can leak and keep working.
- **Policy:** a JSON document listing what is allowed, on which resources. In this project, IAM policies attach to roles, IoT policies attach to device certificates, and bucket policies attach to S3 buckets. Everything not allowed is denied.
- **IAM Identity Center:** AWS's sign-in service for people, also called SSO. It gives you short-lived administrator credentials for this part (step 2).
- **IoT thing, thing group:** AWS IoT's record for one device, and a named group of them. The fleet uses two groups as deployment rings (step 7).
- **Role alias:** a name that lets a device exchange its certificate for temporary credentials for an IAM role (step 5).

#### Who proves what, and how

Every connection in the fleet starts with one side proving its identity to the other. The table shows each one and where its pieces come from.

| Who | Proves itself to | With | Gets permission from | Created in |
|---|---|---|---|---|
| You, the administrator doing this setup | AWS | Identity Center sign-in with MFA; credentials last at most 12 hours | the `AdministratorAccess` permission set | step 2 |
| Management station (EC2) | AWS | the EC2 instance profile: AWS hands the instance temporary credentials through its metadata service (IMDSv2) | `APRSFleetStationRole` | step 8 (`ec2`) |
| Management station (on-premises VM) | AWS | its own certificate, signed by its own Roles Anywhere CA; AWS trusts that CA as a trust anchor | `APRSFleetStationRole` | the CA in S5; the trust anchor in step 8 (`rolesanywhere`), run in S6 |
| Management station | Pis, during enrollment | its MQTT server certificate, signed by the *station CA*. Pis trust that CA because it is built into the image | — | S5; the image in [DEVICE-SETUP.md](DEVICE-SETUP.md) |
| Management station | Pis, for SSH | the `iot-manager` SSH key, whose public half is built into the image | — | S5; the image in [DEVICE-SETUP.md](DEVICE-SETUP.md) |
| Pi | management station, during enrollment | its one-time enrollment token | — | [DEVICE-SETUP.md](DEVICE-SETUP.md) |
| Pi | AWS | its device certificate, issued by AWS IoT from the Pi's CSR when an administrator approves it | the IoT policy `APRSCoreDevicePolicy`, and `GreengrassV2TokenExchangeRole` through the role alias (1-hour credentials) | steps 5 and 6; the certificate in [DEVICE-SETUP.md](DEVICE-SETUP.md) |
| AWS | Pi | AWS's own server certificates. The Pi trusts Amazon Root CA 1, built into the image | — | the image |

The station CA and the Roles Anywhere CA are two separate CAs, both on the management station. The station CA only vouches for the management station to the Pis. The Roles Anywhere CA only vouches for the management station to AWS. Neither CA signs device certificates; AWS IoT does that.

#### What each identity holds

| Identity | Where | Holds | Used for |
|---|---|---|---|
| Person (for example `alice`) | management station, own account | nothing secret | `iotctl` through `sudo -u iot-manager`; every command is logged with the name |
| `iot-manager` (management station service account) | `/var/lib/iot-fleet` (0700) | device SSH key, broker login, Roles Anywhere client key (if used), enrollment state | all AWS calls (short-lived role credentials) and all device sessions |
| root (management station) | `/etc/iot-fleet/private` (0700) | the station CA key and the Roles Anywhere CA key | signing the management station's own certificates, daily if due ([certificate renewal](DEVICE-MANAGEMENT.md#certificates-on-the-management-station)) |
| `APRSFleetStationRole` | AWS IAM | — | least-privilege fleet operations (`build/policies/station.json`) |
| Device certificate | Pi `/etc/greengrass/device.key` | private key generated on the Pi | AWS IoT Core, Greengrass, the device role (own S3 prefix) |
| `iot-manager` (Pi) | Pi | the management station's public key only | SSH from localhost (secure tunnel), `sudo` |
| Enrollment token | SD card boot partition, then Pi private state | one-time secret; the management station keeps only hashes | the first MQTT/TLS login to the management station |

#### Security notes

**Credentials**

- **No long-lived AWS keys anywhere.** People sign in through Identity Center for this setup only. The management station uses an EC2 instance profile or IAM Roles Anywhere, and Pis use 1-hour credentials from their certificates. `iotctl` refuses to run if any static key is configured.
- **Administrator credentials stay on the workstation.** The AWS setup scripts refuse to run on the management station, which only ever holds the least-privilege `APRSFleetStationRole`.

**Least privilege: what each step allows.** Each permission is as narrow as the job needs. You can read every policy offline with `ops/policy.sh render`.

| Resource | Allows only | Step |
|---|---|---|
| S3 data and artifact buckets | no public access, encryption at rest, versioning, HTTPS-only requests; devices cannot write to the artifact bucket | 4 |
| `GreengrassV2TokenExchangeRole` (devices' AWS role) | read fleet component artifacts; upload under the device's own `aprs/thing=<thing>/` prefix; write its own Greengrass log streams | 5 |
| `APRSCoreDevicePolicy` (IoT policy on each device certificate) | connect, publish and subscribe only as the thing the certificate belongs to; receive only its own tunnel notifications; use only the fleet role alias | 6 |
| `APRSFleetStationRole` (management station's AWS role) | fleet operations, with no IAM access, no policy authoring, and SSH tunnels to `aprs-pi-*` things only | 8 |

**Device identity and enrollment**

- **Each Pi's private key is made on the Pi and never leaves it.** It is an EC P-256 key, generated on first boot. The management station sees only the Pi's CSR and the finished, public certificate.
- **Enrollment needs two things:** a one-time, expiring token per SD card (the management station keeps only hashes), and a person approving the request in the management station's queue. A serial number or claimed ring alone authorizes nothing.
- **The image holds no per-device identity.** It contains no device keys, no certificates and no tokens, only public trust anchors and the management station's public SSH key, so a copied image is not a copied device.
- **Trust anchors on the Pi:** the station CA, for enrollment, and Amazon Root CA 1, for AWS, end to end. Both come from the image.

**Network**

- **The management station is each Pi's only peer.** The Pi drops all inbound traffic and sends traffic only to the management station, on TCP 443/8443/8883/8884 and UDP 53/123. The one exception is described in [DEVICE-SETUP.md](DEVICE-SETUP.md#network-at-first-boot).
- **The management station's DNS answers only AWS names and its own.** Its TLS pass-through accepts only the Pi networks and the allow-listed AWS hostnames.
- **The pass-through never decrypts.** It forwards the encrypted connection unchanged, so the management station can route AWS traffic and log the hostnames, but cannot read or forge it.

**Accounts**

- **On the Pi,** `iot-manager` is the only login account: key-only, the management station's key only, and from localhost only, which means only through a secure tunnel. The baseline locks every other login-capable account and reports a new one as drift.
- **On the management station,** people log in with their own accounts, and membership of the `iot-management` group lets them run `iotctl`. Every operational secret belongs to the `iot-manager` service account (`/var/lib/iot-fleet`, mode 0700). The two CA keys, which can create new identities, are root-only (`/etc/iot-fleet/private`).

**Software on the Pi**

- **Components never run as root.** Packages, udev rules and the log directory come from the host baseline, not from deployments.

### Before you start

- **Where:** on the administrator workstation, from its checkout of this repository, or in AWS CloudShell. Do **not** run the steps on the management station: it never holds administrator credentials, only the least-privilege `APRSFleetStationRole` that step 8 creates. The scripts refuse to run there.
- **What you need:** the workstation's base tools, the checkout, and a browser for the AWS sign-in in step 2. Nothing here touches a Pi.
- **Who:** someone who can sign in to the AWS account as an administrator, or who can set that up (step 2 explains how). After this part, no person needs AWS credentials.

**Order depends on where the management station runs.** Do steps 1 to 7 first in both cases. Step 8 then differs:
- **Management station on EC2:** run `./8_create_station-role.sh ec2` now, then continue to [Part 3](#part-3-management-station-setup).
- **Management station on an on-premises VM (Roles Anywhere):** do **not** run step 8 yet. It needs the management station's Roles Anywhere CA certificate, which the management station creates when it is installed. Continue with Part 3; step 8 runs in S6.

Only steps 1 and 2 are interactive. Steps 3 to 8 ask nothing: they read `env.sh` and your `aprs` SSO session, and they can be re-run safely. Each stops at the first error. Some print little on success, so check AWS or re-run to confirm.

### Step 1: `./1_install_aws-cli.sh`

- **Does:** downloads the official AWS CLI v2 installer for your CPU (x86_64 or aarch64) into a temporary folder, installs or updates it under `/usr/local`, prints `aws --version`, and deletes the temporary files. If `curl` or `unzip` is missing, it installs them with `apt-get` first.
- **Asks:** your `sudo` password (for the install, and for `apt-get` if a tool is missing). Nothing else.
- **Changes in AWS:** nothing. It does not need AWS credentials.

### Step 2: `./2_configure_credentials.sh`

- **Does:** runs `aws configure sso --profile aprs` to create a CLI profile named `aprs` that uses IAM Identity Center. It opens your browser for you to approve the login, then runs `aws sts get-caller-identity` to prove the credentials work. If the `aprs` profile already exists, it only logs in again (`aws sso login`).
- **Changes in AWS:** nothing. It only writes `~/.aws/config` and a short-lived token cache on your workstation.

**Prerequisite: IAM Identity Center must already be set up.** This script only signs in to an existing Identity Center. It does not create one, and it fails at the first prompt without a start URL. If you have never used IAM Identity Center in this AWS account, do the one-time setup below first. Use the AWS console, signed in as the account's root user or an existing IAM administrator. This is the only step that needs those credentials. After it, the root user is no longer needed for the setup.

1. **Enable IAM Identity Center.** Open the [IAM Identity Center console](https://console.aws.amazon.com/singlesignon/home) and choose **Enable**.
   - Choose the **organization instance**, which creates an AWS Organization for the account if none exists. Do not choose an account instance. Account instances cannot grant access to AWS accounts, so there would be nothing to sign in to. This is from the AWS documentation, so check it if the console offers other options.
   - **Choose the region carefully.** Identity Center lives in one region. It can't be moved, only deleted and recreated. Pick the region you want people to sign in through. It can differ from the region you deploy the fleet into.
2. **Create a user for yourself.** In the Identity Center console, go to **Users → Add user** and enter a username, your email address and your name. AWS emails you an invitation. Accept it, set a password, and register an MFA device when asked.
3. **Create a permission set.** Go to **Permission sets → Create permission set**, choose **Predefined permission set**, and select **AdministratorAccess**. In the permission set's settings you can raise the session duration (the default is 1 hour, and the maximum is 12 hours) so you are not asked to log in again partway through.
4. **Assign yourself to the account.** Go to **AWS accounts**, select your account, choose **Assign users or groups**, select your user, then select the **AdministratorAccess** permission set and submit.
5. **Check it.** Open your **AWS access portal URL** (see below) in a browser, sign in as the user you created, and confirm that your account and the `AdministratorAccess` role are listed.

**Where to find the answers to the script's prompts:**

| Prompt | What to enter | Where to find it |
|---|---|---|
| SSO session name | any name you like, for example `aprs`. It labels the login session on your workstation only | you choose it |
| SSO start URL | the **AWS access portal URL**, like `https://d-xxxxxxxxxx.awsapps.com/start` | IAM Identity Center console → **Dashboard**, under *Settings summary* (also under **Settings**). Use the access portal URL, not the console sign-in URL. You can change the `d-xxxxxxxxxx` part to a friendlier alias in **Settings** |
| SSO region | the region where you enabled IAM Identity Center | shown at the top right of the IAM Identity Center console, and under **Settings** |
| SSO registration scopes | press Enter to accept the default | none needed |
| *(browser opens)* | sign in as the user from item 2 above, approve the request, then choose your account and the `AdministratorAccess` role | your invitation email set the password and MFA. If you have only one account and role, the CLI selects it for you |
| CLI default client Region | the region to deploy the fleet into, for example `us-east-1`. This is separate from the SSO region. Keep it the same as `AWS_REGION` in `env.sh` (step 3, default `us-east-1`) | you choose it |
| CLI default output format | `json` | you choose it |

The session lasts as long as the permission set's session duration. When a later command fails with `Token has expired`, run `aws sso login --profile aprs`.

**Running on a VM, VDI, or over SSH (no local browser):** The normal flow opens a browser and waits for a `localhost` callback that the browser can't deliver when the CLI is running on a remote machine. Add `--device-code` to the script:

```bash
./2_configure_credentials.sh --device-code
```

The script configures the profile as normal (ignore the "server not found" in the browser — the config was already written), then immediately re-runs the login using the RFC 8628 device authorization flow. It prints a URL and a short code; open the URL in any browser on any machine, enter the code, approve, and the CLI on your workstation completes. No `localhost` callback is involved.

For subsequent re-logins on a VM/VDI/SSH session:

```bash
aws sso login --profile aprs --use-device-code
```

### Step 3: `./3_create_folder-n-environment.sh`

- **Does:** creates the working folders (`iam/`, `iot/`, `releases/`, `build/`, and `ssh/` with mode 0700) and writes `env.sh`, which holds the resource names every later script uses: the `aprs` profile, the region (default `us-east-1`), your account ID (looked up with `aws sts get-caller-identity`), the two bucket names (`aprs-sigint-data-<account>` and `aprs-gg-artifacts-<account>`), the token-exchange role and alias names, and the device policy name. An existing `env.sh` is kept unless you pass `--force`.
- **Asks:** nothing. To use a region other than `us-east-1`, run `export AWS_REGION=<region>` before this script, or edit `env.sh`.
- **Changes in AWS:** nothing (read-only identity lookup).
- **Note:** `env.sh` is not committed to Git, because it contains your account ID.

### Step 4: `./4_create_s3-buckets-n-policy.sh`

- **Does:** creates the two S3 buckets (or keeps them if they exist) and applies the same settings to both: all public access blocked, default encryption (SSE-S3, AES-256), versioning on, and a bucket policy that refuses non-HTTPS requests. The artifact bucket also denies writes from the device role. The data bucket gets a lifecycle rule: CSVs under `aprs/` move to Glacier Instant Retrieval after 90 days and are kept, and overwritten versions expire after 30 days. It then reads every setting back and fails if any is missing.
- **Asks:** nothing. `./4_create_s3-buckets-n-policy.sh --verify` only checks the settings and changes nothing.
- **Creates in AWS:** two S3 buckets, their bucket policies and lifecycle rule.

### Step 5: `./5_create-token-exchange-role-n-alias.sh`

- **Does:** creates the IAM role `GreengrassV2TokenExchangeRole`, which the Pis use to obtain short-lived AWS credentials from their certificates. Its inline policy `APRSFleetTESScoped` is the complete list of what device software can do in AWS: read fleet component artifacts only, upload only under its own `aprs/thing=<thing>/` prefix, and write only its own Greengrass log streams. It then creates the IoT role alias `GreengrassV2TokenExchangeRoleAlias` (credentials last 1 hour), which is the name devices use to ask for that role.
- **Asks:** nothing.
- **Creates in AWS:** one IAM role with one inline policy, and one IoT role alias.

### Step 6: `./6_create_iot-core-device-policy.sh`

- **Does:** creates the IoT policy `APRSCoreDevicePolicy`, which is attached to each Pi's own certificate when it enrolls. Every permission is bound to the thing that certificate is attached to, so a Pi can connect, publish and subscribe only as itself, receive only its own secure-tunnel notifications, and use only the fleet role alias. If the policy exists and differs, it adds a new default version and prunes the oldest non-default version when the limit of 5 is reached.
- **Asks:** nothing.
- **Creates in AWS:** one IoT policy. It is attached to nothing yet.

### Step 7: `./7_create_iot-deployment-groups.sh`

- **Does:** creates the two IoT thing groups used as deployment rings: `APRS-Ring0` (canary) and `APRS-Ring1` (production). A Pi belongs to exactly one ring. Existing groups are left unchanged.
- **Asks:** nothing.
- **Creates in AWS:** two empty thing groups.

### Step 8: `./8_create_station-role.sh ec2` or `./8_create_station-role.sh rolesanywhere ca.pem`

- **Does:** creates the IAM role `APRSFleetStationRole` with the least-privilege policy `build/policies/station.json` (no IAM access, no policy authoring, and SSH tunnels to `aprs-pi-*` only). It then lets the management station obtain short-lived credentials for that role. Which form you run depends on where the management station lives:
  - **`ec2`:** creates the instance profile `APRSFleetStationProfile`. Afterwards, attach it to the management station's EC2 instance, with IMDSv2 required (the script prints a reminder).
  - **`rolesanywhere ca.pem`:** for an on-premises VM. `ca.pem` stands for the path to the management station's CA certificate file; type the real path, without angle brackets (bash treats `<` as a redirect). The script checks that the file is a CA certificate, creates the IAM Roles Anywhere trust anchor `aprs-fleet-station` from it, and creates the profile `aprs-fleet-station`. It then prints three lines, `RA_TRUST_ANCHOR_ARN`, `RA_PROFILE_ARN` and `RA_ROLE_ARN`, which you put into `station.env` on the management station. **Run this only in S6**, after the management station is installed, because the CA certificate comes from the management station.
- **Asks:** nothing. It takes the CA certificate path as an argument, not as a prompt.
- **Creates in AWS:** one IAM role with one inline policy, plus either an instance profile or a trust anchor and profile. No access keys are created.

### Check the result

Run `ops/policy.sh render` to write every policy this part uses to `build/policies/` and read them offline. It needs no AWS access. `./4_create_s3-buckets-n-policy.sh --verify` re-checks the bucket settings in AWS without changing anything.

---

## Part 3: Management Station Setup

Do these steps in order. Each one says which machine it runs on: the **workstation** or the **management station**. The management station is not a development machine: **never install compilers, `cmake`, `-dev` packages or other build tools on it.** Anything that must be compiled is built on the workstation, and only the finished binary is copied over.

### Management station requirements

- **Host:** a dedicated Ubuntu 24.04 (or Debian 13) server or VM, either an EC2 instance or an on-premises VM. A fresh install is best: `install.sh` sets it up from scratch.
- **Network:**
  - outbound HTTPS to AWS
  - reachable by the Pis, at first boot and afterwards, on TCP 443, 8443, 8883 and 8884 and UDP 53 and 123. Restrict these to the Pi networks (`PI_NETWORKS`) in your firewall or security group
  - reachable from the workstation by SSH
- **Software you install** in S3 (all prebuilt, nothing compiled here):
  - AWS CLI v2, from `./1_install_aws-cli.sh`
  - AWS IoT [`localproxy`](https://github.com/aws-samples/aws-iot-securetunneling-localproxy) in `/usr/local/bin`, built on the workstation in S2
  - for an on-premises VM only: [`aws_signing_helper`](https://docs.aws.amazon.com/rolesanywhere/latest/userguide/credential-helper.html) in `/usr/local/bin`
- **Software `install.sh` installs for you:** mosquitto, nginx (stream module), dnsmasq, chrony and python3-paho-mqtt.

### S1. Prepare the host and SSH access (management station host, then workstation)

You set up the management station from the workstation over SSH.

1. Install Ubuntu Server 24.04 on the management station host and create your own administrator account with `sudo` rights (the installer's first user is fine).
2. On the workstation, create an SSH key if you don't have one, and copy it to the management station:

   ```bash
   ssh-keygen -t ed25519                      # press Enter to accept the default file; set a passphrase
   ssh-copy-id <you>@<management-station>     # asks for your password on the management station once
   ssh <you>@<management-station>             # should now log in without a password
   ```

### S2. Build `localproxy` (workstation)

AWS IoT Secure Tunneling's `localproxy` has no prebuilt package, so build it before touching the management station. `install.sh` stops if it is missing.

1. The binary must match the management station's CPU architecture and Ubuntu release (see [Workstation requirements](#workstation-requirements)). Check `uname -m` on both machines. If they differ, build in a throwaway Ubuntu 24.04 VM or container of the management station's architecture, not on the management station.
2. Outside this repository (for example in your home directory), follow the project's [build instructions](https://github.com/aws-samples/aws-iot-securetunneling-localproxy/blob/main/docs/BUILD.md). On Ubuntu:

   ```bash
   sudo apt install -y build-essential cmake git curl libssl-dev zlib1g-dev
   git clone https://github.com/aws-samples/aws-iot-securetunneling-localproxy
   cd aws-iot-securetunneling-localproxy && mkdir -p build && cd build
   cmake .. -DLINK_STATIC_OPENSSL=OFF
   make -j2                       # takes a while; downloads about 140 MB of dependencies
   ```
   The result is `build/bin/localproxy`. You copy it to the management station in S3.

### S3. Install the prerequisite tools (management station)

1. **Get this repository** onto the management station (`git clone <repo-url> aprs-fleet`, then `cd aprs-fleet`). Every later command on the management station runs from this checkout.
2. **AWS CLI v2** (prebuilt): `./1_install_aws-cli.sh`, as your normal user (it uses `sudo`). It needs only `curl` and `unzip`.
3. **`localproxy`** (from S2): copy only the binary across and install it:

   ```bash
   scp build/bin/localproxy <you>@<management-station>:/tmp/localproxy     # on the workstation
   sudo install -m 0755 /tmp/localproxy /usr/local/bin/localproxy          # on the management station
   ldd /usr/local/bin/localproxy | grep 'not found'                        # prints nothing if all libraries are present
   ```
   If `ldd` lists a missing library, install the runtime package that provides it (for example `libssl3`, `zlib1g` or `libstdc++6`, which are normally already present on Ubuntu Server). Do not install `-dev` packages.
4. **`aws_signing_helper`** (`CRED_MODE=rolesanywhere` only; prebuilt): download the Linux build for the management station's architecture from the [credential helper page](https://docs.aws.amazon.com/rolesanywhere/latest/userguide/credential-helper.html), compare its SHA-256 (`sha256sum aws_signing_helper`) with the value on that page, and install it:

   ```bash
   sudo install -m 0755 aws_signing_helper /usr/local/bin/aws_signing_helper
   aws_signing_helper version
   ```
   If it is missing, the first `install.sh` run only warns, because AWS access is not switched on until the second run. The second run (S6) refuses to continue without it.

Check before going on: `aws --version`, `command -v localproxy` and, for Roles Anywhere, `command -v aws_signing_helper` each print a result.

### S4. Create `station.env` (management station)

In the checkout: `cp station/station.env.example station.env`, then edit it. The example's values (account `111122223333`, `iot-mgmt.example.net`, `192.0.2.x`) are placeholders and must all be replaced. The file holds no secrets. `install.sh` refuses it if it contains AWS access keys or a `PI_NETWORKS` of `0.0.0.0/0`.

Keep this file in the checkout: it is the master copy. `install.sh` copies it to `/etc/iot-fleet/station.env` on every run, so make later changes here and re-run `install.sh`.

| Setting | Value | Where to get it |
|---|---|---|
| `AWS_REGION`, `ACCOUNT_ID`, `DATA_BUCKET`, `ART_BUCKET`, `TES_ROLE`, `TES_ALIAS`, `DEVICE_POLICY` | the same values as in `env.sh` | `env.sh` on the administrator's workstation (written by step 3). Copy those lines; do not copy `env.sh` itself, which also holds your SSO profile |
| `STATION_HOST` | how the Pis will reach the management station: its IP address (preferred) or DNS name | your network. An IP avoids a brief DNS lookup on a Pi's first boot (see [Network at first boot](DEVICE-SETUP.md#network-at-first-boot)) |
| `STATION_PI_IP` | the management station's own address on the Pi network. DNS, NTP and the TLS pass-through listen here | your network (`ip addr` on the management station) |
| `PI_NETWORKS` | the networks the Pis connect from, as comma-separated CIDRs, never `0.0.0.0/0` | your network |
| `STATION_ENROLL_PORT` | `8884`, unless you have a reason to change it | leave as is |
| `CRED_MODE` | `ec2` if the management station is an EC2 instance, `rolesanywhere` if it is an on-premises VM | where it runs; it must match the step 8 form you use |
| `RA_TRUST_ANCHOR_ARN`, `RA_PROFILE_ARN`, `RA_ROLE_ARN` | Roles Anywhere only. **Leave them out of the first run** | printed by step 8 in S6 |
| `SUDO_NOPASSWD` | `0` (default) means administrators type their password for `sudo`; `1` skips it | your policy |

The IoT endpoints are not set here. `iotctl endpoints` looks them up and records them in S7.

### S5. Run the installer (management station)

```bash
sudo station/install.sh --env station.env
```

- **`CRED_MODE=ec2`:** this run is complete. Make sure the instance profile from step 8 is attached to the instance, then go to S7.
- **`CRED_MODE=rolesanywhere`:** this first run installs everything and creates the management station's Roles Anywhere CA (`/etc/iot-fleet/rolesanywhere-ca.pem`). It ends with a warning that AWS access is not configured yet. That is expected; continue with S6.

The installer also creates the management station's CAs (keys in `/etc/iot-fleet/private`, root only), issues its certificates, and turns on `iot-fleet-renew-certs.timer`, which renews them automatically before they expire ([DEVICE-MANAGEMENT.md](DEVICE-MANAGEMENT.md#certificates-on-the-management-station)).

Re-running `install.sh` is always safe. It keeps the CAs, keys, tokens and state.

### S6. Roles Anywhere handoff (workstation, then management station; `rolesanywhere` only)

Step 8 was deferred until now because it needs the CA that S5 created. Only the public CA certificate and three ARNs cross between the machines; no secrets do.

1. **Workstation:** fetch the CA certificate and run step 8. The file is public (mode 0644), so no `sudo` is needed. `ssh … sudo cat` does not work here, because `sudo` cannot ask for a password without a terminal.

   ```bash
   scp <you>@<management-station>:/etc/iot-fleet/rolesanywhere-ca.pem ca.pem
   ./8_create_station-role.sh rolesanywhere ca.pem     # prints RA_TRUST_ANCHOR_ARN, RA_PROFILE_ARN, RA_ROLE_ARN
   ```
2. **Management station:** add the three printed `RA_*` lines to `station.env`. Check that `aws_signing_helper` is installed (S3, item 4), then run the installer again:

   ```bash
   sudo station/install.sh --env station.env
   ```
   This run writes the AWS configuration for the `iot-manager` service account and finishes without the warning.

### S7. Add administrators and record the IoT endpoints (management station)

```bash
sudo usermod -aG iot-management alice          # root: each administrator, with their own account
# alice logs out and back in (group membership applies to new logins), then:
iotctl endpoints                               # as alice: looks up and records the IoT endpoints
```

`iotctl endpoints` is the first command that uses AWS from the management station, so it also proves the credentials work: the instance profile for `ec2`, or Roles Anywhere after S6.

Adding and removing administrators later is covered in [DEVICE-MANAGEMENT.md](DEVICE-MANAGEMENT.md#administrators).

---

## What next

The management station is ready. In this order:

1. **Build an image and enroll your first Pi** into `APRS-Ring0`: [DEVICE-SETUP.md](DEVICE-SETUP.md).
2. **Publish and deploy your first release** (r1) to `APRS-Ring0`: [APP-MANAGEMENT.md](APP-MANAGEMENT.md#your-first-release). A Pi enrolled before any deployment exists simply waits, and picks up its ring's deployment as soon as there is one, so either order works.

## Troubleshooting

| Symptom | Check |
|---|---|
| `Token has expired` from an AWS setup script | Your Identity Center session ended. Run `aws sso login --profile aprs`, then re-run the script |
| `this is an AWS bootstrap step: run it on the administrator workstation` | You ran a `1_…sh`–`8_…sh` script on the management station. Run it on the workstation |
| `install.sh` warns that Roles Anywhere ARNs are not set | Expected on the first run with `CRED_MODE=rolesanywhere`. Continue with S6 |
| `iotctl: … is not a member of iot-management` | `id` shows your groups. Log out and in after being added |
| `iotctl: refusing to run with stored AWS keys` | Remove the key files from `/var/lib/iot-fleet/.aws`. The management station uses its instance profile or Roles Anywhere |
