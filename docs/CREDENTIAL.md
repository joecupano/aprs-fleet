# Credentials and PKI

This document describes how the fleet uses PKI: which CAs exist, what they sign, who trusts what, and how each credential is issued, renewed, rotated and revoked. It assumes you know PKI fundamentals: key pairs, X.509, CSRs, chains, EKUs and revocation. For a plain-language introduction, see [Security model](FIRST-TIME-SETUP.md#security-model).

## Overview

The fleet has three X.509 hierarchies and one set of pinned SSH keys. Each one does exactly one job, and none of them trusts another.

| Hierarchy | Root | Operated by | Issues | Relying party | Purpose |
|---|---|---|---|---|---|
| Station CA | self-signed, on the management station | the station (root) | the enrollment broker's TLS server certificate | Devices, at first boot | Devices authenticate the station before sending enrollment data |
| Roles Anywhere CA | self-signed, on the management station (on-premises VMs only) | the station (root) | the station's TLS client certificate | AWS IAM Roles Anywhere (trust anchor) | the station authenticates to AWS without long-lived keys |
| AWS IoT | Amazon's IoT CA; servers chain to Amazon Root CA 1 | AWS | one certificate per device, issued from the device's CSR | AWS IoT Core, the credentials provider, Greengrass | Devices authenticate to AWS (mutual TLS) |
| SSH (not X.509) | none; keys are pinned | the station | none | Devices (station key), the station (Device host keys) | administrator shells over IoT secure tunnels |

The station never signs a device certificate. AWS IoT never sees the station CA. Devices never trust the Roles Anywhere CA. So compromising one hierarchy doesn't give an attacker the others.

```mermaid
flowchart LR
  subgraph Station["Management station"]
    SCA["Station CA<br/>(root only)"] -->|signs| BRK["Broker cert<br/>serverAuth, 825 d"]
    RCA["Roles Anywhere CA<br/>(root only)"] -->|signs| RAC["RA client cert<br/>clientAuth, 365 d"]
    SSHK["iot-fleet SSH key<br/>ed25519"]
  end
  subgraph Dev["Edge device (Pi or NUC)"]
    DK["Device key<br/>EC P-256, made on the device"]
    HK["SSH host key<br/>ed25519, made on the device"]
  end
  subgraph AWS
    IOTCA["AWS IoT CA"] -->|signs, from the device's CSR| DC["Device cert"]
    TA["RA trust anchor"]
    ROOT["Amazon Root CA 1"]
  end
  Dev -- "trusts (image)" --> SCA
  Dev -- "trusts (image)" --> ROOT
  Dev -- "authorized_keys (image)" --> SSHK
  TA -- "is" --> RCA
  Station -- "known_hosts (pinned at enrollment)" --> HK
  DC -. "public key from" .-> DK
```

## Trust anchors

| Anchor | Installed in | How it gets there | Integrity check |
|---|---|---|---|
| Station CA certificate | each device, `/etc/iot-fleet/station-ca.pem` | built into the image from the station's `/etc/iot-fleet/public/` ([DEVICE-SETUP.md](DEVICE-SETUP.md#build-the-image)) | `workstation/image.sh bundle` checks it is a single PEM certificate. Image builders should compare the fingerprint `bundle` prints with the station's |
| Amazon Root CA 1 | each device, Greengrass `rootCaPath` | downloaded when Greengrass is pinned | SHA-256 fingerprint hard-coded in `workstation/image.sh`, file hash recorded in `artifacts.lock`, re-checked by `host-prep.sh check` |
| Roles Anywhere CA certificate | AWS, trust anchor `iot-fleet-station` | `workstation/8_create_station-role.sh rolesanywhere ca.pem` | the script checks it is a CA certificate. `install.sh` and step 8 both print its SHA-256 fingerprint so you can compare them |
| Station SSH public key | each device, `~iot-admin/.ssh/authorized_keys` | built into the image | exactly one line, `from="127.0.0.1,::1"` plus no-forwarding options, enforced by `host-prep.sh check` |
| Device SSH host keys | station, `/var/lib/iot-fleet/ssh/known_hosts` with `HostKeyAlias=<thing>` | taken from the enrollment request when the device is approved | `StrictHostKeyChecking=yes` and a fixed `UserKnownHostsFile`; no trust on first use |

## Credential inventory

| Credential | Key | Issuer | Validity | Extensions | Private key location |
|---|---|---|---|---|---|
| Station CA | EC P-256 | self | 10 years | `basicConstraints=critical,CA:TRUE`, SKI/AKI (OpenSSL `v3_ca` defaults; no `keyUsage`, no `pathlen`) | `/etc/iot-fleet/private/station-ca.key`, root, 0600 |
| Enrollment broker | EC P-256, new key each renewal | Station CA | 825 days | SAN = `STATION_HOST` (DNS or IP) + `STATION_EDGE_IP` (the address devices use); `extendedKeyUsage=serverAuth`; `basicConstraints=CA:FALSE`; random 128-bit serial | `/etc/iot-fleet/mqtt/server.key`, `root:mosquitto` 0640 |
| Roles Anywhere CA | EC P-256 | self | 10 years | `basicConstraints=critical,CA:TRUE`; `keyUsage=critical,keyCertSign,cRLSign` | `/etc/iot-fleet/private/rolesanywhere-ca.key`, root, 0600 |
| Roles Anywhere client | EC P-256, new key each renewal | Roles Anywhere CA | 365 days | `basicConstraints=critical,CA:FALSE`; `keyUsage=critical,digitalSignature`; `extendedKeyUsage=clientAuth`; random 128-bit serial | `/var/lib/iot-fleet/rolesanywhere/current/key.pem`, `iot-fleet` 0600 |
| Device certificate | EC P-256, generated on the device | AWS IoT (`CreateCertificateFromCsr`) | set by AWS IoT; `iotctl rotate inventory` reports `notAfter` | as issued by AWS IoT; CSR subject `CN=<thing>` | device, `/etc/greengrass/device.key`, 0600 |
| Station SSH key | ed25519 | — | no expiry | — | `/var/lib/iot-fleet/ssh/id_ed25519`, `iot-fleet` |
| Device SSH host key | ed25519, generated on the device | — | no expiry | — | device, `/etc/ssh/ssh_host_ed25519_key` |

In `CRED_MODE=ec2` there is no Roles Anywhere CA or client certificate. The station gets role credentials from the instance profile through IMDSv2.

No private key is ever moved between machines. The image holds only certificates and public keys, and `workstation/image.sh bundle` rejects any station file that contains `PRIVATE KEY`.

## Enrollment: binding a device's key to an identity

The device key is created on the device. The station's job is to decide, with a person approving, which thing name that key may become.

1. **First boot:** the device generates the EC P-256 device key and an ed25519 SSH host key, and builds a CSR with `CN=<thing>`. The thing name comes from the hardware: `edge-rpi-<last 8 hex of the devicetree serial>` on a Pi, `edge-nuc-<first 8 hex of sha256(SMBIOS product UUID | board serial | MAC of the first built-in wired NIC)>` on a NUC. The name is not a secret and proves nothing by itself: what binds it is the token and the person's approval (steps 3 and 5). The name is kept in `/var/lib/iot-fleet-device/thing`, so it survives later hardware additions such as a USB network adapter.
2. **Channel:** MQTT over TLS (mosquitto `tls_version tlsv1.2`) to the station's broker on port 8884. The device validates the broker chain against the station CA only (`CERT_REQUIRED`, `PROTOCOL_TLS_CLIENT`, so the hostname is checked against the SAN). The client authenticates with a username and password, not a client certificate: the one-time enrollment token.
3. **Token:** a 64-bit random ID plus a 256-bit random secret. The station stores only SHA-256 of the secret in the token record, and a PBKDF2-SHA512 hash in the broker's password file. Broker ACLs limit each token to its own topics. The token is a bearer secret and the only thing that links a request to a device someone prepared.
4. **Request checks (station):** the CSR's self-signature must verify; its CN must equal the claimed thing name; it is limited in size. The station records the CSR's SHA-256 and the SHA-256 of its public key (SPKI DER). If the same token later sends a different CSR or host key, the request is marked `conflict`.
5. **Approval (person, on the station):** `iotctl enroll approve <thing> --base <Base ring> --service <service ring>` (exactly one service per device). The confirmation string names the thing and both rings, so the person approves exactly that set. The reported OS, architecture and platform must be a supported target and match the name (`edge-rpi-…` is `aarch64`, `edge-nuc-…` is `x86_64`); they are recorded as the thing attributes `platform` and `arch`. The certificate is issued:
   - `CreateCertificateFromCsr`, created **INACTIVE**, with the ARN journalled first so a retry never issues a second certificate;
   - the station checks that the issued certificate's public key equals the CSR's;
   - the IoT policy is attached, then the certificate is bound to the thing with an `EXCLUSIVE_THING` association;
   - only then is it set **ACTIVE**.
   The device's SSH host key from the same request is pinned in `known_hosts`.
6. **Delivery:** the certificate goes back over the same authenticated TLS channel, with its SHA-256. The device accepts it only if its public key matches the device's own key, then starts Greengrass.

**Identity in AWS comes from the thing binding, not the certificate subject.** The IoT policy and the token-exchange role use `${iot:Connection.Thing.ThingName}` and `${credentials-iot:ThingName}`, which AWS resolves from the exclusive association. A certificate can't act as another thing even if its subject says so.

## Relying-party checks at run time

| Connection | Server authenticated by | Client authenticated by |
|---|---|---|
| Device → station broker (enrollment only) | broker cert chained to the station CA; SAN matches the station's edge IP (`STATION_EDGE_IP`) | enrollment token (password) |
| Device → AWS IoT Core / Greengrass / credentials provider (nucleus lite, and the jobs agent as `<thing>#jobs`) | AWS server certs chained to Amazon Root CA 1 (ATS endpoints) | device certificate (mutual TLS) |
| Device → S3, CloudWatch | AWS server certs (the device's standard CA store) | SigV4 with 1-hour credentials from the role alias |
| Station → AWS (`ec2`) | AWS server certs | SigV4 with instance-profile credentials (IMDSv2) |
| Station → AWS (`rolesanywhere`) | AWS server certs | `aws_signing_helper` signs with the client key; Roles Anywhere checks the chain against the trust anchor and returns 1-hour credentials (`--duration-seconds 3600`). The role trust policy requires `aws:SourceArn` = the trust anchor |
| Station → device SSH, inside an IoT secure tunnel | Device host key pinned at enrollment | station ed25519 key, accepted only from localhost, so only through the tunnel |

**Packages are verified on the workstation and delivered by AWS.** `workstation/hostupdate.sh` downloads them from Ubuntu's snapshot service, where apt checks Ubuntu's archive signatures and each package's hash. Each `.deb`'s SHA-256 goes into the change set's `changes.lock`. Greengrass checks the artifact digests the station registered, and the device checks each `.deb` against `changes.lock` before apt sees it. Devices never contact Ubuntu.

**The station's TLS pass-through never terminates TLS.** nginx reads only the SNI (`ssl_preread`) to route allow-listed AWS hostnames. The device's mutual TLS with AWS is end to end, so the station can't read, alter or forge it, and holds nothing that could.

## Lifecycle

| Credential | Issued | Renewed or rotated | Revoked or withdrawn |
|---|---|---|---|
| Station CA | first `install.sh` | not renewed within its 10 years. Replacing it means building new images; enrolled devices don't use it ([DEVICE-MANAGEMENT.md](DEVICE-MANAGEMENT.md#management-station-key-or-ca-change)) | rebuild images and stop using the old ones. `install.sh` refuses to create a new CA if the key is lost but the certificate exists |
| Broker certificate | `install.sh` | **automatic**: the daily root timer renews it with a new key when fewer than 30 days remain, or when the SAN would change; then mosquitto restarts | no CRL; devices trust the CA, not the leaf |
| Roles Anywhere CA | first `install.sh` (`rolesanywhere`) | not renewed within its 10 years | disable or replace the trust anchor in AWS (step 8) |
| Roles Anywhere client | `install.sh` | **automatic**: a new key and certificate when fewer than 30 days remain. The new pair is tested against AWS (`sts get-caller-identity` as `iot-fleet`) before an atomic switch of `current`. The previous pair is kept for rollback | no CRL configured; withdraw by disabling the trust anchor or the profile |
| Device certificate | enrollment approval | `iotctl rotate`, over AWS IoT Jobs (the CSR comes back in the job's status, the certificate goes out in a second job): new key on the device, new certificate, overlap while both are ACTIVE, automatic restore on the device if Greengrass doesn't reconnect, then `finalize` sets the old certificate INACTIVE (reversible) and shreds the old key. The new CSR must not reuse the current key | `iotctl rotate revoke` sets it **REVOKED** (irreversible); `iotctl retire` revokes and unbinds everything |
| Station SSH key | first `install.sh` | manual two-step baseline change through Base releases ([DEVICE-MANAGEMENT.md](DEVICE-MANAGEMENT.md#management-station-key-or-ca-change)) | remove it from the baseline |
| Device host key | first boot | regenerated only by reflashing | unpinned by `iotctl retire` |

All station renewals and failures are written to `/var/log/iot-fleet/audit.log` and syslog. `iotctl station certs` shows expiry for every station certificate, and `iotctl rotate inventory` for device certificates.

## Key custody

- **Online CA keys, separated by Unix permissions.** Both station CA keys live on the station in `/etc/iot-fleet/private` (root, 0700). The `iot-fleet` service account, which runs every `iotctl` command and holds all other secrets, **cannot read them**. Signing happens only in `renew-certs.sh`, as root, through the timer or one exact sudo rule.
- **No HSM or TPM.** Keys are software keys on disk. Back up `/etc/iot-fleet/private` encrypted ([DEVICE-MANAGEMENT.md](DEVICE-MANAGEMENT.md#backup-and-recovery)). Without the station CA key, new images can't match the existing CA; without the Roles Anywhere CA key, AWS trust has to be set up again.
- **Device keys never leave the device**, including during rotation: the pending key stays in `/var/lib/iot-fleet-device/rotation/` (0700) until it is activated or destroyed.
- **People hold no keys.** Administrators act through `iotctl`. People's AWS access is short-lived Identity Center sessions with MFA. After the setup, nobody keeps `AdministratorAccess` on the fleet account: it's granted only through approved, time-limited TEAM requests. Operators get `IoTFleetReadOnly`, and a small group gets `IoTFleetBreakGlass`, which can only stop things. Assignment changes, Organization policy changes, elevated sessions and root activity send alert emails ([FIRST-TIME-SETUP.md, Part 4](FIRST-TIME-SETUP.md#part-4-lock-down-administrator-access)).

## Design limits and known gaps

| Area | Current state | Consequence |
|---|---|---|
| Revocation for the station's own CAs | no CRL or OCSP | a compromised broker or Roles Anywhere client certificate stays valid until it expires or the CA or trust anchor is replaced. Roles Anywhere can import a CRL; this is not set up |
| Station CA profile | OpenSSL default `v3_ca` extensions: no `keyUsage`, no `pathlen:0`, no name constraints | strict validators might expect `keyUsage=keyCertSign`. The CA only ever signs one leaf type, but it isn't technically limited to that |
| Enrollment client authentication | password (bearer token), not a client certificate | anyone holding an unused token can submit a request. A person's approval is the real control, and the request shows the token's note and creator |
| CA key protection | software keys, online | root on the station can issue station certificates. This doesn't reach AWS IoT device identities, which only AWS issues |
| AWS control plane | anyone who can create Greengrass deployments or issue IoT certificates in the fleet account could run code on the devices or add a device, whatever the PKI. The fleet runs in a member account whose SCP, `IoTFleetGuardrails`, denies those actions to every principal except `IoTFleetStationRole`, administrators included | the remaining paths go through the management account: an `IoTFleetOrgAdministrator` holder or the root user could detach or edit the SCP. Both raise alerts (`iot-fleet-access-organization`, `iot-fleet-access-root`) but aren't prevented. An `AdministratorAccess` session (through TEAM) can still change the device IoT policy, the device role and its role alias, widening what devices may do but not running code on them. The station role itself is the trusted path: whoever controls the management station controls the fleet |
| Image integrity | trust anchors are checked when the image is built, but images aren't signed, and the station doesn't verify a device's baseline at enrollment | the integrity of the image's trust anchors depends on the workstation that built it. This is planned for separate work on image chain of custody |

## Related documents

- [FIRST-TIME-SETUP.md, Security model](FIRST-TIME-SETUP.md#security-model): an introduction to the same model, for readers new to PKI
- [DEVICE-SETUP.md](DEVICE-SETUP.md): the image build and the enrollment steps
- [DEVICE-MANAGEMENT.md](DEVICE-MANAGEMENT.md): rotation, revocation, station certificates, backup
- [AWS-REFERENCES.md](AWS-REFERENCES.md): AWS documentation for IoT certificates, Roles Anywhere and the credentials provider
