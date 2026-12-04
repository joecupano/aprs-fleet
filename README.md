# APRS Fleet

A fleet of Raspberry Pi APRS receivers managed with **AWS IoT Greengrass nucleus lite**. Each Pi listens on 144.390 MHz with an RTL-SDR dongle, decodes packets with Direwolf, and uploads daily CSV logs to Amazon S3.

A single **management station** is the control point and the Pis' only trusted peer. Administrators log in to their own accounts on the management station and run `iotctl`. People never hold AWS credentials or device keys.

## How it works

```mermaid
flowchart LR
  subgraph Pi["Raspberry Pi (Greengrass nucleus lite)"]
    FB[iot-firstboot] -.->|first boot only| ENR
    RX["Receiver<br/>rtl_fm | direwolf"] --> UP[Uploader]
    ST[SecureTunneling] -.-> SSHD["sshd (localhost)<br/>iot-manager"]
    FW[[nftables: inbound dropped<br/>outbound to management station only]]
  end
  subgraph S["Management station"]
    ENR["enrollment<br/>MQTT/TLS :8884"]
    GW["DNS · NTP<br/>TLS pass-through :443/8443/8883"]
    CTL["iotctl<br/>(iot-management group → iot-manager)"]
  end
  Pi -->|all traffic| GW
  GW -->|end-to-end TLS, unchanged| AWS[(AWS IoT Core · Greengrass · S3 · CloudWatch)]
  CTL -->|short-lived role credentials| AWS
  CTL -->|SSH inside IoT secure tunnel| AWS
  Admin((administrator)) -->|own account| CTL
```

- **Receiver:** pipes `rtl_fm` into Direwolf (receive-only: no TX, no network ports) and writes one log file per UTC day.
- **Uploader:** every 5 minutes, uploads changed logs to `s3://<data-bucket>/aprs/thing=<thing>/dt=<YYYY-MM-DD>/<thing>_<YYYY-MM-DD>.csv`.
- **First boot:** the Pi generates its device key, CSR and SSH host key locally; the keys never leave it. It connects to the management station over MQTT/TLS (management station CA pinned in the image) using the one-time token on its SD card's boot partition, and waits.
  - Nothing happens in AWS until an `iot-management` member approves the request and picks the ring.
  - The Pi then receives its certificate, starts Greengrass, and is managed only through tunnels opened from the management station.
- **The management station is the Pi's only network peer.** The Pi firewall drops all inbound traffic and allows outbound traffic only to the management station. The management station serves the Pi's DNS, NTP and enrollment, and passes TLS through to the allow-listed AWS endpoints Greengrass needs.
  - AWS traffic stays end-to-end TLS between Pi and AWS, so the management station can route it but cannot read or forge it.
- **One account on the Pi:** `iot-manager`. It is key-only, and its only key is the management station's, accepted only from localhost (that is, through a secure tunnel).
- **One service account on the management station:** `iot-manager`. It holds every secret and the AWS role. People use it only through `iotctl`; `sudo` restricts that to the `iot-management` group, and every command is audited with the person's account name.
- **Pinned, staged releases:** a release manifest pins all four deployed component versions (Receiver, Uploader, SecureTunneling, SystemLogForwarder). Greengrass nucleus lite itself is installed from its pinned `.deb` in the image, not deployed. It is deployed unchanged to `APRS-Ring0` (canary), verified, then deployed to `APRS-Ring1` (production).

## Repository layout

```
aprs-fleet/
├── 1_…sh through 8_…sh           # AWS bootstrap (one-time, on the administrator workstation)
├── station/
│   ├── install.sh            # installs/updates the management station (root)
│   ├── iotctl                # the administration command (runs as iot-manager)
│   └── station.env.example   # management station configuration template
├── ops/                      # what iotctl runs: release, enroll, patch, rotate, retire, tunnel, status, image ...
├── lib/                      # shell helpers, fleetlib.py (policies, deployments),
│                             # enrollsvc.py (tokens, queue, MQTT listener), stationlib.py (management station config)
├── workstation/              # run on the administrator workstation: write-token.sh, write-tokens.sh (tokens onto SD cards)
├── device/host-prep.sh       # the Pi baseline: account, firewall, sshd, first-boot agent, helpers
├── image/                    # optional pi-gen build from the management station's image bundle
├── components/               # Greengrass components (Receiver 1.1.0, Uploader 1.1.0)
├── deployments/ring.template.json
├── pi-setup/aprs_check.sh    # checks to run on a Pi through `iotctl tunnel ssh`
├── tests/                    # tests/run.sh: everything, with fake AWS/ssh/localproxy
└── docs/OPERATIONS.md        # image builds, recovery, sandbox acceptance sequence
```

On the management station: code in `/opt/iot-fleet` (read-only), state and secrets in `/var/lib/iot-fleet` (iot-manager only), configuration in `/etc/iot-fleet`, audit log in `/var/log/iot-fleet/audit.log`.

## The machines and what each one needs

The project uses three kinds of machine. Each has its own job, and the setup steps below always say which machine a command runs on.

| Machine | What it is | Who uses it | Holds |
|---|---|---|---|
| **Administrator workstation** | your own Ubuntu laptop, desktop or VM | the person setting up AWS and the management station | your personal AWS sign-in (short-lived), build tools, a checkout of this repository |
| **Management station** | a dedicated Ubuntu 24.04 server or VM (EC2 or on-premises) | administrators, through `iotctl` only | the fleet's secrets and its AWS role. No build tools, no personal AWS credentials |
| **Raspberry Pi receivers** | the APRS receivers in the field | nobody logs in directly | each Pi's own private key, created on the Pi |

### Administrator workstation

