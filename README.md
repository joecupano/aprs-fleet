# IoT Fleet

A fleet of edge devices managed with **AWS IoT Greengrass nucleus lite**.
- **Services:** the devices run *services*. A service is a set of Greengrass components, released and staged on its own rings. Each device runs exactly one service: APRS on one device, ADS-B on another.
- **APRS** is the first service: the device listens on 144.390 MHz with an RTL-SDR dongle, decodes packets with Direwolf, and uploads daily CSV logs to Amazon S3. More services, such as ADS-B, are added as folders in the service registry ([docs/APP-MANAGEMENT.md](docs/APP-MANAGEMENT.md#adding-a-service)).
- **Two device types, one OS:** Raspberry Pi 4/5 (arm64) and Intel N100 NUC (x86_64), both on Ubuntu 24.04 LTS Server. Every device has wired Ethernet (its only network), USB, Bluetooth LE and WiFi (scanning only, never connected).
- **Generic devices:** devices carry no service software in their image. Everything a service needs arrives through Greengrass after enrollment, as self-contained components built for each architecture.

A single **management station** is the control point and the devices' only trusted peer. Administrators log in to their own accounts on the management station and run `iotctl`. People never hold device keys. The fleet runs in its own AWS member account. Operators can view the fleet, a small group can stop things in an emergency, and administrators hold `AdministratorAccess` as a standing assignment: tracked, not gated, because every administrator session sends an alert. A service control policy lets only the management station deploy to the devices or issue their certificates.

## How it works

```mermaid
flowchart LR
  Admin((administrator))
  subgraph W["Administrator workstation"]
    IMG["workstation/image.sh<br/>one Ubuntu 24.04 image per device type<br/>(Pi arm64 · NUC amd64)"]
    CS["workstation/hostupdate.sh<br/>package change sets<br/>(.debs to add · packages to remove)"]
  end
  subgraph S["Management station"]
    CTL["iotctl<br/>(iot-management group → iot-fleet)"]
    ENR["enrollment<br/>MQTT/TLS :8884"]
    GW["DNS :53 · NTP :123<br/>TLS pass-through :443/8443/8883<br/>(allow-listed AWS names only)"]
  end
  subgraph D["Edge device: Pi or NUC"]
    subgraph GG["Greengrass nucleus lite"]
      BASE["Base components<br/>SecureTunneling · SystemLogForwarder<br/>HostUpdate (root): change sets, baseline, nucleus lite"]
      SVC["one service's components<br/>e.g. APRS: Receiver → Uploader"]
    end
    subgraph H["Host baseline (edge/host-prep.sh)"]
      FB["iot-firstboot"]
      JA["iot-jobs-agent<br/>check · reboot · rotate"]
      SSHD["sshd (localhost only)<br/>iot-admin"]
      NOUP["no package sources<br/>update timers masked"]
      FW[["nftables: inbound dropped<br/>outbound to management station only"]]
    end
  end
  AWS[("AWS: IoT Core · IoT Jobs · Greengrass<br/>Secure Tunneling · S3 (fleet buckets) · CloudWatch")]
  SNAP[("snapshot.ubuntu.com")]

  Admin -->|builds images| IMG
  Admin -->|builds change sets| CS
  CS -->|fetches pinned packages| SNAP
  CS -.->|committed; published as a<br/>HostUpdate version| CTL
  IMG -.->|written to the device,<br/>with a one-time token| D
  Admin -->|own account| CTL
  FB -.->|first boot only| ENR
  D ==>|all traffic| GW
  GW -->|end-to-end TLS, unchanged| AWS
  CTL -->|deployments · jobs · shell tunnels<br/>short-lived role credentials| AWS
  BASE -.->|tunnel| SSHD
```

- **Receiver (APRS):** pipes `rtl_fm` into Direwolf (receive-only: no TX, no network ports) and writes one log file per UTC day. Both programs are bundled in the component, one build per architecture.
- **Uploader (APRS):** every 5 minutes, uploads changed logs to `s3://<data-bucket>/aprs/thing=<thing>/dt=<YYYY-MM-DD>/<thing>_<YYYY-MM-DD>.csv`.
- **First boot:** the device generates its device key, CSR and SSH host key locally; the keys never leave it. It connects to the management station over MQTT/TLS (management station CA pinned in the image) using a one-time token: on the Pi's boot partition, the NUC's EFI partition, or a USB stick labelled `IOT-TOKEN`. Then it waits.
  - Nothing happens in AWS until an `iot-management` member approves the request and picks its rings: one Base ring and one service ring. `iotctl rings` changes them later, including switching the device to another service.
  - The device then receives its certificate and starts Greengrass.
- **Every update to a running device is pushed through AWS.** Service components arrive in the service's Greengrass deployment. The host itself is updated by the Base component HostUpdate, also through Greengrass: package change sets built on the workstation (the `.deb` files to add or upgrade and the packages to remove), the host baseline, and Greengrass nucleus lite. Devices have no package sources and never start an update themselves. One-off actions (check, reboot, restart Greengrass, certificate rotation) are AWS IoT Jobs, run by the device's jobs agent from a fixed list. The secure tunnel is kept for interactive shells.
- **The management station is the device's only network peer.** The device firewall drops all inbound traffic and allows outbound traffic only to the management station, on every interface. The device names the station by IP. The management station serves the device's DNS, NTP and enrollment, and passes TLS through only to the allow-listed AWS endpoints Greengrass needs, with S3 limited to the fleet's buckets (plus the AWS-owned Greengrass artifact buckets).
  - AWS traffic stays end-to-end TLS between device and AWS, so the management station can route it but cannot read or forge it.
- **One account on the device:** `iot-admin`. It is key-only, and its only key is the management station's, accepted only from localhost (that is, through a secure tunnel).
- **One service account on the management station:** `iot-fleet`. It holds every secret and the AWS role. People use it only through `iotctl`; `sudo` restricts that to the `iot-management` group, and every command is audited with the person's account name.
- **Services and rings:** every device is in exactly one **Base** ring (`Base-Canary` or `Base-Prod`). Base carries the platform components, SecureTunneling, SystemLogForwarder and HostUpdate, to every device. A device is also in exactly one service ring, for example `APRS-Canary` or `ADSB-Prod`. Rings can mix device types.
- **Pinned, staged releases:** a release belongs to one service and pins every one of its component versions and settings. Greengrass nucleus lite is installed from its pinned `.deb` in the image; later versions, and every package change, are carried by HostUpdate.
  - Each release is deployed unchanged to the service's canary ring and verified on a canary device of every architecture.
  - Then it is deployed to the service's production ring. A Base release reaches `Base-Prod` only after a canary of every architecture and service has verified it.

## The three machines

| Machine | What it is | Who uses it |
|---|---|---|
| **Administrator workstation** | your own Ubuntu laptop, desktop or VM | whoever sets up AWS and the management station, builds the Ubuntu 24.04 images (one per device type), package change sets, component artifacts and enrollment tokens |
| **Management station** | a dedicated Ubuntu 24.04 server or VM (EC2 or on-premises) | administrators, through `iotctl`; it is the fleet's only control point |
| **Edge devices** | Raspberry Pi 4/5 and Intel N100 NUCs in the field, each running exactly one service; updated only through AWS IoT Greengrass and AWS IoT Jobs | nobody logs in directly |

## Documentation

| I want to… | Read |
|---|---|
| Set everything up for the first time, step by step (Step 1.1 to 5.2): my workstation, the AWS console, the AWS resources and the management station | [docs/FIRST-TIME-SETUP.md](docs/FIRST-TIME-SETUP.md) |
| Get just the setup steps for the workstation, the management station and the device images, without the explanations | [docs/QUICK-START.md](docs/QUICK-START.md) |
| Understand the security model: keys, certificates, AWS roles and who trusts whom | [docs/SECURITY-MODEL.md](docs/SECURITY-MODEL.md) |
| See exactly how the project uses PKI: CAs, certificate profiles, trust anchors, enrollment binding, renewal and revocation (for readers who know PKI) | [docs/CREDENTIAL.md](docs/CREDENTIAL.md) |
| Build the Pi and NUC images and add a new device to the fleet | [docs/DEVICE-SETUP.md](docs/DEVICE-SETUP.md) |
| Look after running devices and the management station: shell access, host updates, device actions, certificates, retirement, administrators, updates, backup | [docs/DEVICE-MANAGEMENT.md](docs/DEVICE-MANAGEMENT.md) |
| Release a service's software with Greengrass, add a service, change settings, roll back | [docs/APP-MANAGEMENT.md](docs/APP-MANAGEMENT.md) |
| Write a new service: the device baseline contract, building artifacts, naming, using USB, Bluetooth and WiFi without root | [docs/SERVICE-AUTHORING.md](docs/SERVICE-AUTHORING.md) |
| Change the code and test it | [docs/TESTING.md](docs/TESTING.md) |
| Add a workstation or another administrator to an existing deployment, or replace a workstation | [docs/ADD-WORKSTATION.md](docs/ADD-WORKSTATION.md) |
| Wipe a lab installation (AWS, workstation, management station, devices) to start again from scratch | [docs/LAB-SETUP.md](docs/LAB-SETUP.md) |
| Look up the AWS documentation behind each service the project uses | [docs/AWS-REFERENCES.md](docs/AWS-REFERENCES.md) |
| Fix an error during setup | [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md) |

New to the project? Start with [docs/FIRST-TIME-SETUP.md](docs/FIRST-TIME-SETUP.md) and follow it in order. It ends by pointing you to device setup and your first release.

## Repository layout

Each top-level folder holds what runs in one place. `mgt-station/install.sh` copies `mgt-station/`, and nothing else, to the management station.

```
aprs-fleet/
├── workstation/                     # ADMINISTRATOR WORKSTATION (runs from the checkout; never installed elsewhere)
│   ├── 1_install_aws-cli.sh … 9_create_access-controls.sh
│   │                                #   AWS setup in the fleet account, in order (your SSO login)
│   ├── setup-org.sh                 #   Organization setup in the management account: permission sets, SCP, org trail, alerts
│   ├── image.sh                     #   Greengrass pin, image bundle (station's public identity + edge/host-prep.sh)
│   ├── hostupdate.sh                #   package change sets for HostUpdate (packages to add, upgrade or remove)
│   ├── write-token.sh, write-tokens.sh   # enrollment tokens onto Pi boot partitions, NUC EFI partitions or IOT-TOKEN sticks
│   ├── image/                       #   base-images.lock, greengrass/artifacts.lock, build-image.sh
│   ├── components/build-artifact.sh #   self-contained per-architecture component artifacts from pinned Ubuntu packages
│   ├── lib/                         #   access.sh, tokencard.sh; copies of common.sh, fleetlib.py, policy.sh
│   └── env.sh, build/, iam/ ...     #   generated by the steps (not committed)
├── mgt-station/                     # MANAGEMENT STATION (installed as /opt/iot-fleet)
│   ├── install.sh                   #   installs/updates the station (root)
│   ├── iotctl                       #   the administration command (runs as iot-fleet)
│   ├── renew-certs.sh               #   issues and renews the station's certificates (root; daily timer)
│   ├── station.env.example          #   station configuration template
│   ├── ops/                         #   what iotctl runs: release, enroll, rings, device, rotate, retire, tunnel, status, policy ...
│   ├── lib/                         #   common.sh, fleetlib.py (service registry, policies, deployments), enrollsvc.py
│   │                                #   (tokens, queue, MQTT listener), stationlib.py (station config), iot.sh, jobs.sh, tunnel.sh
│   ├── services/                    #   the service registry: one folder per service
│   │   ├── base/                    #     platform components (SecureTunneling, SystemLogForwarder, HostUpdate) for every device
│   │   │   └── components/com.ne2z.platform.HostUpdate/   # host updates: change sets, states/, copy of host-prep.sh, apply script, nucleus zips
│   │   └── aprs/                    #     service.conf, deployment.template.json, components/ (Receiver, Uploader)
│   └── bin/                         #   prebuilt localproxy and aws_signing_helper (Ubuntu 24.04 x86-64)
├── edge/                            # EDGE DEVICES (nothing here runs on the workstation or the station)
│   ├── host-prep.sh                 #   the baseline (account, firewall, sshd, first-boot and jobs agents, helpers), built into images
│   └── aprs_check.sh                #   commands to paste into an `iotctl tunnel ssh` session
├── tests/                           # tests/run.sh: everything, with fake AWS/ssh/localproxy
└── docs/
```

**Shared files are copied, not shared.** Each folder is self-contained, so a few files exist twice and must stay identical. `tests/test_layout.sh` fails, and prints the `cp` command, if they differ:

| File | Copies |
|---|---|
| `common.sh` | `mgt-station/lib/`, `workstation/lib/` |
| `fleetlib.py` | `mgt-station/lib/`, `workstation/lib/` |
| `policy.sh` | `mgt-station/ops/policy.sh`, `workstation/lib/policy.sh` |
| `host-prep.sh` | `edge/` (the original), `mgt-station/services/base/components/com.ne2z.platform.HostUpdate/` (also bump the component's version) |

On the management station: code in `/opt/iot-fleet` (read-only), state and secrets in `/var/lib/iot-fleet` (iot-fleet only), configuration in `/etc/iot-fleet`, CA keys in `/etc/iot-fleet/private` (root only), public identity for device images in `/etc/iot-fleet/public` (fetched by the workstation; the station builds no images), audit log in `/var/log/iot-fleet/audit.log`.
