# Security model

This is the reasoning behind the setup in [FIRST-TIME-SETUP.md](FIRST-TIME-SETUP.md): which keys and roles exist, who proves what to whom, and what each permission allows. You don't need to read it to run the steps, but the steps use its terms. The PKI details are in [CREDENTIAL.md](CREDENTIAL.md).

## Key ideas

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
- **IAM Identity Center:** AWS's sign-in service for people, also called SSO. It gives you short-lived administrator credentials for the setup (Part 2 and Step 3.2). A *permission set* is a named set of permissions; *assigning* it to a group on an account lets that group's members sign in to that account with it.
- **AWS Organization, member account:** a group of AWS accounts under one *management account*. Each member account is fully separate: its own resources, its own permissions.
- **Service control policy (SCP):** a policy the management account attaches to a member account. It sets the most anything in that account can do, even an administrator. It doesn't apply to the management account itself.
- **TEAM (Temporary Elevated Access Management):** an open-source AWS sample application. A person asks for a permission set on an account for a stated time, an approver approves, and TEAM creates the assignment and removes it when the time is up. Every request, approval and session is logged.
- **IoT thing, thing group:** AWS IoT's record for one device, and a named group of them. The fleet uses groups as deployment rings: a canary and a production ring for each service (Step 3.8).
- **Role alias:** a name that lets a device exchange its certificate for temporary credentials for an IAM role (Step 3.6).

## Who proves what, and how

Every connection in the fleet starts with one side proving its identity to the other. The table shows each one and where its pieces come from.

| Who | Proves itself to | With | Gets permission from | Created in |
|---|---|---|---|---|
| You, the administrator doing this setup | AWS (fleet account) | Identity Center sign-in with MFA; 4-hour sessions during the setup | the `AdministratorAccess` permission set, through the `IoTFleetAdmins` group: standing during the setup, then only through approved TEAM requests (Part 5) | Part 2 |
| You, for Organization-level changes | AWS (management account) | Identity Center sign-in with MFA | the `IoTFleetOrgAdministrator` permission set, through the `IoTFleetOrgAdmins` group | Part 2 |
| Operators and break-glass users | AWS console (fleet account) | Identity Center sign-in with MFA | `IoTFleetReadOnly` (8-hour sessions) or `IoTFleetBreakGlass` (1-hour sessions), through their groups | Step 3.4 |
| Management station (EC2) | AWS | the EC2 instance profile: AWS hands the instance temporary credentials through its metadata service (IMDSv2) | `IoTFleetStationRole` | Step 3.9 (`ec2`) |
| Management station (on-premises VM) | AWS | its own certificate, signed by its own Roles Anywhere CA; AWS trusts that CA as a trust anchor | `IoTFleetStationRole` | the CA in Step 4.4; the trust anchor in Step 3.9 (`rolesanywhere`), run in Step 4.5 |
| Management station | Devices, during enrollment | its MQTT server certificate, signed by the *station CA*. Devices trust that CA because it is built into the image | — | Step 4.4; the image in [DEVICE-SETUP.md](DEVICE-SETUP.md) |
| Management station | Devices, for SSH | the `iot-fleet` SSH key, whose public half is built into the image | — | Step 4.4; the image in [DEVICE-SETUP.md](DEVICE-SETUP.md) |
| Device | management station, during enrollment | its one-time enrollment token | — | [DEVICE-SETUP.md](DEVICE-SETUP.md) |
| Device | AWS | its device certificate, issued by AWS IoT from the device's CSR when an administrator approves it | the IoT policy `IoTFleetCoreDevicePolicy`, and `GreengrassV2TokenExchangeRole` through the role alias (1-hour credentials) | Steps 3.6 and 3.7; the certificate in [DEVICE-SETUP.md](DEVICE-SETUP.md) |
| AWS | Device | AWS's own server certificates. The device trusts Amazon Root CA 1, built into the image | — | the image |

The station CA and the Roles Anywhere CA are two separate CAs, both on the management station. The station CA only vouches for the management station to the devices. The Roles Anywhere CA only vouches for the management station to AWS. Neither CA signs device certificates; AWS IoT does that.

## What each identity holds

