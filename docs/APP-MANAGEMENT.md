# Application management

This document covers the software that runs on the edge devices: services and their components, how a release is built and tested, and how it reaches the fleet through AWS IoT Greengrass. Operating-system packages, the host baseline and Greengrass nucleus lite also reach devices through Greengrass, as Base releases carrying the HostUpdate component ([DEVICE-MANAGEMENT.md](DEVICE-MANAGEMENT.md#host-updates)). Every device runs exactly one service, plus Base.

Every command runs as `iotctl …` from your own account on the management station, and each one is audited.

## Key ideas

- **Greengrass nucleus lite:** the small agent on each device that receives software from AWS and runs it. It is installed from the image, not deployed.
- **Service:** something the fleet does, such as APRS reception. A service is one folder in the registry, `mgt-station/services/<service>/`, with three things:
  - `service.conf`: the service's name, its components, where its devices may upload data, and its release settings;
  - `deployment.template.json`: what a deployment of the service looks like;
  - `mgt-station/services/<service>/components/`: the service's own components.
- **Base:** the special service that every device runs, alongside its one service. It carries the platform components: SecureTunneling, SystemLogForwarder and HostUpdate (host baseline, Ubuntu packages, nucleus lite). Only Base may deploy AWS-provided `aws.greengrass.*` components, and only Base components (`com.ne2z.platform.*`) may run as root.
- **Component:** one piece of software Greengrass manages, with a name and a version, for example `com.ne2z.aprs.Receiver` 2.0.0. A published component version never changes; a change means a new version.
- **Recipe:** the component's description (`mgt-station/services/<service>/components/<name>/recipe.yaml`): its version, its settings and their defaults, the files it needs (*artifacts*), and how to install and run it.
- **Artifact:** a file a component needs, such as a script or a self-contained runtime zip for one architecture. Artifacts are uploaded to the fleet's artifact S3 bucket and downloaded by the devices.
- **Deployment:** an instruction from AWS to every device in a thing group: "run exactly these component versions, with these settings". When a device joins the group, it receives the group's current deployment automatically. A device in several groups runs the deployments of all of them together.
- **Ring:** a thing group used for staged deployments. Every service has two:
  - `<Service>-Canary`, a few devices that get every release first;
  - `<Service>-Prod`, production.
  For example: `Base-Canary` and `Base-Prod`, `APRS-Canary` and `APRS-Prod`.
- **Ring membership rules:**
  - Every device is in exactly one Base ring.
  - Every device is also in exactly one service ring: a device runs one service (APRS on one device, ADSB on another).
  - A ring can mix device types (Raspberry Pi and Intel NUC).
  - Enrollment sets a device's rings (`iotctl enroll approve <thing> --base … --service …`); `iotctl rings add` changes them later, including moving a device from canary to production or switching it to another service ([DEVICE-MANAGEMENT.md](DEVICE-MANAGEMENT.md#change-a-devices-rings)).
- **Release manifest:** this project's record of one release of one service (`releases/<service>/<name>.env`). It holds the exact version of each of the service's components, plus the service's settings (for APRS, the station callsign). The same manifest is deployed to the canary ring, checked, then deployed unchanged to production.

## Services and what they run

`iotctl release services` lists the registered services, their rings, their components and their settings.

| Service | Rings | Component | Source | Does |
|---|---|---|---|---|
| Base | `Base-Canary`, `Base-Prod` | `aws.greengrass.SecureTunneling` | AWS | lets the management station open secure tunnels to the device. It is the path for interactive shells, so **every device must stay in a Base ring** |
| Base | | `aws.greengrass.SystemLogForwarder` | AWS | sends Greengrass logs to CloudWatch |
| Base | | `com.ne2z.platform.HostUpdate` | `mgt-station/services/base/components/` | runs as root: installs its package change set (`.deb` files to add or upgrade, packages to remove, built on the workstation), applies the host baseline (`host-prep.sh`), and stages a new nucleus lite package for the next boot. Devices never fetch packages themselves ([DEVICE-MANAGEMENT.md](DEVICE-MANAGEMENT.md#host-updates)) |
| APRS | `APRS-Canary`, `APRS-Prod` | `com.ne2z.aprs.Receiver` | `mgt-station/services/aprs/components/` | pipes its bundled `rtl_fm` into its bundled Direwolf (receive-only: no transmit, no network ports) and writes one log file per UTC day. Ships one runtime per architecture ([Self-contained artifacts](#self-contained-artifacts)) |
| APRS | | `com.ne2z.aprs.Uploader` | `mgt-station/services/aprs/components/` | every 5 minutes, uploads changed logs to the data bucket |

Why the platform components live in their own service: Greengrass merges the deployments of a device's Base ring and service ring. Keeping AWS and root components in Base alone means a service can never pin a conflicting platform version or change the host, and platform and host updates roll out on their own schedule.

Greengrass nucleus lite itself is not a deployable component: nucleus lite cannot replace itself during a deployment. The image installs the `.deb` pinned on the workstation ([DEVICE-SETUP.md](DEVICE-SETUP.md#1-pin-the-inputs-and-create-the-bundles-workstation)); afterwards HostUpdate carries a newly pinned `.deb` and installs it at the next reboot.

## How changes reach devices

| Change | Path |
|---|---|
| A service's component versions | that service's release: canary → production (`iotctl release`), this document |
| SecureTunneling or SystemLogForwarder versions | a Base release: `Base-Canary` → `Base-Prod`, this document |
| Component settings (frequency, gain, upload interval…) | the service's `deployment.template.json` or its release settings, then a release, this document |
| A component's bundled programs (a newer Ubuntu package, another library) | its `artifact.lock` → `workstation/components/build-artifact.sh` → a new component version → a release ([Self-contained artifacts](#self-contained-artifacts)) |
| A new service | [Adding a service](#adding-a-service), below; writing one: [SERVICE-AUTHORING.md](SERVICE-AUTHORING.md) |
| OS, library and program packages: added, upgraded or removed | a change set: `workstation/hostupdate.sh build` → a new HostUpdate version → Base release ([DEVICE-MANAGEMENT.md](DEVICE-MANAGEMENT.md#package-change-sets)) |
| udev/modprobe, firewall, sshd, first-boot, jobs and rotation agents | `edge/host-prep.sh` → HostUpdate component → Base release ([DEVICE-MANAGEMENT.md](DEVICE-MANAGEMENT.md#host-updates)) |
| Greengrass nucleus lite | `workstation/image.sh pin-greengrass` and `hostupdate-artifact` → a new HostUpdate version → Base release; installed at the next reboot |
| Management station key, CA and address | a new image; running devices: [DEVICE-MANAGEMENT.md](DEVICE-MANAGEMENT.md#management-station-key-or-ca-change) |

---

## Your first releases

Do this once, after [first-time setup](FIRST-TIME-SETUP.md). It can come before or after you enroll your first device ([DEVICE-SETUP.md](DEVICE-SETUP.md)); a device enrolled before any deployment exists simply waits for its rings' deployments.

Start with Base, because it carries the secure tunnel every device needs. HostUpdate needs its artifacts first, built on the workstation and committed ([DEVICE-MANAGEMENT.md](DEVICE-MANAGEMENT.md#package-change-sets)): `workstation/image.sh hostupdate-artifact` (after `pin-greengrass`), `workstation/hostupdate.sh states add` for each image you built, and a first change set, `workstation/hostupdate.sh build --snapshot <recent time>`. Then, on the station:

```bash
iotctl release prepare base p1                 # pins the AWS components and HostUpdate
iotctl release publish-release base p1         # publishes HostUpdate
iotctl release render Base-Canary p1           # prints the deployment JSON (no AWS)
iotctl release deploy Base-Canary p1           # ◀ APPROVAL POINT
```

Then the APRS service:

```bash
iotctl release prepare aprs r1 --config MYCALL=N0CALL-10   # pins Receiver and Uploader (from their recipes) and the callsign
iotctl release publish-release aprs r1         # recipe checks, upload, register, wait for DEPLOYABLE
iotctl release render APRS-Canary r1           # prints the deployment JSON (no AWS)
iotctl release deploy APRS-Canary r1           # ◀ APPROVAL POINT
```

- **`prepare <service> <release>`** writes the release manifest `releases/<service>/<release>.env`.
  - Your own components default to their recipe's version.
  - AWS components default to the latest version in your region, looked up once.
  - Use `--component NAME=VERSION` to pin a different version.
  - Every setting the service declares must be given with `--config VAR=VALUE`. For APRS, `MYCALL` is your station callsign and SSID; replace `N0CALL-10` with yours. Base has no settings: everything HostUpdate changes is in its artifacts.
- **`publish-release`** checks the recipes, uploads the artifacts, registers the component versions with Greengrass and waits until AWS reports them `DEPLOYABLE`. For Base it publishes HostUpdate, and refuses to run until its nucleus lite zips and change sets (`nucleus-<arch>.zip`, `changes-<arch>.zip`) exist.
- **`render`** prints exactly what will be deployed, without calling AWS. A copy is kept in the station's private state (`/var/lib/iot-fleet/build/`), which only `iot-fleet` can read.
- **`deploy`** sends the release to every device in the ring.

Release names belong to their service: `base p1` and `aprs r1` are separate releases, and a release can be deployed only to its own service's rings.

Then check an enrolled canary device:

```bash
iotctl status edge-rpi-1a2b3c4d                 # deployments and installed components
iotctl data   edge-rpi-1a2b3c4d                 # S3 objects and today's CSV (after 10-15 minutes)
iotctl health edge-rpi-1a2b3c4d                 # core device status and recent logs
iotctl release verify-canary base p1 edge-rpi-1a2b3c4d
iotctl release verify-canary aprs r1 edge-rpi-1a2b3c4d
```

When you have production devices, promote with `iotctl release deploy Base-Prod p1` and `iotctl release deploy APRS-Prod r1`, as in step 5 below.

## Releasing a new version

1. **Change the component.** Bump `ComponentVersion` and the artifact `URI` together. Published versions are immutable; `publish` never overwrites a registered version's artifacts. If the change needs another program or library, add its Ubuntu package to the component's `artifact.lock` and rebuild ([Self-contained artifacts](#self-contained-artifacts)); devices install nothing for a component. Only a change to the device baseline itself (a new device permission, say) goes through `edge/host-prep.sh` and a Base release, rolled out first.
2. **Prepare and publish:** run `iotctl release prepare aprs r2 --config MYCALL=N0CALL-10`, then `iotctl release publish-release aprs r2`.
3. **Canary:** `iotctl release deploy APRS-Canary r2` ◀ APPROVAL POINT.
4. **Promotion checks:** run `iotctl release verify-canary aprs r2 <canary-thing>` on one canary device **of each architecture** you run (Raspberry Pi `aarch64`, Intel NUC `x86_64`). All of these must hold:
   - the thing is in `APRS-Canary` (and not in `APRS-Prod`);
   - the deployment `SUCCEEDED`;
   - every component of the service matches the manifest, and none is broken;
   - the core device is `HEALTHY`;
   - if the service uploads data, a fresh upload exists since the deployment.
5. **Production:** `iotctl release deploy APRS-Prod r2` ◀ APPROVAL POINT.
   - It is refused without a canary pass for this exact manifest.
   - It is also refused if the production ring holds devices of an architecture that no canary pass covered. A component that works on a Pi can still fail on a NUC.

**Base releases** follow the same steps, with two differences:
- `verify-canary base` also runs a `check` job on the device and requires the host update applied (release, `result=ok`), the device's package state equal to the change set's, no baseline drift and no pending reboot. If `iotctl device check` reports `reboot_required=yes`, reboot the canary with `iotctl device reboot <thing>` first.
- `deploy Base-Prod` needs a canary pass for every architecture **and service** present in `Base-Prod`, because the host update must be proven alongside each service's components.

Manifests are SHA-256-locked. Malformed or missing values stop before any AWS call. Deployments, canary verifications and the deployment history record the person who ran them.

Other release commands: `iotctl release status <ring>`, `iotctl release history <ring>`, `iotctl release cancel <ring>`.

### Rollout, failure and rollback behavior

These settings live in each service's `deployment.template.json`:

- **Rollout rate:** 2 devices per minute, doubling after every 2 successes, up to 20 per minute.
- **Abort:** the deployment is canceled when **20%** of executions fail, once at least **2** have run. With one or two canary devices it may never trip, so `verify-canary` is the gate.
- **Per-device rollback:** `failureHandlingPolicy: ROLLBACK` returns a failing device to its previous Greengrass component state.
- **Cancel:** `iotctl release cancel <ring>` stops a rollout. Devices that already succeeded keep that release. To roll them back, redeploy the previous manifest: `iotctl release history APRS-Prod`, then `iotctl release deploy APRS-Prod r1 --rollback`.
- **What Greengrass rollback does not cover:** OS packages, firmware and the host baseline. Those change only through Base releases (HostUpdate), and a Greengrass rollback of a Base release does not undo them.

## Configuration

A service's settings come from two places:

- **Fixed values** go in the service's `deployment.template.json`.
- **Values that change per release** are declared in `service.conf` as `CONFIG_<VAR>=<regex>`. The template uses them as `{{CONFIG:<VAR>}}`, and each release pins them with `--config`.

APRS (`mgt-station/services/aprs/`):

| Component | Key | Default | Notes |
|---|---|---|---|
| Receiver | `Frequency` | `144.39M` | North American APRS frequency |
| Receiver | `Gain` / `PPM` | `42` / `0` | Tune for your dongle |
| Receiver | `DeviceIndex` | `0` | RTL-SDR index, or the dongle's EEPROM serial (`rtl_test` lists both). Use the serial when a device carries more than one dongle, for example one for APRS and one for ADS-B |
| Receiver | `MyCall` | `N0CALL` | From the release's `CONFIG_MYCALL` (validated callsign-SSID) |
| Receiver | `LogDir` | `/var/lib/iot-services/aprs/logs` | Under the baseline's service data directory (owned by `ggc_user`); created by the Receiver |
| Uploader | `Bucket` | — | Set to `DATA_BUCKET` |
| Uploader | `LogDir` | `/var/lib/iot-services/aprs/logs` | Must match the Receiver's |
| Uploader | `Prefix` | `aprs` | Must stay the service's `DATA_PREFIX` (`aprs`): devices may write only `aprs/thing=<own thing>/` |
| Uploader | `IntervalSec` | `300` | Upload check interval |
| Uploader | `RetentionDays` | `7` | Local days kept (only once uploaded) |

## Adding a service

1. **Create the folder** `mgt-station/services/<service>/` (lowercase, for example `adsb/`). [SERVICE-AUTHORING.md](SERVICE-AUTHORING.md) covers what components may rely on and how to write them. The folder holds:
   - **`service.conf`**: see `services/aprs/service.conf` for every key.
     - `SERVICE` names the rings (`ADSB` gives `ADSB-Canary` and `ADSB-Prod`).
     - `COMPONENT_PREFIX` must be `com.ne2z.<service>.`, and every component in `COMPONENTS` must start with it.
     - `DATA_PREFIX`, if the service uploads to S3, must be unique.
     - Add a `CONFIG_<VAR>` line, with an anchored regex, for each per-release setting.
   - **`mgt-station/services/<service>/components/<name>/recipe.yaml`** and its artifacts, for each component. Recipes run as the unprivileged `ggc_user` and never change the host. A component that needs programs beyond the baseline ships them as per-architecture zips ([Self-contained artifacts](#self-contained-artifacts)), with one manifest per architecture.
   - **`deployment.template.json`**, which must deploy exactly the service's components, using `{{VERSION:<component>}}`. Copy `services/aprs/deployment.template.json` as a start.
2. **Check it:** `tests/run.sh`. It refuses overlapping component prefixes, duplicate data prefixes, a component claimed by two services, and a template that doesn't match the release.
3. **Install the update on the station:** commit, then re-run `mgt-station/install.sh` on the management station ([DEVICE-MANAGEMENT.md](DEVICE-MANAGEMENT.md#update-the-management-stations-code)).
4. **Update AWS:** from the workstation, with an `AdministratorAccess` session (`aws sso login --profile fleet`):
   - re-run `workstation/7_create_iot-deployment-groups.sh` to create the new rings;
   - if the service has a `DATA_PREFIX`, also re-run Steps 3.6 and 3.9 of [FIRST-TIME-SETUP.md](FIRST-TIME-SETUP.md#part-3-aws-resources-scripts), so devices may upload under it and the station may read it.
5. **Release it:** `iotctl release prepare <service> r1 …`, `publish-release`, then deploy to `<SERVICE>-Canary`.
6. **Give it devices:** enroll new devices with `--service <SERVICE>-Canary`, or move an existing device with `iotctl rings add <thing> <SERVICE>-Canary --switch-service` (it then stops running its old service). Keep at least one canary of the new service on each architecture you run: from the moment a device of the new service is in `Base-Prod`, Base releases need a canary of that service too.

## Self-contained artifacts

Devices run the same baseline whatever services they carry, so a component brings its own programs. They are taken from pinned Ubuntu 24.04 packages, one zip per architecture, built on the workstation and committed beside the recipe.

**What the baseline provides** (and a bundle never includes): glibc and the packages Ubuntu marks required or important, `libusb-1.0`, `libudev`, `libdbus`, `python3` with `boto3`, BlueZ. `ggc_user` may open USB devices (`plugdev`), USB serial ports (`dialout`) and the BlueZ D-Bus API (`bluetooth`), and may run `sudo /usr/local/sbin/iot-wifi scan`.

**The lock.** `artifact.lock` in the component's folder names what to bundle:

```
TOP=rtl-sdr direwolf          # Ubuntu packages to bundle (their dependencies come along)
BIN=rtl_fm rtl_test direwolf  # programs copied from usr/bin into the zip's bin folder
ZIP=receiver                  # receiver-aarch64.zip and receiver-x86_64.zip
ARM64=… AMD64=…               # exact versions, written by `lock`
```

**Build** (on the workstation; no root, the workstation's own apt is not touched):

```bash
workstation/components/build-artifact.sh lock aprs com.ne2z.aprs.Receiver    # resolve and pin versions for arm64 and amd64
workstation/components/build-artifact.sh build aprs com.ne2z.aprs.Receiver   # download, extract, zip
git add mgt-station/services/aprs/components/com.ne2z.aprs.Receiver && git commit
```

- **`lock`** resolves `TOP` in the Ubuntu 24.04 archives (`noble`, `-updates`, `-security`; `main` and `universe`) for each architecture, drops what the baseline provides, and writes the exact versions. Review the list before you commit it.
- **`build`** downloads exactly those versions through a private apt configuration under `workstation/build/`. apt checks the archive signatures with Ubuntu's keyring and each package's hash. It copies the `BIN` programs to the zip's `bin` folder (refusing a program built for the wrong CPU), each shared library once to its `lib` folder under the name the loader asks for, and `usr/share/<program>` to its `share` folder. Each zip holds a `build-info` listing every package and every file's SHA-256, and a copy is written beside it as `<zip>-<arch>.build-info`.
- The build is reproducible: the same lock gives byte-identical zips, so a rebuild that changes a zip means the inputs changed.
- When a locked version leaves the archive (Ubuntu keeps only the latest update), `build` fails; run `lock` again, review and rebuild.
- A new zip is a new component version: bump `ComponentVersion` and the URIs.

**The recipe** has one manifest per architecture, `architecture: aarch64` with the `-aarch64.zip` and `architecture: amd64` with the `-x86_64.zip`. `tests/run.sh` and `publish` refuse any other architecture, or a zip in the wrong manifest. The Install step unpacks the zip into `{work:path}/runtime` with `unpack-runtime.py`, which checks every file against `build-info` and replaces the previous runtime only once the new one is complete. The Run step puts `runtime/lib` on `LD_LIBRARY_PATH` and runs the programs from `runtime/bin`. See `services/aprs/components/com.ne2z.aprs.Receiver/`.

## Data layout and retention

- **Object key:** each service uploads under its own `DATA_PREFIX`. For APRS: `s3://<data-bucket>/aprs/thing=<thing>/dt=<YYYY-MM-DD>/<thing>_<YYYY-MM-DD>.csv`. `<thing>` comes from Greengrass (`AWS_IOT_THING_NAME`).
- **Who may write where:** a device may write only under `<prefix>/thing=<its own thing>/`, for each registered prefix.
- **Versions:** each upload rewrites the day's object, and prior versions are kept for 30 days.
- **Storage class:** current objects move to Glacier Instant Retrieval after 90 days and are kept indefinitely. Retirement never deletes data.

## Troubleshooting

| Symptom | Check |
|---|---|
| Receiver/Uploader `Install` fails ("not installed") | Baseline drift: the device lacks a package or setting the recipe checks for. `iotctl device check <thing>`, then deploy a Base release with the current baseline ([DEVICE-MANAGEMENT.md](DEVICE-MANAGEMENT.md#host-updates)) |
| `deploy APRS-Prod` is refused: `no canary verification` | No canary pass for this exact manifest. Run `iotctl release verify-canary aprs <release> <canary-thing>` |
| `deploy APRS-Prod` is refused: `has devices with no canary verification of …` | The production ring holds a device type that no canary covered. Verify a canary device of that architecture (add one to `APRS-Canary` if you have none). For `Base-Prod` the list is architecture-service pairs, such as `x86_64-adsb` |
| `verify-canary base` fails on the host report | `iotctl device check <thing>`: reboot if `reboot_required=yes`; see `host_update_detail` for a failed update, and compare `packages_sha256` with `host_update_packages_to` |
| `publish-release base` says `changes-<arch>.zip` or `nucleus-<arch>.zip` is missing | On the workstation: `workstation/hostupdate.sh build …` and `workstation/image.sh hostupdate-artifact` (after `pin-greengrass`), commit, and update the station |
| HostUpdate fails: `package state … is not one this change set was built from` | The device's packages changed outside HostUpdate, or it runs an image whose state was never recorded. See [Host update recovery](DEVICE-MANAGEMENT.md#host-update-recovery) |
| `prepare` says the manifest already exists | Manifests are immutable. Choose a new release name (`r3`, `r4`…) |
| `invalid ring` or `unknown service` | Ring names are `<Service>-Canary` / `<Service>-Prod` of a registered service: `iotctl release services` lists them |
| Your component change doesn't reach the devices; `publish` logged `already registered (DEPLOYABLE); artifacts left untouched` | That version was already published, so nothing was uploaded. Bump `ComponentVersion` and the artifact `URI` together, then prepare and publish a new release |
| No S3 data after a deployment | Wait 10–15 minutes, then `iotctl health <thing>` for component logs, and `iotctl status <thing>` for the deployment state |
