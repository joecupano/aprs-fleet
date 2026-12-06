# APRS Fleet

A fleet of Raspberry Pi APRS receivers managed with **AWS IoT Greengrass nucleus lite**. Each Pi listens on 144.390 MHz with an RTL-SDR dongle, decodes packets with Direwolf, and uploads daily CSV logs to Amazon S3.

A single **management station** is the control point and the Pis' only trusted peer. Administrators log in to their own accounts on the management station and run `iotctl`. People never hold device keys. The fleet runs in its own AWS member account. After the one-time AWS setup, nobody keeps administrator access to it: people can view the fleet or stop things in an emergency, and administrator access is granted only for a limited time through an approved TEAM request. A service control policy lets only the management station deploy to the Pis or issue their certificates.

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

## The three machines

| Machine | What it is | Who uses it |
|---|---|---|
| **Administrator workstation** | your own Ubuntu laptop, desktop or VM | whoever sets up AWS and the management station, builds images and prepares SD cards |
| **Management station** | a dedicated Ubuntu 24.04 server or VM (EC2 or on-premises) | administrators, through `iotctl`; it is the fleet's only control point |
| **Raspberry Pi receivers** | the APRS receivers in the field | nobody logs in directly |

## Documentation

| I want to… | Read |
|---|---|
| Set everything up for the first time: my workstation, the AWS accounts and the management station | [docs/FIRST-TIME-SETUP.md](docs/FIRST-TIME-SETUP.md) |
| Get just the setup steps for the workstation, the management station and the Pi image, without the explanations | [docs/QUICK-START.md](docs/QUICK-START.md) |
| Understand the security model: keys, certificates, AWS roles and who trusts whom | [docs/FIRST-TIME-SETUP.md, Security model](docs/FIRST-TIME-SETUP.md#security-model) |
| See exactly how the project uses PKI: CAs, certificate profiles, trust anchors, enrollment binding, renewal and revocation (for readers who know PKI) | [docs/CREDENTIAL.md](docs/CREDENTIAL.md) |
| Build the Pi image and add a new Pi to the fleet | [docs/DEVICE-SETUP.md](docs/DEVICE-SETUP.md) |
| Look after running Pis and the management station: shell access, OS patches, certificates, retirement, administrators, updates, backup | [docs/DEVICE-MANAGEMENT.md](docs/DEVICE-MANAGEMENT.md) |
| Release new software to the Pis with Greengrass, change settings, roll back | [docs/APP-MANAGEMENT.md](docs/APP-MANAGEMENT.md) |
| Change the code and test it | [docs/TESTING.md](docs/TESTING.md) |
| Wipe a lab installation (AWS, workstation, management station, Pis) to start again from scratch | [docs/LAB-SETUP.md](docs/LAB-SETUP.md) |
| Look up the AWS documentation behind each service the project uses | [docs/AWS-REFERENCES.md](docs/AWS-REFERENCES.md) |

New to the project? Start with [docs/FIRST-TIME-SETUP.md](docs/FIRST-TIME-SETUP.md) and follow it in order. It ends by pointing you to device setup and your first release.

## Repository layout

```
aprs-fleet/
├── 1_…sh through 9_…sh           # AWS setup in the fleet account (one-time, on the administrator workstation)
├── org/setup-org.sh          # Organization-level setup in the management account: permission sets, SCP, org trail, alerts
├── bin/                      # prebuilt localproxy and aws_signing_helper (Ubuntu 24.04 x86-64), installed by station/install.sh
├── station/
│   ├── install.sh            # installs/updates the management station (root)
│   ├── iotctl                # the administration command (runs as iot-manager)
│   ├── renew-certs.sh        # issues and renews the management station's certificates (root; daily timer)
│   └── station.env.example   # management station configuration template
├── ops/                      # what iotctl runs: release, enroll, patch, rotate, retire, tunnel, status ...
├── lib/                      # shell helpers, fleetlib.py (policies, deployments),
│                             # enrollsvc.py (tokens, queue, MQTT listener), stationlib.py (management station config)
├── workstation/              # run on the administrator workstation: image.sh (Greengrass pin, image bundle),
│                             # write-token.sh, write-tokens.sh (tokens onto SD cards)
├── device/host-prep.sh       # the Pi baseline: account, firewall, sshd, first-boot agent, helpers
├── image/                    # greengrass/artifacts.lock (pinned nucleus lite, written by pin-greengrass), optional pi-gen build
├── components/               # Greengrass components (Receiver 1.1.0, Uploader 1.1.0)
├── deployments/ring.template.json
├── pi-setup/aprs_check.sh    # checks to run on a Pi through `iotctl tunnel ssh`
├── tests/                    # tests/run.sh: everything, with fake AWS/ssh/localproxy
└── docs/                     # setup, device and application management, testing, AWS references
```

On the management station: code in `/opt/iot-fleet` (read-only), state and secrets in `/var/lib/iot-fleet` (iot-manager only), configuration in `/etc/iot-fleet`, CA keys in `/etc/iot-fleet/private` (root only), public identity for Pi images in `/etc/iot-fleet/public` (fetched by the workstation; the station builds no images), audit log in `/var/log/iot-fleet/audit.log`.