| Identity | Where | Holds | Used for |
|---|---|---|---|
| Person (for example `alice`) | management station, own account | nothing secret | `iotctl` through `sudo -u iot-fleet`; every command is logged with the name |
| `iot-fleet` (management station service account) | `/var/lib/iot-fleet` (0700) | device SSH key, broker login, Roles Anywhere client key (if used), enrollment state | all AWS calls (short-lived role credentials) and all device sessions |
| root (management station) | `/etc/iot-fleet/private` (0700) | the station CA key and the Roles Anywhere CA key | signing the management station's own certificates, daily if due ([certificate renewal](DEVICE-MANAGEMENT.md#certificates-on-the-management-station)) |
| `IoTFleetStationRole` | AWS IAM | — | least-privilege fleet operations (`workstation/build/policies/station.json`) |
| Device certificate | device `/etc/greengrass/device.key` | private key generated on the device | AWS IoT Core, Greengrass, the device role (own S3 prefix) |
| `iot-admin` (Pi) | Device | the management station's public key only | SSH from localhost (secure tunnel), `sudo` |
| Enrollment token | Pi boot partition, NUC EFI partition or `IOT-TOKEN` stick, then the device's private state | one-time secret; the management station keeps only hashes | the first MQTT/TLS login to the management station |

## Security notes

**Credentials**

- **No long-lived AWS keys anywhere.** People sign in through Identity Center, with MFA, and receive short-lived credentials. The management station uses an EC2 instance profile or IAM Roles Anywhere, and devices use 1-hour credentials from their certificates. `iotctl` refuses to run if any static key is configured.
- **Administrator credentials stay on the workstation.** The AWS setup scripts refuse to run on the management station, which only ever holds the least-privilege `IoTFleetStationRole`.
- **No standing administrator access to the fleet.** After the setup, `AdministratorAccess` on the fleet account is granted only through TEAM: requested for a stated time, approved by someone in `IoTFleetApprovers`, and removed automatically ([Part 5](FIRST-TIME-SETUP.md#part-5-lock-down-administrator-access)). Operators get `IoTFleetReadOnly`; a small group gets `IoTFleetBreakGlass`, which can only stop things. Neither can deploy, issue certificates, open tunnels or change IAM. Every administrator or break-glass session, every Identity Center or Organization policy change, and any root user activity sends an alert email.
- **Only the management station starts things on the devices.** The service control policy `IoTFleetGuardrails` on the fleet account denies deploying, publishing components, issuing device certificates, attaching IoT policies, changing rings, creating jobs and opening tunnels to everyone except `IoTFleetStationRole`, **including administrators**. A stolen administrator session can't push software to the fleet. It also keeps the fleet account's alerts and trail out of reach of anything but an administrator session, and the account can't leave the Organization.

**Least privilege: what each step allows.** Each permission is as narrow as the job needs. You can read every policy offline with `workstation/lib/policy.sh render`.

| Resource | Allows only | Created in |
|---|---|---|
| S3 data and artifact buckets | no public access, encryption at rest, versioning, HTTPS-only requests; devices cannot write to the artifact bucket | Step 3.5 |
| `GreengrassV2TokenExchangeRole` (devices' AWS role) | read fleet component artifacts; upload under the device's own `<prefix>/thing=<thing>/` for each service data prefix; write its own Greengrass log streams | Step 3.6 |
| `IoTFleetCoreDevicePolicy` (IoT policy on each device certificate) | connect, publish and subscribe only as the thing the certificate belongs to; receive only its own tunnel notifications; use only the fleet role alias | Step 3.7 |
| `IoTFleetStationRole` (management station's AWS role) | fleet operations, with no IAM access, no policy authoring, and SSH tunnels to `edge-*` things only | Step 3.9 |
| `IoTFleetReadOnly` (people: operators) | viewing fleet things, rings, certificates, deployments, core devices, fleet logs, the APRS data and CloudTrail; no changes | Step 3.4 |
| `IoTFleetBreakGlass` (people: emergencies) | deactivating or revoking certificates, cancelling deployments, closing tunnels, disabling the station's AWS access; nothing that starts or grants anything | Step 3.4 |
| `IoTFleetGuardrails` (SCP on the fleet account) | denies, to everyone but `IoTFleetStationRole`: deployments, component versions, device certificates, IoT policy and ring changes, jobs and tunnels. Denies changes to the fleet's alerts and trail except from `AdministratorAccess`, and leaving the Organization. Stop actions stay allowed | Step 3.4 |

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
