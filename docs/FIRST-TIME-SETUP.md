# First-time setup

This document takes you from nothing to a working management station, connected to AWS and ready to enroll edge devices (Raspberry Pi and Intel NUC). Do it once, in order.

## How to follow this guide

The guide has five parts. Every action is a numbered **Step P.N**: Part *P*, step *N* within it. Each part opens with a list of its steps, and each step opens with a status line that says where it runs, what must be finished first, and how you know it worked. Everything else in this repository (the other documents, script messages and tests) refers to steps by the same numbers.

| Part | Where | What you do | Steps |
|---|---|---|---|
| [1. Workstation](#part-1-the-administrator-workstation) | your own machine | install tools, get this repository | 1.1 to 1.3 |
| [2. AWS console setup](#part-2-aws-console-setup-by-hand) | AWS console, by hand | the Organization, accounts, Identity Center, groups, users, permission sets | 2.1 to 2.9 |
| [3. AWS resources](#part-3-aws-resources-scripts) | workstation, scripts | sign in from the CLI, create the fleet's buckets, roles, policies, guardrails and alerts | 3.1 to 3.11 |
| [4. Management station](#part-4-the-management-station) | management station, and the workstation over SSH | build the server that runs the fleet | 4.1 to 4.6 |
| [5. Lock down administrator access](#part-5-lock-down-administrator-access) | AWS console and TEAM | replace standing administrator access with approved, time-limited access | 5.1 to 5.4 |

When you finish, continue with [What next](#what-next).

**Script file names are not step numbers.** The AWS scripts are named `1_…sh` to `9_…sh`, and `workstation/setup-org.sh` has no number. Part 3 gives each one a step number; the table in Part 3 maps them.

Related documents: [SECURITY-MODEL.md](SECURITY-MODEL.md) explains the keys, roles and trust (read it before Part 3 if you want the reasoning), and [TROUBLESHOOTING.md](TROUBLESHOOTING.md) lists errors and fixes.

## The three machines

| Machine | What it is | Who uses it | Holds |
|---|---|---|---|
| **Administrator workstation** | your own Ubuntu laptop, desktop or VM | the person setting up AWS and the management station | your personal AWS sign-in (short-lived), build tools, a clone of this repository |
| **Management station** | a dedicated Ubuntu 24.04 server or VM (EC2 or on-premises) | administrators, through `iotctl` only | the fleet's secrets and its AWS role. No build tools, no personal AWS credentials |
| **Raspberry Pi receivers** | the APRS receivers in the field | nobody logs in directly | each device's own private key, created on the device |

## Order at a glance

Each row finishes before the next starts.

| Step | Where | What |
|---|---|---|
| 1.1 | workstation | check requirements, install the base tools |
| 1.2 | workstation | clone this repository, run the offline tests |
| 1.3 | workstation | install the image-building tools (can wait until [DEVICE-SETUP.md](DEVICE-SETUP.md)) |
| 2.1 to 2.9 | AWS console (management account) | root MFA, the Organization and the fleet and TEAM member accounts, IAM Identity Center, MFA for every sign-in, groups, users, administrator permission sets, a sign-in check |
| 3.1 to 3.3 | workstation | AWS CLI, the `fleet` and `fleet-org` profiles, `workstation/env.sh` |
| 3.4 | workstation (management account) | permission sets for people, the service control policy, the organization trail, management-account alerts; confirm the alert emails |
| 3.5 to 3.8 | workstation (fleet account) | buckets, device role and alias, device IoT policy, deployment groups |
| 3.9 | workstation (fleet account) | the station's AWS role. **EC2 station: now. On-premises station: skip, it runs in Step 4.5** |
| 3.10 | workstation (fleet account) | fleet-account alerts; confirm the alert emails |
| 3.11 | workstation | check the result offline |
| 4.1 | management station host, workstation | install Ubuntu Server 24.04, set up SSH from the workstation |
| 4.2 | management station | clone this repository |
| 4.3 | management station | create `station.env` |
| 4.4 | management station | `sudo mgt-station/install.sh --env station.env` |
| 4.5 | workstation, then management station | **on-premises station only:** the station's AWS role with the station's CA, add the `RA_*` lines, run the installer again |
| 4.6 | management station | add administrators, `iotctl endpoints` |
| 5.1 to 5.4 | TEAM account, AWS console | deploy TEAM, set who may request and who approves, test it, remove the standing `AdministratorAccess` assignment |

---

## Part 1: The administrator workstation

The workstation is where you prepare things: you set up AWS, build device images and component artifacts, and build the management station over SSH. It is the only machine that ever holds administrator-level AWS credentials, and only for the one-time AWS setup. Details are in [Reference: the workstation](#reference-the-workstation-and-what-passes-between-machines).

Steps in this part: **1.1** check requirements and install the base tools · **1.2** get the repository · **1.3** install the image-building tools.

### Step 1.1: Check requirements and install the base tools

> **Where:** workstation · **Needs:** nothing · **Done when:** `git --version` and `python3 --version` work (the AWS CLI comes in Step 3.1)

- **Operating system:** Ubuntu 24.04 (desktop, server, a VM, or WSL2 on Windows). Other recent Debian-based systems usually work, but the commands here are tested on Ubuntu 24.04.
- **Network:** internet access (AWS, GitHub, Ubuntu package mirrors) and SSH access to the management station. The workstation does not need to be on the device network.
- **A web browser** for the AWS sign-in (IAM Identity Center opens a browser page to approve the login).

Install the base tools, which the AWS scripts and `tests/run.sh` use. Most are already on Ubuntu:

```bash
sudo apt install -y git curl unzip openssl python3 openssh-client
```

The AWS CLI is installed by a script in Step 3.1. Do not use the Ubuntu `awscli` package, which is version 1.

### Step 1.2: Get the repository

> **Where:** workstation · **Needs:** Step 1.1 · **Done when:** `tests/run.sh` ends with `ALL CHECKS PASSED`

Clone the repository on the workstation. This clone is **the workstation's clone**; the management station gets its own in Step 4.2. Everything you run on the workstation is in `workstation/`; the management station never runs or installs those files.

```bash
git clone <repo-url> aprs-fleet && cd aprs-fleet
tests/run.sh                     # all local checks; no AWS, network or device needed
```

From here on, run workstation commands from this `aprs-fleet` directory.

Every script the documentation invokes is committed executable (Git mode `100755`). On a filesystem that drops executable bits, run scripts with `bash <script>`.

### Step 1.3: Install the image-building tools

> **Where:** workstation · **Needs:** Step 1.2 · **Done when:** the packages below are installed. **Optional now:** nothing before Part 6 of [QUICK-START.md](QUICK-START.md) or [DEVICE-SETUP.md](DEVICE-SETUP.md) needs them

| For | Install | Notes |
|---|---|---|
| Edge image build | `sudo apt install -y xz-utils qemu-utils qemu-user-static binfmt-support cloud-guest-utils e2fsprogs gpg ubuntu-keyring ubuntu-cloudimage-keyring` | `workstation/image/build-image.sh` loop-mounts images and chroots into them (needs `sudo`). `qemu-user-static` lets an `x86_64` workstation run the arm64 Pi image's chroot; `qemu-utils` converts the NUC cloud image; the keyrings verify Ubuntu's signed checksums |
| Component artifacts | `sudo apt install -y binutils ubuntu-keyring` (apt, `dpkg-deb` and python3 are already there) | `workstation/components/build-artifact.sh` builds a service's self-contained per-architecture zips ([APP-MANAGEMENT.md](APP-MANAGEMENT.md#self-contained-artifacts)) |
| Writing devices | Pi: [Raspberry Pi Imager](https://www.raspberrypi.com/software/) (`sudo snap install rpi-imager`) and an SD-card reader. NUC: a USB SSD enclosure or an Ubuntu live USB, and a USB stick for tokens | See [DEVICE-SETUP.md](DEVICE-SETUP.md#3-write-the-image-workstation-or-the-nuc) |

**WSL2 note:** WSL2 works for the AWS setup. Image builds need loop devices and binfmt, which a default WSL2 kernel may not offer; a native Ubuntu workstation or VM is the safer choice. WSL2 cannot see SD-card readers by default, so run Raspberry Pi Imager on Windows instead.

---

## Part 2: AWS console setup (by hand)

**Do all of Part 2 before any script.** These are one-time steps in the AWS console, signed in as the root user or an existing IAM administrator of the account that becomes the Organization's management account. They are done by hand because they are about accounts and people: sign-in, MFA and group membership. They are not fleet resources, and every script in Part 3 depends on them. These steps assume a fresh start: an AWS account with no fleet resources in it.

The workstation scripts only *sign in* to an existing IAM Identity Center. They create no users, no groups and no accounts. If you skip Part 2, the browser sign-in in Step 3.2 asks for an Identity Center user that does not exist yet.

**The fleet lives in its own AWS account.** You use an AWS Organization with three accounts:

| Account | Holds | Who signs in |
|---|---|---|
| **management account** (the Organization's) | the Organization, IAM Identity Center, the service control policy, the organization trail. No fleet resources | rarely: Organization-level changes only |
| **fleet account** (for example `aprs-fleet`), a member | everything Steps 3.5 to 3.10 create; the management station's role | the management station (its role); people through their permission sets |
| **TEAM account** (for example `aprs-team`), a member | the TEAM application, which grants time-limited access after approval | TEAM's administrators, during its deployment and updates |

Two AWS rules make this split necessary. A service control policy never applies to the management account, so only a member account can be guarded by one. And TEAM can't grant access to the management account, or manage permission sets provisioned there ([TEAM prerequisites](https://aws-samples.github.io/iam-identity-center-team/docs/deployment/prerequisites.html)).

**How to read the navigation.** Each step starts with the console page to open, then the menu items to click, written like **Settings → Authentication**. In IAM Identity Center, the menu is the left-hand panel. The **region selector** is at the top right of the console. Steps 2.3 to 2.9 only work in the region where you enabled Identity Center (Step 2.3), so check the selector first. AWS renames console items from time to time; if a label differs, pick the nearest match.

Steps in this part: **2.1** root user · **2.2** Organization and accounts · **2.3** Identity Center · **2.4** MFA · **2.5** groups · **2.6** users · **2.7** permission sets · **2.8** assignments · **2.9** check.

### Step 2.1: Secure the root user

> **Where:** AWS console, signed in as root · **Account:** management account · **Needs:** nothing · **Done when:** the root user has MFA and no access keys

1. Go to <https://console.aws.amazon.com>, choose **Root user**, and sign in with the account's email address.
2. At the top right, click your account name and choose **Security credentials**.
3. Under **Multi-factor authentication (MFA)**, choose **Assign MFA device**, and follow the prompts (a hardware key if you have one).
4. Under **Access keys**, **Delete** any key listed.
5. Store the root credentials offline.

The root user can't be restricted or locked out, so after this setup it's for emergencies only, and any use of it sends an alert (`workstation/setup-org.sh`).

### Step 2.2: Create the Organization and the two member accounts

> **Where:** AWS console · **Account:** management account · **Needs:** Step 2.1 · **Done when:** the Organization lists the management account and two member accounts (fleet and TEAM), each with root MFA

**Create the Organization.** Go to the [AWS Organizations console](https://console.aws.amazon.com/organizations/v2/home) and choose **Create an organization**. Leave **all features** on. The account you are signed in to becomes the **management account**. AWS may email a verification link to that account's address: open it.

**Create the member accounts.** In Organizations, open **AWS accounts**, then choose **Add an AWS account → Create an AWS account**. Do it twice:
- the **fleet account**: account name `aprs-fleet`
- the **TEAM account**: account name `aprs-team`

Each needs its own email address. Leave the **IAM role name** at its default (`OrganizationAccountAccessRole`).

**Secure each new account's root user.** Go to <https://console.aws.amazon.com>, choose **Root user**, enter the new account's email address, and choose **Forgot password?** to set one. Then repeat Step 2.1 in that account (MFA, no access keys). Sign out, then sign back in to the management account for the next steps.

### Step 2.3: Enable IAM Identity Center

> **Where:** AWS console · **Account:** management account · **Needs:** Step 2.2 · **Done when:** the Identity Center dashboard shows an *organization instance*, and you have noted its region

1. **Choose the region first.** Identity Center lives in one region. It can't be moved, only deleted and recreated. Set the **region selector** (top right) to the region you want people to sign in through. It can differ from the region you deploy the fleet into.
2. Go to the [IAM Identity Center console](https://console.aws.amazon.com/singlesignon/home), signed in to the management account, and choose **Enable**.
3. Choose the **organization instance** ("Enable with AWS Organizations"). Do not choose an account instance: it cannot grant access to AWS accounts, so there would be nothing to sign in to. This is from the AWS documentation, so check it if the console offers other options.
4. On the **Dashboard**, note the region and the **AWS access portal URL**. Step 3.2 needs both.

### Step 2.4: Require MFA at every sign-in

> **Where:** AWS console · **Account:** management account · **Needs:** Step 2.3 · **Done when:** Authentication settings show MFA required at every sign-in

In the IAM Identity Center console, choose **Settings** in the left menu, open the **Authentication** tab, and under **Multi-factor authentication** choose **Configure**. Set:
- **Prompt users for MFA**: **Every time they sign in (always-on)**
- **If a user does not yet have a registered MFA device**: **Require them to register an MFA device at sign in**

Then choose **Save changes**.

### Step 2.5: Create the groups

> **Where:** AWS console · **Account:** management account · **Needs:** Step 2.3 · **Done when:** all seven groups exist with exactly these names

In the IAM Identity Center console, choose **Groups** in the left menu, then **Create group**. Enter the **Group name** and choose **Create group**. Repeat for each name in the table (`workstation/setup-org.sh` looks up the first four by name):

| Group | Who belongs | Gets |
|---|---|---|
| `IoTFleetAdmins` | the person or people doing this setup and making later planned changes | `AdministratorAccess` on the fleet account: standing during the setup, afterwards only through TEAM |
| `IoTFleetApprovers` | people who approve administrator requests. Not the same people as `IoTFleetAdmins`, so nobody approves their own request | approval of TEAM requests for the fleet account (Part 5) |
| `IoTFleetOperators` | people who watch the fleet in the console | `IoTFleetReadOnly` on the fleet account (`workstation/setup-org.sh`) |
| `IoTFleetBreakGlass` | a small group, ideally not the same people as the operators | `IoTFleetBreakGlass` on the fleet account (`workstation/setup-org.sh`), for emergencies only |
| `IoTFleetOrgAdmins` | one or two people trusted with the Organization itself | `IoTFleetOrgAdministrator` on the management account |
| `TEAMAdmins`, `TEAMAuditors` | who configures TEAM, and who reviews its logs | TEAM's own roles; you give these names when you deploy TEAM (Part 5) |

### Step 2.6: Create users

> **Where:** AWS console · **Account:** management account · **Needs:** Step 2.5 · **Done when:** you accepted the invitation email, set a password and registered MFA

1. In the IAM Identity Center console, choose **Users** in the left menu, then **Add user**.
2. Enter a **Username**, **Email address**, **First name** and **Last name** for yourself, and choose **Next**.
3. On the groups page, tick the groups for this user (for yourself during setup: `IoTFleetAdmins` and `IoTFleetOrgAdmins`), choose **Next**, then **Add user**. Repeat for anyone else.
4. AWS emails each person an invitation. Open yours, accept it, set a password, and register an MFA device when asked.

### Step 2.7: Create the two administrator permission sets

> **Where:** AWS console · **Account:** management account · **Needs:** Step 2.3 · **Done when:** both permission sets exist with the session lengths given

In the IAM Identity Center console, choose **Multi-account permissions → Permission sets** in the left menu. Look at the list first. A permission set name must be unique, so a set you made in an earlier attempt makes the console say *duplicate*. If a set below already exists, open it and fix its settings instead of creating it again.

**Permission set 1: `AdministratorAccess`.** This is the set TEAM grants on the fleet account. Its name must be exactly `AdministratorAccess`: the scripts and the service control policy match on it.
1. Choose **Create permission set → Predefined permission set → AdministratorAccess**, then **Next**.
2. Leave the name as `AdministratorAccess`. Set **Session duration** to **4 hours**: long enough for the setup without a new login. Step 5.4 lowers it to 1 hour.
3. Choose **Next**, then **Create**.

**Permission set 2: `IoTFleetOrgAdministrator`.** This one is for the management account only. TEAM can't manage a permission set that is provisioned to the management account, so the fleet's `AdministratorAccess` must never be assigned there (`workstation/setup-org.sh` warns if it is).
1. Choose **Create permission set → Custom permission set**, then **Next**. Don't use *Predefined* again: that flow fixes the name to `AdministratorAccess`, and the console says *permission set with name AdministratorAccess already exists*.
2. Under **AWS managed policies**, tick **AdministratorAccess** (the policy), then **Next**. The permissions are the same as set 1.
3. Enter the name `IoTFleetOrgAdministrator` and set **Session duration** to **1 hour**. Choose **Next**, then **Create**.

The list now shows both `AdministratorAccess` (4 hours) and `IoTFleetOrgAdministrator` (1 hour).

### Step 2.8: Assign them to groups, not to users

> **Where:** AWS console · **Account:** management account · **Needs:** Steps 2.5 to 2.7 · **Done when:** each assignment appears under AWS accounts

In the IAM Identity Center console, choose **Multi-account permissions → AWS accounts** in the left menu. The page shows the Organization as a tree. An account that sits inside an organizational unit (for example `aprs-fleet` inside `APRS-OU`) is hidden until you expand **Root** and then the unit. Make both assignments below. For each: tick the account, choose **Assign users or groups**, open the **Groups** tab and tick the group, choose **Next**, tick the permission set, choose **Next**, then **Submit**.

| Tick this account | Group | Permission set |
|---|---|---|
| the **fleet account** (`aprs-fleet`) | `IoTFleetAdmins` | `AdministratorAccess` |
| the **management account** | `IoTFleetOrgAdmins` | `IoTFleetOrgAdministrator` |

The **management account** is the account you signed in to as root to create the Organization (Step 2.2). It has its own account name, not "management account". In the tree it sits directly under **Root**, beside `APRS-OU`, not inside it. The Organizations console (**AWS accounts**) marks it **Management account**, and its account ID is the one shown at the top right of the console when you are signed in to it.

**If the Groups tab is empty,** Identity Center has no groups in this region yet. Check the region selector matches Step 2.3, and that you created the groups under **IAM Identity Center**, not **IAM**. Otherwise go back and finish Steps 2.5 and 2.6 first.

Assign to the **group**, not to your user. Step 5.4 then removes the fleet assignment in one step, and `workstation/setup-org.sh` warns if it finds `AdministratorAccess` assigned directly to a user. Your user gets both sets because Step 2.6 put it in both groups.

### Step 2.9: Check it

> **Where:** browser · **Account:** fleet and management accounts · **Needs:** Steps 2.6 to 2.8 · **Done when:** the access portal lists the fleet account with `AdministratorAccess` and the management account with `IoTFleetOrgAdministrator`

Open your **AWS access portal URL** in a browser. It is on the Identity Center **Dashboard**, under **Settings summary** (Step 2.3 noted it). Sign in as your user with the password and MFA from Step 2.6. On the **Accounts** tab, expand each account and confirm that `aprs-fleet` offers `AdministratorAccess` and the management account offers `IoTFleetOrgAdministrator`.

**You now have what Step 3.2 asks for:** the AWS access portal URL and the Identity Center region. Keep both at hand.

---

## Part 3: AWS resources (scripts)

The AWS setup, also called the bootstrap, is nine numbered scripts plus one organization-level script, `workstation/setup-org.sh`. Together they create everything the fleet needs: storage buckets, permissions, the device policy, the deployment groups, access for people, a guardrail policy and alerts. You run them **once**, from the administrator workstation, signed in as an AWS administrator. Afterwards nobody keeps administrator access to the fleet ([Part 5](#part-5-lock-down-administrator-access)). The management station and the devices get their own short-lived credentials. People get read-only or emergency-stop access, and request administrator access through TEAM when a change is planned.

Steps in this part, and the script each one runs:

| Step | Script | What it does |
|---|---|---|
| 3.1 | `workstation/1_install_aws-cli.sh` | installs AWS CLI v2 |
| 3.2 | `workstation/2_configure_credentials.sh`, then with `--org` | signs in: the `fleet` and `fleet-org` profiles |
| 3.3 | `workstation/3_create_folder-n-environment.sh` | writes `workstation/env.sh` |
| 3.4 | `workstation/setup-org.sh` | permission sets for people, guardrail policy, organization trail, alerts (management account) |
| 3.5 | `workstation/4_create_s3-buckets-n-policy.sh` | the data and artifact buckets |
| 3.6 | `workstation/5_create-token-exchange-role-n-alias.sh` | the devices' AWS role and role alias |
| 3.7 | `workstation/6_create_iot-core-device-policy.sh` | the device IoT policy |
| 3.8 | `workstation/7_create_iot-deployment-groups.sh` | the deployment rings |
| 3.9 | `workstation/8_create_station-role.sh` | the management station's AWS role (EC2: run now. On-premises VM: **skip**, Step 4.5 runs it) |
| 3.10 | `workstation/9_create_access-controls.sh` | fleet-account alerts |
| 3.11 | `workstation/lib/policy.sh render` | read every policy offline |

### Before you start Part 3

- **Where:** on the administrator workstation, from your clone of this repository (Step 1.2). Not AWS CloudShell: the scripts expect the `fleet` and `fleet-org` profiles from Step 3.2. Do **not** run them on the management station: it never holds administrator credentials, only the least-privilege `IoTFleetStationRole` that Step 3.9 creates. The scripts refuse to run there.
- **What you need:** Part 2 finished, the base tools and the clone, and a browser for the AWS sign-in in Step 3.2. Nothing here touches a device.
- **Order:** do Steps 3.1 to 3.3, then **3.4 (`workstation/setup-org.sh`) before 3.5**: it needs `workstation/env.sh` from Step 3.3 to know the fleet account, and Steps 3.5 onwards then run under its guardrails.
- **Step 3.9 depends on where the management station runs.** On **EC2**, run it now, then continue to Part 4. On an **on-premises VM (Roles Anywhere)**, skip it: it needs the station's own CA certificate, which the station creates when it is installed. Step 4.5 runs it.
- **Step 3.10 doesn't depend on the management station.** Run it after Step 3.8 (or 3.9), before Part 4, so the alerts are working while you build the station.
- **Interactive steps:** only 3.1 (your `sudo` password) and 3.2 (the browser sign-in). Steps 3.4 and 3.10 take the alert email address as an argument. The rest ask nothing: they read `workstation/env.sh` and your `fleet` SSO session. All can be re-run safely. Each stops at the first error. The scripts, and the profiles Step 3.2 creates, turn off the AWS CLI pager. If a command you type yourself ends at a `:` prompt (a profile made before this change), that is the pager: press `q`, and run `aws configure set cli_pager "" --profile fleet` (and `--profile fleet-org`) to stop it. Some print little on success, so check AWS or re-run to confirm.

### Step 3.1: Install the AWS CLI

> **Where:** workstation · **Account:** none · **Needs:** Step 1.1 · **Done when:** `aws --version` prints version 2.x

- **Run:** `workstation/1_install_aws-cli.sh`
- **Does:** downloads the official AWS CLI v2 installer for your CPU (x86_64 or aarch64) into a temporary folder, installs or updates it under `/usr/local`, prints `aws --version`, and deletes the temporary files. If `curl` or `unzip` is missing, it installs them with `apt-get` first.
- **Asks:** your `sudo` password (for the install, and for `apt-get` if a tool is missing). Nothing else.
- **Changes in AWS:** nothing. It does not need AWS credentials.

### Step 3.2: Sign in from the workstation

> **Where:** workstation, with a browser · **Account:** fleet, then management · **Needs:** **Part 2** (an accepted Identity Center user with the permission sets assigned) and Step 3.1 · **Done when:** the script prints your account ID with `sts get-caller-identity`, first for the `fleet` profile and then for `fleet-org`

- **Run:** `workstation/2_configure_credentials.sh`, then `workstation/2_configure_credentials.sh --org`
- **Does:** runs `aws configure sso --profile fleet` to create a CLI profile named `fleet` that uses IAM Identity Center and signs in to the **fleet account**. It opens your browser for you to approve the login, then runs `aws sts get-caller-identity` to prove the credentials work. If the `fleet` profile already exists, it only logs in again (`aws sso login`). With `--org` it does the same for a second profile, `fleet-org`, which signs in to the **management account**. Only `workstation/setup-org.sh` uses `fleet-org`.
- **Changes in AWS:** nothing. It only writes `~/.aws/config` and a short-lived token cache on your workstation.
- **If the browser asks for an identity you don't have:** Part 2 isn't finished. The page wants an Identity Center *user* (not an IAM user or the root user). Do Steps 2.5 to 2.8 first.

Run the script **twice**, once for each account. Each run asks the prompts below, and the second run needs a different account and permission set:

```bash
workstation/2_configure_credentials.sh          # fleet: the fleet account
workstation/2_configure_credentials.sh --org    # fleet-org: the management account
```

**Where to find the answers to the script's prompts:**

| Prompt | What to enter | Where to find it |
|---|---|---|
| SSO session name | any name you like, for example `fleet`. It labels the login session on your workstation only. Use the same name for both profiles, so one sign-in serves both | you choose it |
| SSO start URL | the **AWS access portal URL**, like `https://d-xxxxxxxxxx.awsapps.com/start` | IAM Identity Center console → **Dashboard**, under *Settings summary* (also under **Settings**). Use the access portal URL, not the console sign-in URL. You can change the `d-xxxxxxxxxx` part to a friendlier alias in **Settings** |
| SSO region | the region where you enabled IAM Identity Center | shown at the top right of the IAM Identity Center console, and under **Settings** |
| SSO registration scopes | press Enter to accept the default | none needed |
| *(browser opens)* | sign in as your user and approve the request. Then choose the **fleet account** and `AdministratorAccess` for `fleet`, or the **management account** and `IoTFleetOrgAdministrator` for `fleet-org` | your invitation email set the password and MFA |
| CLI default client Region | the region to deploy the fleet into, for example `us-east-1`. This is separate from the SSO region. Enter a region, don't leave it blank (a blank region breaks commands you type by hand: `Invalid endpoint: https://iot..amazonaws.com`). Keep it the same as `AWS_REGION` in `workstation/env.sh` (Step 3.3, default `us-east-1`) | you choose it |
| CLI default output format | `json` | you choose it |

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

### Step 3.3: Create `workstation/env.sh`

> **Where:** workstation · **Account:** fleet · **Needs:** Step 3.2 · **Done when:** `workstation/env.sh` exists and `source workstation/env.sh` prints no error

- **Run:** `workstation/3_create_folder-n-environment.sh`
- **Does:** creates the working folders in `workstation/` (`iam/`, `iot/`, `releases/`, `build/`, and `ssh/` with mode 0700) and writes `workstation/env.sh`, which holds the resource names every later script uses: the `fleet` profile, the region (default `us-east-1`), your account ID (looked up with `aws sts get-caller-identity`), the two bucket names (`iot-fleet-data-<account>` and `iot-fleet-artifacts-<account>`), the token-exchange role and alias names, and the device policy name. An existing `workstation/env.sh` is kept unless you pass `--force`.
- **Asks:** nothing. To use a region other than `us-east-1`, run `export AWS_REGION=<region>` before this script, or edit `workstation/env.sh`.
- **Changes in AWS:** nothing (read-only identity and Organization lookups).
- **Refuses** if the `fleet` profile signs in to the Organization's management account, or to an account that isn't in an Organization. Re-run Step 3.2 and choose the fleet account. Steps 3.3 and 3.10 both check this.
- **Note:** `workstation/env.sh` is not committed to Git, because it contains your account ID.

### Step 3.4: Apply the organization controls

> **Where:** workstation · **Account:** management (it reads the fleet account from `workstation/env.sh`) · **Needs:** Steps 3.2 and 3.3, and the groups from Step 2.5 · **Done when:** the script prints `Done`, and you confirmed the subscription email

- **Run:** `workstation/setup-org.sh --alert-email you@example.com` (use your real address)
- **In short:** it creates two permission sets, a guardrail policy on the fleet account, an organization CloudTrail trail and four alert rules, all in the management account. It takes a minute or two. Look for `Done` at the end, then confirm the subscription emails (one per region). Until you do, no alerts arrive. These are the **management account's** alerts: Step 3.10 sends a second, separate set for the fleet account, so expect two sets of confirmation emails.

Run it now, after Step 3.3 and before Step 3.5. It needs both profiles signed in: `fleet` (the fleet account, through `workstation/env.sh`) and `fleet-org` (the management account). Every change it makes is in the **management account**; it only reads `workstation/env.sh` to learn the fleet account. Don't `export AWS_PROFILE=fleet-org`: it refuses, because `workstation/env.sh` must resolve the fleet account through `fleet`.

- **Checks first, and stops before changing anything if one fails:** `fleet-org` is the Organization's management account; the fleet account is an active member of it and isn't the management account; IAM Identity Center has the groups `IoTFleetAdmins`, `IoTFleetApprovers`, `IoTFleetOperators` and `IoTFleetBreakGlass`.
- **Permission sets** in IAM Identity Center, each assigned to its group **on the fleet account**:

  | Permission set | Group | Session | Allows |
  |---|---|---|---|
  | `IoTFleetReadOnly` | `IoTFleetOperators` | 8 hours | viewing fleet things, rings, certificates, deployments, core devices, the `/aws/greengrass/*` logs, every service's data (its data prefix in the data bucket) and CloudTrail event history |
  | `IoTFleetBreakGlass` | `IoTFleetBreakGlass` | 1 hour | setting certificates INACTIVE or REVOKED, cancelling deployments, closing tunnels, disabling the station's Roles Anywhere trust anchor or detaching its EC2 instance profile |

  Neither can deploy, publish components, issue certificates, open tunnels, or change IAM or policies. One limit: IAM can't restrict `iot:UpdateCertificate` to INACTIVE or REVOKED, so break-glass could also reactivate an INACTIVE certificate. Every break-glass session sends an alert. The policies are generated from `workstation/env.sh` into `workstation/build/policies/access-readonly.json` and `access-breakglass.json`. You can read them offline with `workstation/lib/policy.sh render` (Step 3.11).
- **Service control policy `IoTFleetGuardrails`**, attached to the fleet account only (it turns on SCPs in the Organization first if they're off). Generated into `workstation/build/policies/fleet-scp.json`:
  - **only `IoTFleetStationRole`** may create deployments or component versions, issue certificates from a CSR, attach IoT policies or thing principals, add things to rings, create jobs, or open tunnels. Administrators can't either, which is the point: the only way to deploy to, enroll or tunnel into the devices is through `iotctl` on the management station. The other ways to get a working device certificate (creating or registering certificates, the older policy-attach call, bulk and fleet provisioning) and taking over an open tunnel are denied to everyone; the station doesn't use them.
  - It doesn't cover what an administrator legitimately changes in Steps 3.6 and 3.7: the device role, its role alias and the device IoT policy. An administrator session can still widen what devices may do in AWS, but not run code on them.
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
- **Reports:** how `AdministratorAccess` is assigned on the fleet account (warning if it's assigned directly to a user), a warning if it's assigned on the management account, and whether TEAM's account is registered as Identity Center's delegated administrator yet (it's done in Step 5.1).
- **Asks:** nothing. Afterwards, **confirm the subscription email** AWS sends to that address, one per region. Until you do, no alerts arrive.
- **Options:** `--profile <name>` if your management-account profile isn't `fleet-org`. `--fleet-account <id>` names the fleet account directly, so the `fleet` profile isn't used: needed when you re-run it after Step 5.4 without fleet-account access. It reads the Identity Center region from that profile; set `IDC_REGION=<region>` to override.
- **Re-running:** safe. Existing objects are kept and the policies are applied again. Re-running sends Identity Center and Organization alerts, because the policies are written again. That's expected, and it's a useful test that alerts arrive.

### Step 3.5: Create the S3 buckets

> **Where:** workstation · **Account:** fleet · **Needs:** Step 3.4 · **Done when:** `workstation/4_create_s3-buckets-n-policy.sh --verify` passes

- **Run:** `workstation/4_create_s3-buckets-n-policy.sh`
- **Does:** creates the two S3 buckets (or keeps them if they exist) and applies the same settings to both: all public access blocked, default encryption (SSE-S3, AES-256), versioning on, and a bucket policy that refuses non-HTTPS requests. The artifact bucket also denies writes from the device role. The data bucket gets a lifecycle rule for all service data: objects move to Glacier Instant Retrieval after 90 days and are kept, and overwritten versions expire after 30 days. It then reads every setting back and fails if any is missing.
- **Asks:** nothing. `workstation/4_create_s3-buckets-n-policy.sh --verify` only checks the settings and changes nothing.
- **Creates in AWS:** two S3 buckets, their bucket policies and lifecycle rule.

### Step 3.6: Create the device role and role alias

> **Where:** workstation · **Account:** fleet · **Needs:** Step 3.5 · **Done when:** the script ends without an error

- **Run:** `workstation/5_create-token-exchange-role-n-alias.sh`
- **Does:** creates the IAM role `GreengrassV2TokenExchangeRole`, which the devices use to obtain short-lived AWS credentials from their certificates. Its inline policy `IoTFleetTESScoped` is the complete list of what device software can do in AWS: read fleet component artifacts only, upload only under its own `<prefix>/thing=<thing>/` for each service `DATA_PREFIX` in `mgt-station/services/`, and write only its own Greengrass log streams. Re-run it after adding a service that uploads data. It then creates the IoT role alias `GreengrassV2TokenExchangeRoleAlias` (credentials last 1 hour), which is the name devices use to ask for that role.
- **Asks:** nothing.
- **Creates in AWS:** one IAM role with one inline policy, and one IoT role alias.

### Step 3.7: Create the device IoT policy

> **Where:** workstation · **Account:** fleet · **Needs:** Step 3.6 · **Done when:** the script ends without an error

- **Run:** `workstation/6_create_iot-core-device-policy.sh`
- **Does:** creates the IoT policy `IoTFleetCoreDevicePolicy`, which is attached to each device's own certificate when it enrolls. Every permission is bound to the thing that certificate is attached to, so a device can connect, publish and subscribe only as itself, receive only its own secure-tunnel notifications, and use only the fleet role alias. If the policy exists and differs, it adds a new default version and prunes the oldest non-default version when the limit of 5 is reached.
- **Asks:** nothing.
- **Creates in AWS:** one IoT policy. It is attached to nothing yet.

### Step 3.8: Create the deployment rings

> **Where:** workstation · **Account:** fleet · **Needs:** Step 3.7 · **Done when:** the script ends without an error

- **Run:** `workstation/7_create_iot-deployment-groups.sh`
- **Does:** creates the IoT thing groups used as deployment rings, two for each service in the registry (`mgt-station/services/`).
  - Base gets `Base-Canary` and `Base-Prod`; APRS gets `APRS-Canary` and `APRS-Prod`.
  - Every device belongs to exactly one Base ring, plus exactly one service ring: a device runs one service.
  - Existing groups are left unchanged.
  - Re-run it after adding a service ([APP-MANAGEMENT.md](APP-MANAGEMENT.md#adding-a-service)).
- **Asks:** nothing.
- **Creates in AWS:** empty thing groups, tagged `fleet=iot-fleet`.
- **Next:** EC2 station, Step 3.9. **On-premises (Roles Anywhere) station, skip Step 3.9 and go to Step 3.10.**

### Step 3.9: Create the management station's AWS role

> **Decide first: where will the management station run?**
>
> - **On EC2:** do this step now.
> - **On an on-premises VM (IAM Roles Anywhere): SKIP this step and go to Step 3.10.** The step needs the station's own CA certificate, which doesn't exist until you install the station in Part 4. **Step 4.5 runs this script for you.** Nothing is missing if you skip it now.

> **Where:** workstation · **Account:** fleet · **Needs:** Step 3.8. **EC2 station: do it now. On-premises station: skip; Step 4.5 does it** · **Done when:** EC2: the script prints a reminder to attach `IoTFleetStationProfile` to the instance. On-premises: nothing to do now

- **Run:** `workstation/8_create_station-role.sh ec2` or `workstation/8_create_station-role.sh rolesanywhere ca.pem`
- **Does:** creates the IAM role `IoTFleetStationRole` with the least-privilege policy `workstation/build/policies/station.json` (no IAM access, no policy authoring, and SSH tunnels to `edge-*` only). It then lets the management station obtain short-lived credentials for that role. Which form you run depends on where the management station lives:
  - **`ec2`:** creates the instance profile `IoTFleetStationProfile`. Afterwards, attach it to the management station's EC2 instance, with IMDSv2 required (the script prints a reminder).
  - **`rolesanywhere ca.pem`:** for an on-premises VM. `ca.pem` stands for the path to the management station's CA certificate file; type the real path, without angle brackets (bash treats `<` as a redirect). The script checks that the file is a CA certificate, creates the IAM Roles Anywhere trust anchor `iot-fleet-station` from it, and creates the profile `iot-fleet-station`. It then prints three lines, `RA_TRUST_ANCHOR_ARN`, `RA_PROFILE_ARN` and `RA_ROLE_ARN`, which you put into `station.env` on the management station. **Run this only in Step 4.5**, after the management station is installed, because the CA certificate comes from the management station.
- **Asks:** nothing. It takes the CA certificate path as an argument, not as a prompt.
- **Creates in AWS:** one IAM role with one inline policy, plus either an instance profile or a trust anchor and profile. No access keys are created.

### Step 3.10: Create the fleet-account alerts

> **Where:** workstation · **Account:** fleet · **Needs:** Step 3.8 (or 3.9) · **Done when:** you confirmed the subscription email

- **Run:** `workstation/9_create_access-controls.sh --alert-email you@example.com` (use your real address)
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

### Step 3.11: Check the result

> **Where:** workstation · **Account:** none · **Needs:** Steps 3.5 to 3.10 · **Done when:** the rendered policies read as expected

Run `workstation/lib/policy.sh render` to write every policy this part uses, including the two permission-set policies and the service control policy, to `workstation/build/policies/` and read them offline. It needs no AWS access. `workstation/4_create_s3-buckets-n-policy.sh --verify` re-checks the bucket settings in AWS without changing anything.

---

## Part 4: The management station

Do these steps in order. Each one says which machine it runs on: the **workstation** or the **management station**. The management station is not a development machine: **never install compilers, `cmake`, `-dev` packages or other build tools on it.**

Steps in this part: **4.1** host and SSH · **4.2** clone · **4.3** `station.env` · **4.4** install · **4.5** Roles Anywhere handoff (on-premises only) · **4.6** administrators and endpoints.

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

### Step 4.1: Prepare the host and SSH access

> **Where:** management station host, then workstation · **Needs:** Part 3 (Step 3.9 too, if EC2) · **Done when:** `ssh <you>@<management-station>` logs in without a password

You set up the management station from the workstation over SSH.

1. Install Ubuntu Server 24.04 on the management station host and create your own administrator account with `sudo` rights (the installer's first user is fine).
2. On the workstation, create an SSH key if you don't have one, and copy it to the management station:

   ```bash
   ssh-keygen -t ed25519                      # press Enter to accept the default file; set a passphrase
   ssh-copy-id <you>@<management-station>     # asks for your password on the management station once
   ssh <you>@<management-station>             # should now log in without a password
   ```

### Step 4.2: Get the repository on the management station

> **Where:** management station · **Needs:** Step 4.1 · **Done when:** `cd aprs-fleet` works on the management station

**Get this repository** onto the management station (`git clone <repo-url> aprs-fleet`, then `cd aprs-fleet`). Every later command on the management station runs from this clone. Install nothing else by hand: `install.sh` (Step 4.4) installs AWS CLI v2 and the other tools. Don't run the scripts in `workstation/` here.

### Step 4.3: Create `station.env`

> **Where:** management station (values come from the workstation) · **Needs:** Step 4.2, and `workstation/env.sh` from Step 3.3 · **Done when:** `station.env` has no placeholder values left

In the clone: `cp mgt-station/station.env.example station.env`, then edit it. The example's values (account `111122223333`, `iot-mgmt.example.net`, `192.0.2.x`) are placeholders and must all be replaced. The file holds no secrets. `install.sh` refuses it if it contains AWS access keys or a `EDGE_NETWORKS` of `0.0.0.0/0`.

Keep this file in the clone: it is the master copy. `install.sh` copies it to `/etc/iot-fleet/station.env` on every run, so make later changes here and re-run `install.sh`.

| Setting | Value | Where to get it |
|---|---|---|
| `AWS_REGION`, `ACCOUNT_ID`, `DATA_BUCKET`, `ART_BUCKET`, `TES_ROLE`, `TES_ALIAS`, `DEVICE_POLICY` | the same values as in `workstation/env.sh` | `workstation/env.sh` on the administrator's workstation (written by Step 3.3). Copy those lines; do not copy `workstation/env.sh` itself, which also holds your SSO profile |
| `STATION_HOST` | the management station's own name (or IP), used in its certificates and by administrators. Devices do not use it | your network |
| `STATION_EDGE_IP` | the management station's own address on the edge device network. Devices reach the station only by this IP (it is built into the image); DNS, NTP, enrollment and the TLS pass-through listen here | your network (`ip addr` on the management station) |
| `DEVICE_EXTRA_BUCKETS` (optional) | AWS-owned S3 buckets Greengrass downloads AWS-provided component artifacts from, comma-separated. Leave unset at first; the lab shows the names ([TESTING.md](TESTING.md)) | the SNI log after the first Base deployment |
| `EDGE_NETWORKS` | the networks the edge devices connect from, as comma-separated CIDRs, never `0.0.0.0/0` | your network |
| `STATION_ENROLL_PORT` | `8884`, unless you have a reason to change it | leave as is |
| `CRED_MODE` | `ec2` if the management station is an EC2 instance, `rolesanywhere` if it is an on-premises VM | where it runs; it must match the Step 3.9 form you use |
| `RA_TRUST_ANCHOR_ARN`, `RA_PROFILE_ARN`, `RA_ROLE_ARN` | Roles Anywhere only. **Leave them out of the first run** | printed by Step 4.5 |
| `SUDO_NOPASSWD` | `0` (default) means administrators type their password for `sudo`; `1` skips it | your policy |

The IoT endpoints are not set here. `iotctl endpoints` looks them up and records them in Step 4.6.

### Step 4.4: Run the installer

> **Where:** management station · **Needs:** Step 4.3 · **Done when:** EC2: the run is complete. On-premises: the run ends with the expected warning

```bash
sudo mgt-station/install.sh --env station.env
```

- **`CRED_MODE=ec2`:** this run is complete. Make sure the instance profile from Step 3.9 is attached to the instance, then go to Step 4.6.
- **`CRED_MODE=rolesanywhere`:** this first run installs everything and creates the management station's Roles Anywhere CA (`/etc/iot-fleet/rolesanywhere-ca.pem`). It ends with a warning that AWS access is not configured yet. That is expected; continue with Step 4.5.

The installer also creates the management station's CAs (keys in `/etc/iot-fleet/private`, root only), publishes the public files that Pi images need in `/etc/iot-fleet/public/` (for the workstation to copy; the station builds no images), issues its certificates, and turns on `iot-fleet-renew-certs.timer`, which renews them automatically before they expire ([DEVICE-MANAGEMENT.md](DEVICE-MANAGEMENT.md#certificates-on-the-management-station)).

Re-running `install.sh` is always safe. It keeps the CAs, keys, tokens and state.

### Step 4.5: Roles Anywhere handoff (on-premises VM only)

> **Where:** workstation, then management station · **Account:** fleet · **Needs:** Step 4.4 · **Done when:** the second installer run finishes without the warning

Step 3.9 was deferred until now because it needs the CA that Step 4.4 created. Only the public CA certificate and three ARNs cross between the machines; no secrets do.

1. **Workstation:** fetch the CA certificate and run the Step 3.9 script. The file is public (mode 0644), so no `sudo` is needed. `ssh … sudo cat` does not work here, because `sudo` cannot ask for a password without a terminal.

   ```bash
   scp <you>@<management-station>:/etc/iot-fleet/rolesanywhere-ca.pem ca.pem
   workstation/8_create_station-role.sh rolesanywhere ca.pem     # prints RA_TRUST_ANCHOR_ARN, RA_PROFILE_ARN, RA_ROLE_ARN
   ```
2. **Management station:** add the three printed `RA_*` lines to `station.env`, then run the installer again:

   ```bash
   sudo mgt-station/install.sh --env station.env
   ```
   This run writes the AWS configuration for the `iot-fleet` service account and finishes without the warning.

### Step 4.6: Add administrators and record the IoT endpoints

> **Where:** management station · **Needs:** Step 4.4 (and 4.5 for on-premises) · **Done when:** `iotctl endpoints` prints the endpoints, which also proves the station's AWS credentials work

```bash
sudo usermod -aG iot-management alice          # root: each administrator, with their own account
# alice logs out and back in (group membership applies to new logins), then:
iotctl endpoints                               # as alice: looks up and records the IoT endpoints
```

`iotctl endpoints` is the first command that uses AWS from the management station, so it also proves the credentials work: the instance profile for `ec2`, or Roles Anywhere after Step 4.5.

Adding and removing administrators later is covered in [DEVICE-MANAGEMENT.md](DEVICE-MANAGEMENT.md#administrators).

---

## Part 5: Lock down administrator access

Do this once the management station works (Step 4.6). Day-to-day work happens through `iotctl` on the management station, which never uses Identity Center. Administrator access to the fleet account then comes only through **TEAM**: a member of `IoTFleetAdmins` asks for `AdministratorAccess` for a stated time and reason, a member of `IoTFleetApprovers` approves, and TEAM creates the assignment and removes it when the time is up. Nobody needs the root user for it.

TEAM is an open-source AWS sample, not a managed AWS service: you deploy it, and you keep it updated. Its documentation is the reference for deploying and running it. This part only says what to choose for this fleet.

Steps in this part: **5.1** deploy TEAM · **5.2** set who may request and approve · **5.3** test a request · **5.4** remove the standing assignment. Reference sections follow ([the management account](#the-management-account), [when you need administrator access again](#when-you-need-administrator-access-again), [break-glass](#break-glass-when-the-management-station-is-down)).

### Step 5.1: Deploy TEAM

> **Where:** AWS console and TEAM's own tooling · **Account:** management and TEAM · **Needs:** Step 4.6 · **Done when:** TEAM opens, and `workstation/setup-org.sh` reports the TEAM account as Identity Center's delegated administrator when re-run

Follow TEAM's own guide, in order: [Prerequisites](https://aws-samples.github.io/iam-identity-center-team/docs/deployment/prerequisites.html), then [Deployment process](https://aws-samples.github.io/iam-identity-center-team/docs/deployment/deployment_process.html). For this fleet:

- **Deploy into the TEAM account** (`aprs-team`), never the management account or the fleet account. TEAM's prerequisites register it as the delegated administrator for IAM Identity Center, CloudTrail Lake and account management, and create an organization event data store in it. These registrations are made from the management account, with your `IoTFleetOrgAdministrator` access. Registering a delegated administrator through Organizations raises an `iot-fleet-access-organization` alert; whether every registration path is logged as that event is on the [live-validation list](TESTING.md#behavior-that-needs-live-validation).
- **Groups:** give `TEAMAdmins` and `TEAMAuditors` from Step 2.5 when TEAM's deployment asks for its admin and auditor groups.
- **CLI profiles:** TEAM's deployment uses its own profiles for the management account and the TEAM account. `fleet-org` works for the management account. Add one for the TEAM account the same way (`aws configure sso`), choosing the TEAM account.
- Afterwards, `workstation/setup-org.sh` reports the TEAM account as Identity Center's delegated administrator when you re-run it.

### Step 5.2: Set who may request and who approves

> **Where:** TEAM · **Account:** fleet · **Needs:** Step 5.1 · **Done when:** the eligibility and approver policies exist

Sign in to TEAM as a member of `TEAMAdmins` and follow TEAM's [administrator guide](https://aws-samples.github.io/iam-identity-center-team/docs/guides/admin.html):

- **Eligibility policy:** Entity type **Group**, `IoTFleetAdmins`; Accounts: **the fleet account** only; Permissions: **AdministratorAccess**; Max duration: as short as your changes need (for example 2 hours); Approval required: **yes**.
- **Approver policy:** Entity type **Account**, the fleet account; Approver Groups: **`IoTFleetApprovers`**.

Don't make anyone eligible for the management account: TEAM can't grant it. Leave `IoTFleetReadOnly` and `IoTFleetBreakGlass` as standing assignments. Break-glass must work when nobody is around to approve.

### Step 5.3: Test a request end to end

> **Where:** TEAM and the access portal · **Account:** fleet · **Needs:** Step 5.2 · **Done when:** an approved request gave you `AdministratorAccess` on the fleet account, and the alert arrived

Before removing the standing assignment, while you can still fix things:

1. As a member of `IoTFleetAdmins`, request `AdministratorAccess` on the fleet account for a short time.
2. As a member of `IoTFleetApprovers`, approve it.
3. When TEAM shows the request as active, sign in through the AWS access portal and check that `AdministratorAccess` on the fleet account works. An `iot-fleet-access-elevated-session` alert arrives from the fleet account.
4. End the session early in TEAM, or wait for it to expire, and check that the assignment is gone from the access portal.

### Step 5.4: Remove the standing assignment

> **Where:** AWS console · **Account:** management · **Needs:** Step 5.3 passed · **Done when:** the `DeleteAccountAssignment` alert arrived and `iotctl endpoints` still works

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

- **Fleet account** (Steps 3.5 to 3.10 again when an update changes a policy; Step 3.9 for a new or replaced Roles Anywhere CA, or a second management station; undoing a break-glass action): request `AdministratorAccess` in TEAM, get it approved, then on the workstation run `aws sso login --profile fleet` (add `--use-device-code` without a local browser) and make the change. End the request in TEAM when you're done.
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

## Reference: the workstation, and what passes between machines

### What the workstation is for

The workstation is where you **prepare** things: you set up AWS, build device images and component artifacts, and set up the management station over SSH. It is the only machine that ever holds administrator-level AWS credentials, and only for the one-time AWS setup. Once the management station is running, day-to-day fleet work happens on the management station, not here.

| Function | When | Where documented |
|---|---|---|
| Sign in to AWS as an administrator and create the fleet's AWS resources (S3 buckets, IAM roles, IoT policy and groups, permission sets, the service control policy and alerts) | once, at the start; afterwards only for planned changes, with administrator access requested and approved through TEAM | [Parts 2 and 3](#part-2-aws-console-setup-by-hand), [Part 5](#part-5-lock-down-administrator-access) |
| Connect over SSH to a fresh Ubuntu 24.04 server or VM and turn it into the management station: copy files to it and run the installer there | once per management station | [Part 4](#part-4-the-management-station) |
| Roles Anywhere only: fetch the management station's public CA certificate and register it in AWS | once per management station | [Step 4.5](#step-45-roles-anywhere-handoff-on-premises-vm-only) |
| Build edge images (Pi and NUC), start to finish: pin the Ubuntu base images and Greengrass, create a bundle per platform from the management station's public identity (`workstation/image.sh`), then build each image with `workstation/image/build-image.sh`. The management station takes no part | when the device baseline, a base image, Greengrass or the management station's key, CA or address changes | [DEVICE-SETUP.md](DEVICE-SETUP.md) |
| Write each device's image (Pi card or NUC disk) and its one-time enrollment token (`workstation/write-token.sh`, `workstation/write-tokens.sh`) | for each new device | [DEVICE-SETUP.md](DEVICE-SETUP.md) |
| Build a service's self-contained component artifacts (`workstation/components/build-artifact.sh`) | when a component's bundled programs change | [APP-MANAGEMENT.md](APP-MANAGEMENT.md#self-contained-artifacts) |
| Edit and test this repository's code (`tests/run.sh`) before the management station picks it up | whenever you change code | [TESTING.md](TESTING.md) |

**What the workstation never does:**

- It never connects to a device. Devices accept connections only from the management station.
- It never runs `iotctl` or holds fleet secrets (the management station's keys, enrollment tokens or device certificates).
- It is never the management station itself. Keep the two machines separate so your personal administrator credentials and the build tools never sit next to the fleet's secrets.

**What the management station never does:** build device images or component artifacts, or hold their build tools. It only publishes the public files the image needs (`/etc/iot-fleet/public/`).

### What passes between the workstation and the management station

Only these items. The enrollment tokens are the only secrets, and they travel only by copy and paste, never in a file:

| Item | Direction | Why |
|---|---|---|
| AWS names from `workstation/env.sh` (region, account ID, bucket names, role names) | workstation → management station | typed into `station.env` (Step 4.3) |
| `rolesanywhere-ca.pem` | management station → workstation | Roles Anywhere only. This is a CA *certificate*: a public file that lets AWS check the management station's identity. Its private key never leaves the management station (Step 4.5) |
| `RA_TRUST_ANCHOR_ARN`, `RA_PROFILE_ARN`, `RA_ROLE_ARN` | workstation → management station | Roles Anywhere only. These are AWS resource names, not passwords (Step 4.5) |
| the management station's public identity: `/etc/iot-fleet/public/` (`station-ca.pem`, `station-key.pub`, `station.conf`, `host-prep.sha256`) | management station → workstation | copied by `workstation/image.sh bundle` as input to the image build, which happens entirely on the workstation ([DEVICE-SETUP.md](DEVICE-SETUP.md)). All public: no private keys |
| enrollment tokens | management station → workstation | **secret**, one per device. Copied from the `iotctl token create` output and pasted into `workstation/write-token.sh` or `workstation/write-tokens.sh` ([DEVICE-SETUP.md](DEVICE-SETUP.md)) |
