# IoT Fleet

A fleet of edge devices managed with **AWS IoT Greengrass nucleus lite**.
- **Services:** the devices run *services*. A service is a set of Greengrass components, released and staged on its own rings, and one device can run several services.
- **APRS** is the first service: the device listens on 144.390 MHz with an RTL-SDR dongle, decodes packets with Direwolf, and uploads daily CSV logs to Amazon S3. More services, such as ADS-B, are added as folders in the service registry ([docs/APP-MANAGEMENT.md](docs/APP-MANAGEMENT.md#adding-a-service)).
- **Two device types, one OS:** Raspberry Pi 4/5 (arm64) and Intel N100 NUC (x86_64), both on Ubuntu 24.04 LTS Server. Every device has wired Ethernet (its only network), USB, Bluetooth LE and WiFi (scanning only, never connected).
- **Generic devices:** devices carry no service software in their image. Everything a service needs arrives through Greengrass after enrollment, as self-contained components built for each architecture.

A single **management station** is the control point and the devices' only trusted peer. Administrators log in to their own accounts on the management station and run `iotctl`. People never hold device keys. The fleet runs in its own AWS member account. After the one-time AWS setup, nobody keeps administrator access to it: people can view the fleet or stop things in an emergency, and administrator access is granted only for a limited time through an approved TEAM request. A service control policy lets only the management station deploy to the devices or issue their certificates.

## How it works

```mermaid
flowchart LR
  subgraph D["Edge device: Pi or NUC (Greengrass nucleus lite)"]
    FB[iot-firstboot] -.->|first boot only| ENR
    RX["Receiver<br/>rtl_fm | direwolf"] --> UP[Uploader]
    ST[SecureTunneling] -.-> SSHD["sshd (localhost)<br/>iot-admin"]
    FW[[nftables: inbound dropped<br/>outbound to management station only]]
  end
  subgraph S["Management station"]
    ENR["enrollment<br/>MQTT/TLS :8884"]
    GW["DNS · NTP<br/>TLS pass-through :443/8443/8883"]
    CTL["iotctl<br/>(iot-management group → iot-fleet)"]
  end
  D -->|all traffic| GW
  GW -->|end-to-end TLS, unchanged| AWS[(AWS IoT Core · Greengrass · S3 · CloudWatch)]
  CTL -->|short-lived role credentials| AWS
  CTL -->|SSH inside IoT secure tunnel| AWS
  Admin((administrator)) -->|own account| CTL
```

- **Receiver:** pipes `rtl_fm` into Direwolf (receive-only: no TX, no network ports) and writes one log file per UTC day. Both programs are bundled in the component, one build per architecture.
- **Uploader:** every 5 minutes, uploads changed logs to `s3://<data-bucket>/aprs/thing=<thing>/dt=<YYYY-MM-DD>/<thing>_<YYYY-MM-DD>.csv`.
- **First boot:** the device generates its device key, CSR and SSH host key locally; the keys never leave it. It connects to the management station over MQTT/TLS (management station CA pinned in the image) using a one-time token: on the Pi's boot partition, the NUC's EFI partition, or a USB stick labelled `IOT-TOKEN`. Then it waits.
  - Nothing happens in AWS until an `iot-management` member approves the request and picks its rings: one Base ring and the service rings it runs. `iotctl rings` changes them later.
  - The device then receives its certificate, starts Greengrass, and is managed only through tunnels opened from the management station.
- **The management station is the device's only network peer.** The device firewall drops all inbound traffic and allows outbound traffic only to the management station, on every interface. The management station serves the device's DNS, NTP, enrollment and Ubuntu package cache, and passes TLS through to the allow-listed AWS endpoints Greengrass needs.
  - AWS traffic stays end-to-end TLS between device and AWS, so the management station can route it but cannot read or forge it.
- **One account on the device:** `iot-admin`. It is key-only, and its only key is the management station's, accepted only from localhost (that is, through a secure tunnel).
- **One service account on the management station:** `iot-fleet`. It holds every secret and the AWS role. People use it only through `iotctl`; `sudo` restricts that to the `iot-management` group, and every command is audited with the person's account name.
- **Services and rings:** every device is in exactly one **Base** ring (`Base-Canary` or `Base-Prod`). Base carries the platform components, SecureTunneling and SystemLogForwarder, to every device. A device is also in at most one ring per service it runs, for example `APRS-Canary` or `APRS-Prod`. Rings can mix device types.
- **Pinned, staged releases:** a release belongs to one service and pins every one of its component versions and settings. Greengrass nucleus lite itself is installed from its pinned `.deb` in the image, not deployed.
  - Each release is deployed unchanged to the service's canary ring and verified on a canary device of every architecture.
  - Then it is deployed to the service's production ring.

## The three machines

| Machine | What it is | Who uses it |
|---|---|---|
| **Administrator workstation** | your own Ubuntu laptop, desktop or VM | whoever sets up AWS and the management station, builds images, component artifacts and enrollment tokens |
| **Management station** | a dedicated Ubuntu 24.04 server or VM (EC2 or on-premises) | administrators, through `iotctl`; it is the fleet's only control point |
| **Edge devices** | Raspberry Pi 4/5 and Intel N100 NUCs in the field, each running one or more services | nobody logs in directly |

## Documentation

| I want to… | Read |
|---|---|
| Set everything up for the first time: my workstation, the AWS accounts and the management station | [docs/FIRST-TIME-SETUP.md](docs/FIRST-TIME-SETUP.md) |
| Get just the setup steps for the workstation, the management station and the device images, without the explanations | [docs/QUICK-START.md](docs/QUICK-START.md) |
| Understand the security model: keys, certificates, AWS roles and who trusts whom | [docs/FIRST-TIME-SETUP.md, Security model](docs/FIRST-TIME-SETUP.md#security-model) |
| See exactly how the project uses PKI: CAs, certificate profiles, trust anchors, enrollment binding, renewal and revocation (for readers who know PKI) | [docs/CREDENTIAL.md](docs/CREDENTIAL.md) |
| Build the Pi and NUC images and add a new device to the fleet | [docs/DEVICE-SETUP.md](docs/DEVICE-SETUP.md) |
| Look after running devices and the management station: shell access, OS patches, certificates, retirement, administrators, updates, backup | [docs/DEVICE-MANAGEMENT.md](docs/DEVICE-MANAGEMENT.md) |
| Release a service's software with Greengrass, add a service, change settings, roll back |
| Write a new service: the device baseline contract, building artifacts, naming, using USB, Bluetooth and WiFi without root | [docs/SERVICE-AUTHORING.md](docs/SERVICE-AUTHORING.md) | [docs/APP-MANAGEMENT.md](docs/APP-MANAGEMENT.md) |
| Change the code and test it | [docs/TESTING.md](docs/TESTING.md) |
| Wipe a lab installation (AWS, workstation, management station, devices) to start again from scratch | [docs/LAB-SETUP.md](docs/LAB-SETUP.md) |
| Look up the AWS documentation behind each service the project uses | [docs/AWS-REFERENCES.md](docs/AWS-REFERENCES.md) |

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
│   ├── ops/                         #   what iotctl runs: release, enroll, rings, patch, rotate, retire, tunnel, status, policy ...
│   ├── lib/                         #   common.sh, fleetlib.py (service registry, policies, deployments), enrollsvc.py
│   │                                #   (tokens, queue, MQTT listener), stationlib.py (station config), iot.sh, release.sh, tunnel.sh
│   ├── services/                    #   the service registry: one folder per service
│   │   ├── base/                    #     platform components (SecureTunneling, SystemLogForwarder) for every device
│   │   └── aprs/                    #     service.conf, deployment.template.json, components/ (Receiver, Uploader)
│   ├── edge/host-prep.sh            #   copy of the device baseline, for patching and the image bundle check
│   └── bin/                         #   prebuilt localproxy and aws_signing_helper (Ubuntu 24.04 x86-64)
├── edge/                            # EDGE DEVICES (nothing here runs on the workstation or the station)
│   ├── host-prep.sh                 #   the baseline (account, firewall, sshd, first-boot agent, helpers), built into images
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
| `host-prep.sh` | `edge/` (the original), `mgt-station/edge/` |

On the management station: code in `/opt/iot-fleet` (read-only), state and secrets in `/var/lib/iot-fleet` (iot-fleet only), configuration in `/etc/iot-fleet`, CA keys in `/etc/iot-fleet/private` (root only), public identity for device images in `/etc/iot-fleet/public` (fetched by the workstation; the station builds no images), audit log in `/var/log/iot-fleet/audit.log`.
