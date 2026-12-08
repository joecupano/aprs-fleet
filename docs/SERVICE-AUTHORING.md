# Service authoring

This document is for developers writing a new service for the fleet, or changing an existing one. It covers what every device guarantees to a component, how to name things, how to bundle the programs a component needs, and how to use USB, serial, Bluetooth LE and WiFi without root.

Releasing and operating a service (prepare, publish, canary, production) is in [APP-MANAGEMENT.md](APP-MANAGEMENT.md). The worked example below is a hypothetical ADS-B service; APRS (`mgt-station/services/aprs/`) is the real reference.

## The model in one paragraph

Every device runs the same baseline image: Ubuntu 24.04 on a Raspberry Pi 4/5 (`aarch64`) or an Intel N100 NUC (`x86_64`). The image holds no service software. A service is a set of Greengrass components that a device receives when it joins the service's ring. Components run unprivileged, change nothing on the host, and bring every program they need beyond the baseline, built separately for each architecture. A ring can mix both device types, so every component must work on both.

## The baseline contract

What a component may rely on, on every device:

| Area | Guaranteed |
|---|---|
| OS | Ubuntu 24.04 LTS, 64-bit, kept current by Base releases (HostUpdate package change sets built on the workstation; devices never fetch packages) |
| User | components run as `ggc_user`, never root |
| Libraries and runtimes | glibc and every package Ubuntu marks required or important; `libusb-1.0`, `libudev`, `libdbus`; `python3` with `boto3` and `paho-mqtt`; BlueZ (`bluetoothd`) |
| Device access | `ggc_user` is in `plugdev` (every USB device), `dialout` (USB serial: `/dev/ttyUSB*`, `/dev/ttyACM*`) and `bluetooth` (the BlueZ D-Bus API) |
| WiFi | read-only scan results through `sudo /usr/local/sbin/iot-wifi scan` |
| Storage | `/var/lib/iot-services/` (owned by `ggc_user`, mode 0750) for service data; at least 32 GB of disk overall |
| Memory | at least 1 GB RAM, shared with every other service on the device |
| AWS access | through Greengrass's token exchange service (declare a dependency on `aws.greengrass.TokenExchangeService`), limited by the device role |
| Network | outbound only, through the management station: AWS endpoints Greengrass and the device role need, nothing else. No inbound connections at all |

What a component must **not** assume or do:

- **No root, no host changes.** Recipes run with `RequiresPrivilege: false`; `iotctl release` refuses a root recipe in any service but Base. A component never installs packages, edits files outside its own work folder and `/var/lib/iot-services/<service>/`, or loads kernel modules. If a service genuinely needs a host change (a new udev rule, say), that is a change to the baseline, `edge/host-prep.sh`, rolled out as a Base release before the service depends on it ([DEVICE-MANAGEMENT.md](DEVICE-MANAGEMENT.md#host-updates)).
- **No internet.** The device firewall allows traffic only to the management station, on every interface, and the station's DNS answers only AWS names. Anything a component needs must be in its artifacts or come from AWS.
- **No WiFi or Bluetooth networking.** WiFi has no supplicant and is never associated. Bluetooth networking (`bnep`) is blocked. Radios are for sensing only.
- **No listening ports** reachable from outside: inbound traffic is dropped. Local sockets between your own components are fine.
- **No secrets in recipes or artifacts.** Artifacts are readable by every device in the fleet. Use the release's `CONFIG_*` values for settings, and the device's own AWS credentials for access.
- **No other service's resources.** Don't open a device another service uses, or write to another service's folders or data prefix.

## Naming

| Thing | Rule | Example |
|---|---|---|
| Service folder | `mgt-station/services/<service>/`, lowercase, `^[a-z][a-z0-9]{1,15}$` | `adsb` |
| `SERVICE` | the folder name in any capitalisation, starting with a capital; names the rings | `ADSB`, rings `ADSB-Canary` and `ADSB-Prod` |
| `COMPONENT_PREFIX` | `com.ne2z.<service>.`; owned by exactly one service | `com.ne2z.adsb.` |
| Component names | start with the prefix; dot-separated words of letters and digits | `com.ne2z.adsb.Decoder` |
| `DATA_PREFIX` (optional) | `^[a-z][a-z0-9-]{1,31}$`, unique in the fleet; devices write only under `<prefix>/thing=<thing>/` | `adsb` |
| `CONFIG_<VAR>` | `^[A-Z][A-Z0-9_]{0,31}$`, with an anchored regex for the value | `CONFIG_SITE=^[a-z0-9-]{3,20}$` |
| Data folder on the device | `/var/lib/iot-services/<service>/` | `/var/lib/iot-services/adsb/` |
| Artifact zips | `<name>-aarch64.zip`, `<name>-x86_64.zip` | `decoder-aarch64.zip` |

`tests/run.sh` enforces all of these, and refuses overlapping component prefixes, a component claimed by two services, and duplicate data prefixes.

## The service folder

```
mgt-station/services/adsb/
├── service.conf                     # SERVICE, DESCRIPTION, COMPONENT_PREFIX, COMPONENTS, DATA_PREFIX, CONFIG_*
├── deployment.template.json         # what a deployment looks like; {{VERSION:<component>}}, {{CONFIG:<VAR>}}
└── components/
    └── com.ne2z.adsb.Decoder/
        ├── recipe.yaml
        ├── artifact.lock            # Ubuntu packages to bundle, pinned per architecture
        ├── decoder-aarch64.zip      # built by workstation/components/build-artifact.sh
        ├── decoder-x86_64.zip
        ├── decoder-*.build-info     # what went into each zip
        ├── unpack-runtime.py        # copy from the APRS Receiver
        └── run-decoder.sh
```

Start by copying `mgt-station/services/aprs/` and editing. Every key of `service.conf` is explained at the top of the APRS one.

## Bundling programs

Anything beyond the baseline ships inside the component, taken from Ubuntu 24.04 packages so it is built, patched and signed by Ubuntu, and pinned to exact versions.

1. **Write the lock's hand-written part** in the component folder, `artifact.lock`:

   ```
   TOP=dump1090-mutability       # Ubuntu packages to bundle (dependencies come along)
   BIN=dump1090-mutability       # programs to copy from usr/bin
   ZIP=decoder                   # decoder-aarch64.zip and decoder-x86_64.zip
   ```

2. **Pin and build** on the workstation:

   ```bash
   workstation/components/build-artifact.sh lock  adsb com.ne2z.adsb.Decoder   # writes ARM64= and AMD64= with exact versions
   workstation/components/build-artifact.sh build adsb com.ne2z.adsb.Decoder   # writes the zips and build-info files
   ```

   Review the pinned package list before committing it: everything in it ends up on every device that runs the service. Commit the lock, the zips and the build-info files together.

3. **What a zip holds:** the zip's `bin` folder has the `BIN` programs (refused if built for the wrong CPU), its `lib` folder has each bundled shared library once under its SONAME, its `share` folder has `usr/share/<program>` if the package has one, and `build-info` lists every package and every file's SHA-256. The same lock always builds byte-identical zips.

Details, including what to do when Ubuntu drops a locked version, are in [APP-MANAGEMENT.md, Self-contained artifacts](APP-MANAGEMENT.md#self-contained-artifacts).

**Python components** that need only the standard library, `boto3` or `paho-mqtt` need no zip at all: ship the `.py` file as an artifact, like the APRS Uploader. For other Python packages, bundle the Ubuntu `python3-*` package the same way and add its `usr/lib/python3/dist-packages` path to `PYTHONPATH`, or vendor pure-Python code into your artifact.

**Not from Ubuntu?** If a program isn't packaged for Ubuntu 24.04, build it yourself for both architectures, check its licence allows redistribution, and keep its build reproducible and reviewable. `build-artifact.sh` only handles Ubuntu packages.

## The recipe

One manifest per architecture. They are identical except for `architecture` and the zip:

```yaml
RecipeFormatVersion: "2020-01-25"
ComponentName: com.ne2z.adsb.Decoder
ComponentVersion: "1.0.0"
ComponentDescription: ADS-B decoder on 1090 MHz.
ComponentPublisher: NE2Z
ComponentConfiguration:
  DefaultConfiguration:
    DeviceSerial: "00001090"        # the dongle's EEPROM serial, not an index
    DataDir: "/var/lib/iot-services/adsb"
Manifests:
  - Platform:
      os: linux
      architecture: aarch64
    Lifecycle:
      Install:
        RequiresPrivilege: false
        Script: |
          python3 -I {artifacts:path}/unpack-runtime.py {artifacts:path}/decoder-aarch64.zip {work:path}/runtime
          mkdir -p {configuration:/DataDir}
      Run:
        RequiresPrivilege: false
        Script: bash {artifacts:path}/run-decoder.sh {configuration:/DeviceSerial} {configuration:/DataDir} {work:path}
    Artifacts:
      - URI: s3://ART_BUCKET/com.ne2z.adsb.Decoder/1.0.0/run-decoder.sh
        Permission:
          Read: OWNER
          Execute: OWNER
      - URI: s3://ART_BUCKET/com.ne2z.adsb.Decoder/1.0.0/unpack-runtime.py
        Permission:
          Read: OWNER
      - URI: s3://ART_BUCKET/com.ne2z.adsb.Decoder/1.0.0/decoder-aarch64.zip
        Permission:
          Read: OWNER
  - Platform:
      os: linux
      architecture: amd64
    # … the same, with decoder-x86_64.zip
```

- **Architectures:** only `aarch64` (Pi) and `amd64` (NUC). `tests/run.sh` and `iotctl release publish` refuse anything else, and refuse an `-aarch64.zip` in the `amd64` manifest or the reverse. A component without bundled programs (pure Python, say) has one manifest with no `architecture`.
- **Artifact URIs** are `s3://ART_BUCKET/<component>/<version>/<file>`, and each file must exist in the component folder. `ComponentVersion` and every URI change together; a published version is never overwritten.
- **Install** unpacks the zip into `{work:path}/runtime`. `unpack-runtime.py` checks every file against `build-info` and only replaces the previous runtime once the new one is complete.
- **Run** is a small wrapper that sets `LD_LIBRARY_PATH` to the runtime's `lib` folder and runs programs from its `bin` folder by full path, so nothing on the host's `PATH` is ever picked up. See `mgt-station/services/aprs/components/com.ne2z.aprs.Receiver/run-receiver.sh`.
- **Validate inputs in the wrapper.** Configuration comes from the deployment, but the wrapper is the last check before a value reaches a command line: match each one against a strict pattern.
- **Fail loudly.** Use `set -euo pipefail`; if any process in a pipeline exits, the component should exit non-zero so Greengrass restarts it and a canary verification sees it.

## Hardware without root

### USB devices (SDR dongles, sensors)

Every USB device node is group `plugdev`, mode 0660, so `ggc_user` can open it through libusb (`/dev/bus/usb/…`). The baseline blacklists the DVB-T TV drivers, so RTL-SDR dongles stay free for libusb.

- **More than one dongle on a device:** never select by index; indexes change with plug order. Give each dongle its own EEPROM serial once, on a workstation (`rtl_eeprom -d 0 -s 00001090`), label it, and configure each service with its serial. `rtl_fm -d`, `rtl_test -d` and most librtlsdr tools accept a serial wherever they take an index.
- **Claim only your own device.** Two services opening the same dongle fail in confusing ways. Document which serial each service expects.

### USB serial (GPS, TNCs, microcontrollers)

`/dev/ttyUSB*` and `/dev/ttyACM*` are group `dialout`. Prefer the stable names under `/dev/serial/by-id/` (they include the adapter's serial number) over `ttyUSB0`, which depends on plug order.

### Bluetooth LE

BlueZ runs on every device. `ggc_user` is in group `bluetooth`, which Ubuntu's BlueZ D-Bus policy uses to allow talking to `org.bluez` on the system bus.

- **Use the BlueZ D-Bus API** (scan with `org.bluez.Adapter1.StartDiscovery`, read devices from `org.freedesktop.DBus.ObjectManager`, connect through `org.bluez.Device1` and GATT objects). Raw HCI sockets need root or capabilities and are not available.
- **Libraries:** a D-Bus client library is not in the baseline. Bundle one: for example Ubuntu's `python3-dbus-next` or `python3-bleak` (BlueZ backend) with the bundling steps above, or `bluez`'s `bluetoothctl` as a program.
- **No Bluetooth networking:** `bnep` is blocked, so PAN/tethering never works, by design.
- **Confirm on hardware:** that Ubuntu 24.04's BlueZ D-Bus policy grants the `bluetooth` group everything your component calls. This is listed among the [checks only a sandbox can prove](TESTING.md).

### WiFi (scan only)

WiFi is never associated, and components can't touch the interface directly. One sudo rule lets `ggc_user` run exactly one command:

```bash
sudo /usr/local/sbin/iot-wifi scan
```

It brings each wireless interface up, scans, and prints one line per access point:

```
bssid=aa:bb:cc:dd:ee:ff freq=2437 signal=-61.00 ssid=Example Net
```

- Fields are always in this order; `ssid` is the rest of the line and may be empty (hidden networks) or contain spaces. Non-printable characters are removed.
- Nothing else is allowed: no arguments, no other `iw` commands, no association. Scans take a few seconds; don't scan more often than you need, since every service shares the radio.

## Data and AWS access

- **Local data** goes under `/var/lib/iot-services/<service>/`. Keep it bounded: delete what has been uploaded, and cap what hasn't, because a device can be offline for days and the disk is shared.
- **Uploads:** declare a dependency on `aws.greengrass.TokenExchangeService` and use the AWS SDK's default credentials. The device role allows writing only to `s3://<data bucket>/<DATA_PREFIX>/thing=<thing>/`, where `<thing>` is the device's own thing name (read it from the `AWS_IOT_THING_NAME` environment variable Greengrass sets). Use a layout like the APRS Uploader's, `<prefix>/thing=<thing>/dt=<YYYY-MM-DD>/…`.
- **Freshness:** if the service has a `DATA_PREFIX`, `iotctl release verify-canary` (for this service and for Base releases) and `iotctl rotate verify` require a new object under the device's prefix after the change. A service that uploads rarely should upload a small heartbeat on start.
- A new `DATA_PREFIX` needs the device and station policies re-rendered: re-run Steps 3.6 and 3.9 ([FIRST-TIME-SETUP.md](FIRST-TIME-SETUP.md#part-3-aws-resources-scripts)) from the workstation ([APP-MANAGEMENT.md, Adding a service](APP-MANAGEMENT.md#adding-a-service)).

## Before the first release

1. `tests/run.sh` passes: the registry, recipes, templates and policies are checked offline.
2. The components run on both architectures. A canary ring with one Pi and one NUC is the minimum: production deployment is refused until `iotctl release verify-canary` has passed on a canary of every architecture in the production ring.
3. The rings exist in AWS (re-run `workstation/7_create_iot-deployment-groups.sh`) and the station has the new code (`mgt-station/install.sh`).
4. Then follow [APP-MANAGEMENT.md, Adding a service](APP-MANAGEMENT.md#adding-a-service) from step 5.