The workstation is where you **prepare** things: you set up AWS, compile software, build SD-card images and set up the management station over SSH. It is the only machine that ever holds administrator-level AWS credentials, and only for the one-time bootstrap. Once the management station is running, day-to-day fleet work happens on the management station, not here.

**What the workstation does:**

| Function | When | Setup step |
|---|---|---|
| Sign in to AWS as an administrator and create the fleet's AWS resources (S3 buckets, IAM roles, IoT policy and groups) | once, at the start | 1 (bootstrap steps 1–8) |
| Compile `localproxy` (the AWS Secure Tunneling client) for the management station, which has no compilers | once, and again when you upgrade `localproxy` | 2a |
| Connect over SSH to a fresh Ubuntu 24.04 server or VM and turn it into the management station: copy files to it and run the installer there | once per management station | 2b–2f |
| Roles Anywhere only: fetch the management station's public CA certificate and register it in AWS | once per management station | 2e |
| Build Pi SD-card images: flash a build Pi with Raspberry Pi Imager, or run the optional pi-gen build in Docker | when the Pi baseline or Greengrass changes | 3, [docs/OPERATIONS.md](docs/OPERATIONS.md#building-the-sd-card-image) |
| Flash each receiver's SD card and write its one-time enrollment token onto it (`workstation/write-token.sh`, `workstation/write-tokens.sh`) | for each new Pi | 5 |
| Edit and test this repository's code (`tests/run.sh`) before the management station picks it up | whenever you change code | [Testing](#testing) |

**What the workstation never does:**

- It never connects to a Pi. Pis accept connections only from the management station.
- It never runs `iotctl` or holds fleet secrets (the management station's keys, enrollment tokens or device certificates).
- It is never the management station itself. Keep the two machines separate so your personal administrator credentials and the build tools never sit next to the fleet's secrets.

**Requirements:**

- **Operating system:** Ubuntu 24.04 (desktop, server, a VM, or WSL2 on Windows). Other recent Debian-based systems usually work, but the commands below are tested on Ubuntu 24.04.
- **CPU architecture:** `localproxy` must be compiled for the **same CPU architecture and Ubuntu release as the management station**, because it uses the system's shared libraries. Run `uname -m` on both machines: `x86_64` and `aarch64` are different. If they differ, build `localproxy` in a throwaway Ubuntu 24.04 VM or container with the management station's architecture.
- **Network:** internet access (AWS, GitHub, Ubuntu package mirrors) and SSH access to the management station. The workstation does not need to be on the Pi network.
- **A web browser** for the AWS sign-in (IAM Identity Center opens a browser page to approve the login).

**Software to install**, grouped by what it is for. Install only the groups you need.

| For | Install | Notes |
|---|---|---|
| Everything (base tools) | `sudo apt install -y git curl unzip openssl python3 openssh-client` | Most are already on Ubuntu. Used by the bootstrap scripts and `tests/run.sh` |
| AWS bootstrap | AWS CLI v2: run `./1_install_aws-cli.sh` from the checkout | The script downloads the official installer from AWS. Do not use the Ubuntu `awscli` package, which is version 1 |
| Building `localproxy` | `sudo apt install -y build-essential cmake libssl-dev zlib1g-dev` | Compilers and `-dev` packages belong here, never on the management station |
| pi-gen image build (optional) | `sudo apt install -y docker.io qemu-user-static binfmt-support`, then `sudo usermod -aG docker $USER` and log out and back in | `qemu-user-static` lets an `x86_64` workstation build the 64-bit ARM image. Not needed on an `aarch64` workstation |
| Writing SD cards | [Raspberry Pi Imager](https://www.raspberrypi.com/software/) (`sudo snap install rpi-imager`) and an SD-card reader | For the build Pi and for each receiver's card |

**WSL2 note:** WSL2 works for the AWS bootstrap, the `localproxy` build (when the management station is `x86_64`) and pi-gen (with Docker running inside WSL2 or Docker Desktop). WSL2 cannot see SD-card readers by default, so run Raspberry Pi Imager on Windows instead.

**SSH access to the management station.** You set up the management station from the workstation over SSH, so before Setup step 2:

1. Install Ubuntu Server 24.04 on the management station host and create your own administrator account with `sudo` rights (the installer's first user is fine).
2. On the workstation, create an SSH key if you don't have one, and copy it to the management station:

   ```bash
   ssh-keygen -t ed25519                      # press Enter to accept the default file; set a passphrase
   ssh-copy-id <you>@<management-station>     # asks for your password on the management station once
   ssh <you>@<management-station>             # should now log in without a password
   ```

**What passes between the workstation and the management station.** Only these items. The enrollment tokens are the only secrets, and they travel only by copy and paste, never in a file:

| Item | Direction | Why |
|---|---|---|
| `localproxy` binary | workstation → management station | the management station has no compilers (step 2b) |
| AWS names from `env.sh` (region, account ID, bucket names, role names) | workstation → management station | typed into `station.env` (step 2c) |
| `rolesanywhere-ca.pem` | management station → workstation | Roles Anywhere only. This is a CA *certificate*: a public file that lets AWS check the management station's identity. Its private key never leaves the management station (step 2e) |
| `RA_TRUST_ANCHOR_ARN`, `RA_PROFILE_ARN`, `RA_ROLE_ARN` | workstation → management station | Roles Anywhere only. These are AWS resource names, not passwords (step 2e) |
| `aprs-image-bundle.tar` | management station → workstation | input to the image build (step 3). It holds only public keys and certificates |
| enrollment tokens | management station → workstation | **secret**, one per SD card. Copied from the `iotctl token create` output and pasted into `workstation/write-token.sh` or `write-tokens.sh` (step 5) |

### Management station

- **Host:** a dedicated Ubuntu 24.04 (or Debian 13) server or VM, either an EC2 instance or an on-premises VM. A fresh install is best: `install.sh` sets it up from scratch.
- **Network:** outbound HTTPS to AWS, and reachable by the Pis (see Network below).
- **Software you install** in Setup step 2b (all prebuilt, nothing compiled here):
  - AWS CLI v2, from `./1_install_aws-cli.sh`
  - AWS IoT [`localproxy`](https://github.com/aws-samples/aws-iot-securetunneling-localproxy) in `/usr/local/bin`, built on the workstation in 2a
  - for an on-premises VM only: [`aws_signing_helper`](https://docs.aws.amazon.com/rolesanywhere/latest/userguide/credential-helper.html) in `/usr/local/bin`
- **Software `install.sh` installs for you:** mosquitto, nginx (stream module), dnsmasq, chrony and python3-paho-mqtt.

### Raspberry Pi receivers

- A Raspberry Pi with 64-bit Raspberry Pi OS (Bookworm), an RTL-SDR dongle and a 2 m antenna. No keyboard, console or SSH access is needed.

### Network

- At first boot and afterwards, the Pis reach the management station on TCP 443, 8443, 8883 and 8884 and UDP 53 and 123. Restrict these to the Pi networks (`PI_NETWORKS`) in your firewall or security group.

### AWS account

- An AWS account administrator with short-lived IAM Identity Center credentials, needed once for the bootstrap, on the workstation. After that, no person needs AWS credentials.

## Clean checkout

Clone the repository on the workstation first. The management station gets its own checkout later, in Setup step 2b.

```bash
git clone <repo-url> aprs-fleet && cd aprs-fleet
tests/run.sh                     # all local checks; no AWS, network or Pi needed
```

Every script the docs invoke is committed executable (Git mode `100755`). On a filesystem that drops executable bits, run scripts with `bash <script>`. Maintainers change modes with `git update-index --chmod=+x <file>`.

## Setup

**Order at a glance.** Each row finishes before the next starts.

| # | Where | What |
|---|---|---|
| 1 | workstation | AWS bootstrap steps 1–7; step 8 now only for `CRED_MODE=ec2` |
| 2a | workstation | build `localproxy` |
| 2b | management station | clone the repository; install the AWS CLI, `localproxy` and, for Roles Anywhere, `aws_signing_helper` |
| 2c | management station | create `station.env` |
| 2d | management station | `sudo station/install.sh --env station.env` |
| 2e | workstation, then management station | Roles Anywhere only: bootstrap step 8 with the management station's CA, add the `RA_*` lines, run `install.sh` again |
| 2f | management station | add administrators, `iotctl endpoints` |
| 3–6 | management station | image, release, enrollment, first deployment |

### 1. AWS bootstrap (one-time, AWS account administrator)

Run these on the **administrator workstation** (see [Administrator workstation](#administrator-workstation)), from its checkout of this repository, or in AWS CloudShell. Do **not** run them on the management station: it never holds administrator credentials, only the least-privilege `APRSFleetStationRole` that step 8 creates. For this step the workstation needs only the base tools, the checkout and a browser for the SSO login (`./2_configure_credentials.sh`). Nothing here touches a Pi.

**Order depends on where the management station runs.** Do steps 1 to 7 first in both cases. Step 8 then differs:
- **Management station on EC2:** run `./8_create_station-role.sh ec2` now, then continue to Setup step 2.
- **Management station on an on-premises VM (Roles Anywhere):** do **not** run step 8 yet. It needs the management station's CA certificate, which does not exist until the management station is installed. Continue with Setup step 2. Step 8 runs in step 2e, after the management station is installed.

Only steps 1 and 2 are interactive. Steps 3 to 8 ask nothing: they read `env.sh` and your `aprs` SSO session, and they can be re-run safely. Each stops at the first error. Some print little on success, so check AWS or re-run to confirm.

#### Step 1: `./1_install_aws-cli.sh`

- **Does:** downloads the official AWS CLI v2 installer for your CPU (x86_64 or aarch64) into a temporary folder, installs or updates it under `/usr/local`, prints `aws --version`, and deletes the temporary files. If `curl` or `unzip` is missing, it installs them with `apt-get` first.
- **Asks:** your `sudo` password (for the install, and for `apt-get` if a tool is missing). Nothing else.
- **Changes in AWS:** nothing. It does not need AWS credentials.

#### Step 2: `./2_configure_credentials.sh`

- **Does:** runs `aws configure sso --profile aprs` to create a CLI profile named `aprs` that uses IAM Identity Center. It opens your browser for you to approve the login, then runs `aws sts get-caller-identity` to prove the credentials work. If the `aprs` profile already exists, it only logs in again (`aws sso login`).
- **Changes in AWS:** nothing. It only writes `~/.aws/config` and a short-lived token cache on your workstation.

**Prerequisite: IAM Identity Center must already be set up.** This script only signs in to an existing Identity Center. It does not create one, and it fails at the first prompt without a start URL. If you have never used IAM Identity Center in this AWS account, do the one-time setup below first. Use the AWS console, signed in as the account's root user or an existing IAM administrator. This is the only step that needs those credentials. After it, the root user is no longer needed for the bootstrap.

1. **Enable IAM Identity Center.** Open the [IAM Identity Center console](https://console.aws.amazon.com/singlesignon/home) and choose **Enable**.
   - Choose the **organization instance**, which creates an AWS Organization for the account if none exists. Do not choose an account instance. Account instances cannot grant access to AWS accounts, so there would be nothing to sign in to. This is from the AWS documentation, so check it if the console offers other options.
   - **Choose the region carefully.** Identity Center lives in one region. It can't be moved, only deleted and recreated. Pick the region you want people to sign in through. It can differ from the region you deploy the fleet into.
2. **Create a user for yourself.** In the Identity Center console, go to **Users → Add user** and enter a username, your email address and your name. AWS emails you an invitation. Accept it, set a password, and register an MFA device when asked.
3. **Create a permission set.** Go to **Permission sets → Create permission set**, choose **Predefined permission set**, and select **AdministratorAccess**. In the permission set's settings you can raise the session duration (the default is 1 hour, and the maximum is 12 hours) so you are not asked to log in again mid-bootstrap.
4. **Assign yourself to the account.** Go to **AWS accounts**, select your account, choose **Assign users or groups**, select your user, then select the **AdministratorAccess** permission set and submit.
5. **Check it.** Open your **AWS access portal URL** (see below) in a browser, sign in as the user you created, and confirm that your account and the `AdministratorAccess` role are listed.

**Where to find the answers to the script's prompts:**

| Prompt | What to enter | Where to find it |
|---|---|---|
| SSO session name | any name you like, for example `aprs`. It labels the login session on your workstation only | you choose it |
| SSO start URL | the **AWS access portal URL**, like `https://d-xxxxxxxxxx.awsapps.com/start` | IAM Identity Center console → **Dashboard**, under *Settings summary* (also under **Settings**). Use the access portal URL, not the console sign-in URL. You can change the `d-xxxxxxxxxx` part to a friendlier alias in **Settings** |
| SSO region | the region where you enabled IAM Identity Center | shown at the top right of the IAM Identity Center console, and under **Settings** |
| SSO registration scopes | press Enter to accept the default | none needed |
| *(browser opens)* | sign in as the user from step 2 above, approve the request, then choose your account and the `AdministratorAccess` role | your invitation email set the password and MFA. If you have only one account and role, the CLI selects it for you |
| CLI default client Region | the region to deploy the fleet into, for example `us-east-1`. This is separate from the SSO region. Keep it the same as `AWS_REGION` in `env.sh` (step 3, default `us-east-1`) | you choose it |
| CLI default output format | `json` | you choose it |

The session lasts as long as the permission set's session duration. When a later command fails with `Token has expired`, run `aws sso login --profile aprs`.

#### Step 3: `./3_create_folder-n-environment.sh`

- **Does:** creates the working folders (`iam/`, `iot/`, `releases/`, `build/`, and `ssh/` with mode 0700) and writes `env.sh`, which holds the resource names every later script uses: the `aprs` profile, the region (default `us-east-1`), your account ID (looked up with `aws sts get-caller-identity`), the two bucket names (`aprs-sigint-data-<account>` and `aprs-gg-artifacts-<account>`), the token-exchange role and alias names, and the device policy name. An existing `env.sh` is kept unless you pass `--force`.
- **Asks:** nothing. To use a region other than `us-east-1`, run `export AWS_REGION=<region>` before this script, or edit `env.sh`.
- **Changes in AWS:** nothing (read-only identity lookup).
- **Note:** `env.sh` is not committed to Git, because it contains your account ID.

#### Step 4: `./4_create_s3-buckets-n-policy.sh`

- **Does:** creates the two S3 buckets (or keeps them if they exist) and applies the same settings to both: all public access blocked, default encryption (SSE-S3, AES-256), versioning on, and a bucket policy that refuses non-HTTPS requests. The artifact bucket also denies writes from the device role. The data bucket gets a lifecycle rule: CSVs under `aprs/` move to Glacier Instant Retrieval after 90 days and are kept, and overwritten versions expire after 30 days. It then reads every setting back and fails if any is missing.
- **Asks:** nothing. `./4_create_s3-buckets-n-policy.sh --verify` only checks the settings and changes nothing.
- **Creates in AWS:** two S3 buckets, their bucket policies and lifecycle rule.

#### Step 5: `./5_create-token-exchange-role-n-alias.sh`

- **Does:** creates the IAM role `GreengrassV2TokenExchangeRole`, which the Pis use to obtain short-lived AWS credentials from their certificates. Its inline policy `APRSFleetTESScoped` is the complete list of what device software can do in AWS: read fleet component artifacts only, upload only under its own `aprs/thing=<thing>/` prefix, and write only its own Greengrass log streams. It then creates the IoT role alias `GreengrassV2TokenExchangeRoleAlias` (credentials last 1 hour), which is the name devices use to ask for that role.
- **Asks:** nothing.
- **Creates in AWS:** one IAM role with one inline policy, and one IoT role alias.

#### Step 6: `./6_create_iot-core-device-policy.sh`

- **Does:** creates the IoT policy `APRSCoreDevicePolicy`, which is attached to each Pi's own certificate when it enrolls. Every permission is bound to the thing that certificate is attached to, so a Pi can connect, publish and subscribe only as itself, receive only its own secure-tunnel notifications, and use only the fleet role alias. If the policy exists and differs, it adds a new default version and prunes the oldest non-default version when the limit of 5 is reached.
- **Asks:** nothing.
- **Creates in AWS:** one IoT policy. It is attached to nothing yet.

#### Step 7: `./7_create_iot-deployment-groups.sh`

- **Does:** creates the two IoT thing groups used as deployment rings: `APRS-Ring0` (canary) and `APRS-Ring1` (production). A Pi belongs to exactly one ring. Existing groups are left unchanged.
- **Asks:** nothing.
- **Creates in AWS:** two empty thing groups.

#### Step 8: `./8_create_station-role.sh ec2` or `./8_create_station-role.sh rolesanywhere ca.pem`

- **Does:** creates the IAM role `APRSFleetStationRole` with the least-privilege policy `build/policies/station.json` (no IAM access, no policy authoring, and SSH tunnels to `aprs-pi-*` only). It then lets the management station obtain short-lived credentials for that role. Which form you run depends on where the management station lives:
  - **`ec2`:** creates the instance profile `APRSFleetStationProfile`. Afterwards, attach it to the management station's EC2 instance, with IMDSv2 required (the script prints a reminder).
  - **`rolesanywhere ca.pem`:** for an on-premises VM. `ca.pem` stands for the path to the management station's CA certificate file; type the real path, without angle brackets (bash treats `<` as a redirect). The script checks that the file is a CA certificate, creates the IAM Roles Anywhere trust anchor `aprs-fleet-station` from it, and creates the profile `aprs-fleet-station`. It then prints three lines, `RA_TRUST_ANCHOR_ARN`, `RA_PROFILE_ARN` and `RA_ROLE_ARN`, which you put into `station.env` on the management station. **Run this only in Setup step 2e**, after the management station is installed, because the CA certificate comes from the management station.
- **Asks:** nothing. It takes the CA certificate path as an argument, not as a prompt.
- **Creates in AWS:** one IAM role with one inline policy, plus either an instance profile or a trust anchor and profile. No access keys are created.

Run `ops/policy.sh render` to inspect every policy offline.

### 2. Install the management station

Do these sub-steps in order. Each one says which machine it runs on: the **workstation** or the **management station**. Before you start, you need a fresh Ubuntu 24.04 server or VM for the management station that you can reach from the workstation with `ssh` (see [SSH access to the management station](#administrator-workstation)). The management station is not a development machine: **never install compilers, `cmake`, `-dev` packages or other build tools on it.** Anything that must be compiled is built on the workstation, and only the finished binary is copied over.

#### 2a. Build `localproxy` (workstation)

AWS IoT Secure Tunneling's `localproxy` has no prebuilt package, so build it before touching the management station. `install.sh` stops if it is missing.

1. The binary must match the management station's CPU architecture and Ubuntu release (see the workstation [requirements](#administrator-workstation)). Check `uname -m` on both machines. If they differ, build in a throwaway Ubuntu 24.04 VM or container of the management station's architecture, not on the management station.
2. Outside this repository (for example in your home directory), follow the project's [build instructions](https://github.com/aws-samples/aws-iot-securetunneling-localproxy/blob/main/docs/BUILD.md). On Ubuntu:

   ```bash
   sudo apt install -y build-essential cmake git curl libssl-dev zlib1g-dev
   git clone https://github.com/aws-samples/aws-iot-securetunneling-localproxy
   cd aws-iot-securetunneling-localproxy && mkdir -p build && cd build
   cmake .. -DLINK_STATIC_OPENSSL=OFF
   make -j2                       # takes a while; downloads about 140 MB of dependencies
   ```
   The result is `build/bin/localproxy`. You copy it to the management station in 2b.

#### 2b. Install the prerequisite tools (management station)

1. **Get this repository** onto the management station, as in "Clean checkout" (`git clone …`, then `cd aprs-fleet`). Every later command on the management station runs from this checkout.
2. **AWS CLI v2** (prebuilt): `./1_install_aws-cli.sh`, as your normal user (it uses `sudo`). It needs only `curl` and `unzip`.
3. **`localproxy`** (from 2a): copy only the binary across and install it:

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
   If it is missing, the first `install.sh` run only warns, because AWS access is not switched on until the second run. The second run (2e) refuses to continue without it.

Check before going on: `aws --version`, `command -v localproxy` and, for Roles Anywhere, `command -v aws_signing_helper` each print a result.

#### 2c. Create `station.env` (management station)

In the checkout: `cp station/station.env.example station.env`, then edit it. The example's values (account `111122223333`, `iot-mgmt.example.net`, `192.0.2.x`) are placeholders and must all be replaced. The file holds no secrets. `install.sh` refuses it if it contains AWS access keys or a `PI_NETWORKS` of `0.0.0.0/0`.

| Setting | Value | Where to get it |
|---|---|---|
| `AWS_REGION`, `ACCOUNT_ID`, `DATA_BUCKET`, `ART_BUCKET`, `TES_ROLE`, `TES_ALIAS`, `DEVICE_POLICY` | the same values as in `env.sh` | `env.sh` on the administrator's workstation (written by bootstrap step 3). Copy those lines; do not copy `env.sh` itself, which also holds your SSO profile |
| `STATION_HOST` | how the Pis will reach the management station: its IP address (preferred) or DNS name | your network. An IP avoids a brief DNS lookup on a Pi's first boot (see [docs/OPERATIONS.md](docs/OPERATIONS.md)) |
| `STATION_PI_IP` | the management station's own address on the Pi network. DNS, NTP and the TLS pass-through listen here | your network (`ip addr` on the management station) |
| `PI_NETWORKS` | the networks the Pis connect from, as comma-separated CIDRs, never `0.0.0.0/0` | your network |
| `STATION_ENROLL_PORT` | `8884`, unless you have a reason to change it | leave as is |
| `CRED_MODE` | `ec2` if the management station is an EC2 instance, `rolesanywhere` if it is an on-premises VM | where it runs; it must match the bootstrap step 8 form you use |
| `RA_TRUST_ANCHOR_ARN`, `RA_PROFILE_ARN`, `RA_ROLE_ARN` | Roles Anywhere only. **Leave them out of the first run** | printed by bootstrap step 8 in 2e |
| `SUDO_NOPASSWD` | `0` (default) means administrators type their password for `sudo`; `1` skips it | your policy |
| `IOT_DATA_EP`, `IOT_CRED_EP` | not set by hand | recorded by `iotctl endpoints` in 2f |

#### 2d. Run the installer (management station)

```bash
sudo station/install.sh --env station.env
```

- **`CRED_MODE=ec2`:** this run is complete. Make sure the instance profile from bootstrap step 8 is attached to the instance, then go to 2f.
- **`CRED_MODE=rolesanywhere`:** this first run installs everything and creates the management station's Roles Anywhere CA (`/etc/iot-fleet/rolesanywhere-ca.pem`). It ends with a warning that AWS access is not configured yet. That is expected; continue with 2e.

Re-running `install.sh` is always safe. It keeps the CA, keys, tokens and state.

#### 2e. Roles Anywhere handoff (workstation, then management station; `rolesanywhere` only)

Bootstrap step 8 was deferred until now because it needs the CA that 2d created. Only the public CA certificate and three ARNs cross between the machines; no secrets do.

1. **Workstation:** fetch the CA certificate and run step 8. The file is public (mode 0644), so no `sudo` is needed. `ssh … sudo cat` does not work here, because `sudo` cannot ask for a password without a terminal.

   ```bash
   scp <you>@<management-station>:/etc/iot-fleet/rolesanywhere-ca.pem ca.pem
   ./8_create_station-role.sh rolesanywhere ca.pem     # prints RA_TRUST_ANCHOR_ARN, RA_PROFILE_ARN, RA_ROLE_ARN
   ```
2. **Management station:** add the three printed `RA_*` lines to `station.env`. Check that `aws_signing_helper` is installed (2b, item 4), then run the installer again:

   ```bash
   sudo station/install.sh --env station.env
   ```
   This run writes the AWS configuration for the `iot-manager` service account and finishes without the warning.

#### 2f. Add administrators and record the IoT endpoints (management station)

```bash
sudo usermod -aG iot-management alice          # root: each administrator, with their own account
# alice logs out and back in (group membership applies to new logins), then:
iotctl endpoints                               # as alice: looks up and records the IoT endpoints
```

`iotctl endpoints` is the first command that uses AWS from the management station, so it also proves the credentials work: the instance profile for `ec2`, or Roles Anywhere after 2e.

- **Removing someone** is one step: `sudo gpasswd -d alice iot-management`. Nothing on the Pis changes.

### 3. Build the image (per management station; again when the baseline or Greengrass changes)

On the management station, pin the Greengrass version and create the image bundle:

```bash
iotctl image pin-greengrass 2.2.0 <deb-url> <sha256-from-the-release-page>
iotctl image bundle > aprs-image-bundle.tar    # host-prep.sh, station.conf, management station CA, management station key, pinned .deb; no secrets
```

Then, on the workstation, copy the bundle over (`scp <you>@<management-station>:aprs-image-bundle.tar .`) and build the image one of two ways:

- **Default:** flash a build Pi with Raspberry Pi Imager, apply the bundle on it and capture the card. Steps are in [docs/OPERATIONS.md](docs/OPERATIONS.md#building-the-sd-card-image).
- **Optional:** `PIGEN_REF=<tag> image/build-pi-gen.sh --bundle aprs-image-bundle.tar` for a reproducible pi-gen build. This needs Docker on the workstation (see the [workstation software table](#administrator-workstation)).

The image has a single account, `iot-manager`, which accepts only the management station's key. Its firewall allows only the management station. It contains no per-device identity and no token.

### 4. Prepare and publish release r1

```bash
iotctl release prepare r1 --mycall N0CALL-10   # pins all four versions; AWS versions resolved once
iotctl release publish-release r1              # recipe checks, upload, register, wait for DEPLOYABLE
iotctl release render APRS-Ring0 r1            # inspect build/deploy-APRS-Ring0-r1.json (no AWS)
```

### 5. Enroll Pis

Each Pi needs a **one-time enrollment token** on its SD card. The token is a password for a single enrollment: the management station creates it and keeps only a hash of it, and the Pi presents it on first boot to ask to join the fleet. The token is created on the management station, but you write it onto the card on the workstation, where the card reader is. You copy it from one terminal to the other. Two scripts on the workstation check the token and the card for you, because a Pi with a bad token fails without any message: it has no screen.

**5a. Flash the cards (workstation).** Write the image from step 3 onto each card with Raspberry Pi Imager. Leave the card in the reader. Ubuntu mounts its boot partition at `/media/$USER/bootfs`.

**5b. Create tokens (management station).** Each token is printed once and never again. The note is how you will recognise the Pi when it asks to enroll, so say where the card goes (letters, digits, spaces and `._:/-` only).

```bash
iotctl token create --note "rack 2 card 7"                                     # one card
for n in 1 2 3; do iotctl token create --note "batch 2026-12-04 card $n"; done  # several cards: label the cards 1, 2, 3
```

**5c. Write the tokens onto the cards (workstation).** Copy the printed line or lines, then:

```bash
workstation/write-token.sh          # one card: paste the token when asked
workstation/write-tokens.sh         # several cards: paste all the lines, press Enter on an empty line,
                                    # then insert each numbered card in turn when asked
```

- **What the scripts check:** the target is a Pi boot partition; the token is complete (the same format check the Pi makes); the card doesn't already hold a token, which catches a card you forgot to swap. They read the file back after writing it.
- **What they print:** only the token id (the part before the `.`), never the secret. Match the ids against `iotctl token list` on the management station. The pasted token isn't shown on screen.
- **Another mount point:** pass it as an argument, for example `workstation/write-token.sh /mnt/e`. On WSL2, mount the card's Windows drive letter first: `sudo mount -t drvfs E: /mnt/e`.
- **Replacing a token on a card:** `workstation/write-token.sh --force`, then revoke the old token on the management station with `iotctl token revoke <id>` (the script prints the id).
- **Tokens not written** (skipped, or the batch ended early) stay valid until they expire. The batch script lists them; revoke any you won't use.
- **Eject each card** before you remove it (eject icon in the Files app). The scripts flush the file to the card, but ejecting is still the safe way to remove it.

**5d. Boot and approve (management station).** Put each card in its Pi and power it on. The Pi generates its keys and asks to be enrolled. Then:

```bash
iotctl enroll queue                            # thing, token, SSH host key fingerprint, OS, last seen
iotctl enroll show aprs-pi-1a2b3c4d
iotctl enroll approve aprs-pi-1a2b3c4d APRS-Ring0     # ◀ APPROVAL POINT: type aprs-pi-1a2b3c4d:APRS-Ring0
iotctl enroll verify aprs-pi-1a2b3c4d          # after the Pi picked up its certificate (≤ ~10 min)
```

- **Tokens:** single-use and expire after 14 days by default (`--expires-days`). The management station keeps only hashes. The Pi moves the token off the boot partition at first start and destroys it once enrolled.
- **Approval:**
  - shows who created the token, its id and its note, so you can match the request to the card you flashed
  - issues the certificate from the Pi's CSR, binds it exclusively to the thing, adds the thing to the ring, and pins the Pi's SSH host key
  - releases the certificate to the Pi
- **Refusals:** a request whose thing name is already in use, already in another group, or claimed by two tokens is refused or held as a conflict. `iotctl enroll reject <thing|token> --reason …` closes a request and revokes its token.
- **Production:** enrolling directly into `APRS-Ring1` also requires `--approve-production`.
- **Retries:** an interrupted approval is safe to re-run; it never creates a second active certificate.

### 6. First deployment and checks

```bash
iotctl release deploy APRS-Ring0 r1            # ◀ APPROVAL POINT
iotctl status aprs-pi-1a2b3c4d                 # deployments and installed components
iotctl data   aprs-pi-1a2b3c4d                 # S3 objects and today's CSV (after 10-15 minutes)
iotctl health aprs-pi-1a2b3c4d                 # core device status and recent logs
```

## Releasing a new version

1. **Change the component.** Bump `ComponentVersion` and the artifact `URI` together. Published versions are immutable; `publish` never overwrites a registered version's artifacts. If the change needs a new OS package or host setting, change `device/host-prep.sh` and roll it out with `iotctl patch` first. Recipes only check their prerequisites.
2. **Prepare and publish:** run `iotctl release prepare r2 --mycall N0CALL-10`, then `iotctl release publish-release r2`.
3. **Canary:** `iotctl release deploy APRS-Ring0 r2` ◀ APPROVAL POINT.
4. **Promotion checks:** `iotctl release verify-canary r2 <canary-thing>`. All of these must hold:
   - the thing is in `APRS-Ring0` only
   - the deployment `SUCCEEDED`
   - all four components match the manifest, and none is broken
   - the core device is `HEALTHY`
   - a fresh S3 upload exists since the deployment
5. **Production:** `iotctl release deploy APRS-Ring1 r2` ◀ APPROVAL POINT. This is refused without a canary pass for this exact manifest.

Manifests are sha256-locked. Malformed or missing values stop before any AWS call. Deployments, canary verifications and the deployment history record the person who ran them.

### Rollout, failure and rollback behavior

These settings live in `deployments/ring.template.json`:

- **Rollout rate:** 2 devices per minute, doubling after every 2 successes, up to 20 per minute.
- **Abort:** the deployment is canceled when **20%** of executions fail, once at least **2** have run. With one or two canary Pis it may never trip, so `verify-canary` is the gate.
- **Per-device rollback:** `failureHandlingPolicy: ROLLBACK` returns a failing device to its previous Greengrass component state.
- **Cancel:** `iotctl release cancel <ring>` stops a rollout. Devices that already succeeded keep that release. To roll them back, redeploy the previous manifest: `iotctl release history APRS-Ring1`, then `iotctl release deploy APRS-Ring1 r1 --rollback`.
- **What Greengrass rollback does not cover:** OS packages, firmware and the host baseline. Those change only through `iotctl patch`.
- **Keep SecureTunneling:** every release must include `aws.greengrass.SecureTunneling`. It is the only management path to the Pis.

## Operations

All commands run as `iotctl …` from your own account on the management station, and each one is audited.

| Workflow | Commands | Approval / rollback points |
|---|---|---|
| **Enrollment tokens** | `iotctl token create [--expires-days N] [--note …]`, `token list`, `token revoke <id>`, `token purge` | The secret is printed once; the management station stores only hashes. Revoking deletes the broker login |
| **Patch the OS and baseline** | `iotctl patch detect\|scan\|apply\|reboot\|verify <thing> …` | Each command runs over one secure tunnel. `scan` changes nothing. A plan pins the OS target, the `host-prep.sh` sha256 and exact package versions. `apply` asks you to type `<thing>:<plan>`. Production requires a verified canary for the same plan. Reboots are explicit |
| **Shell on a Pi** | `iotctl tunnel ssh <thing> [--minutes N]` | Opens a session as `iot-manager`, the Pi's only account, checking the pinned host key. The management station key is used on your behalf, with no forwarding and no escape character. The tunnel closes on exit |
| **Rotate a certificate** | `iotctl rotate start <thing>` → `rotate verify` → `rotate finalize` → `rotate verify` | The Pi makes the new key. If Greengrass doesn't reconnect, the Pi restores the previous pair itself. The old certificate stays ACTIVE until `finalize`, then INACTIVE (reversible); `rotate rollback` undoes. Use `rotate inventory` for expiry |
| **Revoke on compromise** | `iotctl rotate revoke <thing> <cert-id>` | Immediate and irreversible |
| **Retire a device** | `iotctl retire <thing>` (preview) → `iotctl retire <thing> --apply --confirm <thing>` | Revokes certificates, removes associations, ring membership and the core device, closes tunnels, unpins the host key and closes the enrollment record. Safe to re-run; S3 data is kept |
| **Administrators** | `usermod -aG iot-management <user>` / `gpasswd -d <user> iot-management` (root) | Removing someone takes one step and needs no device change |
| **Audit** | `iotctl audit [N]`, `/var/log/iot-fleet/audit.log`, syslog `iotctl` | Every command, with the person's account name. Tunnels, deployments and approvals are also tagged with it in AWS |

Patching is supported on `raspios:12:aarch64` (`PATCH_TARGETS`).

## Configuration

Recipe defaults can be overridden per deployment in `deployments/ring.template.json`.

| Component | Key | Default | Notes |
|---|---|---|---|
| Receiver | `Frequency` | `144.39M` | North American APRS frequency |
| Receiver | `Gain` / `PPM` | `42` / `0` | Tune for your dongle |
| Receiver | `DeviceIndex` | `0` | RTL-SDR index |
| Receiver | `MyCall` | `N0CALL` | From the manifest's `MYCALL` (validated callsign-SSID) |
| Receiver | `LogDir` | `/var/lib/aprs/logs` | Created by the host baseline |
| Uploader | `Bucket` | — | Set to `DATA_BUCKET` |
| Uploader | `Prefix` | `aprs` | Must stay `aprs`: devices may write only `aprs/thing=<own thing>/` |
| Uploader | `IntervalSec` | `300` | Upload check interval |
| Uploader | `RetentionDays` | `7` | Local days kept (only once uploaded) |

### Data layout and retention

- **Object key:** `aprs/thing=<thing>/dt=<YYYY-MM-DD>/<thing>_<YYYY-MM-DD>.csv`. `<thing>` comes from Greengrass (`AWS_IOT_THING_NAME`).
- **Versions:** each upload rewrites the day's object, and prior versions are kept for 30 days.
- **Storage class:** current objects move to Glacier Instant Retrieval after 90 days and are kept indefinitely. Retirement never deletes data.

## Security notes

- **Device identity:** each Pi generates its EC P-256 key on first boot, and the key never leaves the Pi. The management station sees only the CSR and the public certificate.
- **Enrollment authorization:** a one-time, expiring token per SD card (hashes only on the management station), plus human approval in the management station queue. A serial number or claimed ring alone authorizes nothing.
- **Network:** the Pi drops all inbound traffic and sends traffic only to the management station. The management station's DNS answers only AWS names and its own. The TLS pass-through accepts only the Pi networks and the allow-listed AWS hostnames, and it never terminates TLS.
- **Trust anchors on the Pi:** the management station CA (enrollment) and Amazon Root CA 1 (AWS, end to end), both from the image.
- **Accounts:**
  - On the Pi, `iot-manager` is the only login account: key-only, the management station key only, from localhost only. Any other login-capable account is locked by the baseline and reported as drift.
  - On the management station, people have their own accounts and `iot-management` membership. Every secret belongs to `iot-manager` (`/var/lib/iot-fleet`, 0700).
- **AWS credentials:** short-lived only, from an EC2 instance profile or IAM Roles Anywhere. `iotctl` refuses to run if any static key is configured.
- **Least privilege:**
  - `build/policies/station.json` (management station role): no IAM, no policy authoring, SSH tunnels to `aprs-pi-*` only.
  - `thing.json` and `tes.json` (devices): own topics, own S3 prefix, read-only artifacts.
- **Components:** never run as root. Packages, udev rules and the log directory come from the baseline.

## Testing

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
| `tests/test_station.sh` | management station install, `iotctl` identity and audit |
| `tests/test_lifecycle.sh` | patch, rotate, retire over a faked tunnel |
| `tests/test_tokencard.sh` | workstation token writers: format and card checks, batch order, unswapped cards |
| `tests/test_enrollsvc.py` | the full first-boot protocol between the real agent and the real management station service, in-process |

Live acceptance on a sandbox with two Pis: [docs/OPERATIONS.md](docs/OPERATIONS.md#sandbox-acceptance-sequence-two-pis).

## Troubleshooting

| Symptom | Check |
|---|---|
| `iotctl: … is not a member of iot-management` | `id` shows your groups. Log out and in after being added |
| Pi never appears in `iotctl enroll queue` | Is the token on the boot partition (`iot-enroll.token`) and not expired (`iotctl token list`)? Can the Pi reach the management station on 8884? Check `journalctl -u iot-enrolld` and the mosquitto log on the management station |
| Request shows `conflict` | Two tokens claimed one thing, or a device changed its CSR. Reject the wrong one with `iotctl enroll reject <token> --reason …` |
| Approved, but `verify` says `NOT_REGISTERED` | The Pi checks back every 30 s, backing off to 10 min. Then check that Greengrass can reach AWS through the management station (nginx stream log `/var/log/nginx/iot-fleet-stream.log`) |
| `Host key verification failed` | The Pi was re-imaged. Do not edit `known_hosts`; retire and re-enroll the device |
| Receiver/Uploader `Install` fails ("not installed") | Baseline drift: `iotctl patch scan <thing>`, then `apply` a plan |
| `iotctl: refusing to run with stored AWS keys` | Remove the key files from `/var/lib/iot-fleet/.aws`. The management station uses its instance profile or Roles Anywhere |
