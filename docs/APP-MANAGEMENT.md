# Application management

This document covers the software that runs on the Pis: what it is, how a release is built and tested, and how it reaches the fleet through AWS IoT Greengrass. Operating-system packages and the host baseline are handled separately, through `iotctl patch` ([DEVICE-MANAGEMENT.md](DEVICE-MANAGEMENT.md#patch-the-os-and-baseline)).

Every command runs as `iotctl …` from your own account on the management station, and each one is audited.

## Key ideas

- **Greengrass nucleus lite:** the small agent on each Pi that receives software from AWS and runs it. It is installed from the image, not deployed.
- **Component:** one piece of software Greengrass manages, with a name and a version, for example `com.ne2z.aprs.Receiver` 1.1.0. A published component version never changes; a change means a new version.
- **Recipe:** the component's description (`mgt-station/components/<name>/recipe.yaml`): its version, its settings and their defaults, the files it needs (*artifacts*), and how to install and run it.
- **Artifact:** a file a component needs, such as a script. Artifacts are uploaded to the fleet's artifact S3 bucket and downloaded by the Pis.
- **Deployment:** an instruction from AWS to every Pi in a thing group: "run exactly these component versions, with these settings". When a Pi joins the group, it receives the group's current deployment automatically.
- **Ring:** the fleet's two thing groups used for staged deployments. `APRS-Ring0` is the canary ring: a few Pis that get every release first. `APRS-Ring1` is production.
- **Release manifest:** this project's record of one release (`releases/<name>.env`): the exact version of each of the four components, plus the station callsign. The same manifest is deployed to Ring0, checked, then deployed unchanged to Ring1.

## What runs on each Pi

| Component | Source | Does |
|---|---|---|
| `com.ne2z.aprs.Receiver` | this repository (`mgt-station/components/`) | pipes `rtl_fm` into Direwolf (receive-only: no transmit, no network ports) and writes one log file per UTC day |
| `com.ne2z.aprs.Uploader` | this repository (`mgt-station/components/`) | every 5 minutes, uploads changed logs to the data bucket |
| `aws.greengrass.SecureTunneling` | AWS | lets the management station open secure tunnels to the Pi. **Every release must include it:** it is the only management path to the Pis |
| `aws.greengrass.SystemLogForwarder` | AWS | sends Greengrass logs to CloudWatch |

Greengrass nucleus lite itself is not a component here. It is installed from the `.deb` pinned in the image ([DEVICE-SETUP.md](DEVICE-SETUP.md#1-pin-greengrass-and-create-the-image-bundle-workstation)).

## How changes reach devices

| Change | Path |
|---|---|
| Component (Receiver, Uploader) or AWS component versions | release manifest → canary → production (`iotctl release`), this document |
| Component settings (frequency, gain, upload interval…) | `mgt-station/deployments/ring.template.json`, then a release, this document |
| OS packages, rtl-sdr/direwolf/boto3, udev/modprobe, firewall, sshd, first-boot agent, rotation helper | `edge/host-prep.sh` → `iotctl patch` ([DEVICE-MANAGEMENT.md](DEVICE-MANAGEMENT.md#patch-the-os-and-baseline)) |
| Greengrass nucleus lite | a new image ([DEVICE-SETUP.md](DEVICE-SETUP.md#when-to-build-a-new-image)). **Upgrading nucleus lite on enrolled devices is not automated yet**: reflash with a new image and re-enroll |
| Management station key, CA and address | a new image; running devices: [DEVICE-MANAGEMENT.md](DEVICE-MANAGEMENT.md#management-station-key-or-ca-change) |

---

## Your first release

Do this once, after [first-time setup](FIRST-TIME-SETUP.md). It can come before or after you enroll your first Pi ([DEVICE-SETUP.md](DEVICE-SETUP.md)).

```bash
iotctl release prepare r1 --mycall N0CALL-10   # pins all four versions; AWS versions resolved once
iotctl release publish-release r1              # recipe checks, upload, register, wait for DEPLOYABLE
iotctl release render APRS-Ring0 r1            # prints the deployment JSON (no AWS)
iotctl release deploy APRS-Ring0 r1            # ◀ APPROVAL POINT
```

- **`prepare`** writes the release manifest `releases/r1.env`. `--mycall` is your station callsign and SSID; replace `N0CALL-10` with yours.
- **`publish-release`** checks the recipes, uploads the artifacts, registers the component versions with Greengrass and waits until AWS reports them `DEPLOYABLE`.
- **`render`** prints exactly what will be deployed, without calling AWS. A copy is kept in the station's private state (`/var/lib/iot-fleet/build/`), which only `iot-fleet` can read.
- **`deploy`** sends the release to every Pi in `APRS-Ring0`.

Then check an enrolled canary Pi:

```bash
iotctl status edge-rpi-1a2b3c4d                 # deployments and installed components
iotctl data   edge-rpi-1a2b3c4d                 # S3 objects and today's CSV (after 10-15 minutes)
iotctl health edge-rpi-1a2b3c4d                 # core device status and recent logs
iotctl release verify-canary r1 edge-rpi-1a2b3c4d
```

When you have production Pis in `APRS-Ring1`, promote with `iotctl release deploy APRS-Ring1 r1`, as in step 5 below.

## Releasing a new version

1. **Change the component.** Bump `ComponentVersion` and the artifact `URI` together. Published versions are immutable; `publish` never overwrites a registered version's artifacts. If the change needs a new OS package or host setting, change `edge/host-prep.sh` and roll it out with `iotctl patch` first. Recipes only check their prerequisites.
2. **Prepare and publish:** run `iotctl release prepare r2 --mycall N0CALL-10`, then `iotctl release publish-release r2`.
3. **Canary:** `iotctl release deploy APRS-Ring0 r2` ◀ APPROVAL POINT.
4. **Promotion checks:** `iotctl release verify-canary r2 <canary-thing>`. All of these must hold:
   - the thing is in `APRS-Ring0` only
   - the deployment `SUCCEEDED`
   - all four components match the manifest, and none is broken
   - the core device is `HEALTHY`
   - a fresh S3 upload exists since the deployment
5. **Production:** `iotctl release deploy APRS-Ring1 r2` ◀ APPROVAL POINT. This is refused without a canary pass for this exact manifest.

Manifests are SHA-256-locked. Malformed or missing values stop before any AWS call. Deployments, canary verifications and the deployment history record the person who ran them.

Other release commands: `iotctl release status <ring>`, `iotctl release history <ring>`, `iotctl release cancel <ring>`.

### Rollout, failure and rollback behavior

These settings live in `mgt-station/deployments/ring.template.json`:

- **Rollout rate:** 2 devices per minute, doubling after every 2 successes, up to 20 per minute.
- **Abort:** the deployment is canceled when **20%** of executions fail, once at least **2** have run. With one or two canary Pis it may never trip, so `verify-canary` is the gate.
- **Per-device rollback:** `failureHandlingPolicy: ROLLBACK` returns a failing device to its previous Greengrass component state.
- **Cancel:** `iotctl release cancel <ring>` stops a rollout. Devices that already succeeded keep that release. To roll them back, redeploy the previous manifest: `iotctl release history APRS-Ring1`, then `iotctl release deploy APRS-Ring1 r1 --rollback`.
- **What Greengrass rollback does not cover:** OS packages, firmware and the host baseline. Those change only through `iotctl patch`.
- **Keep SecureTunneling:** every release must include `aws.greengrass.SecureTunneling`. It is the only management path to the Pis.

## Configuration

Recipe defaults can be overridden per deployment in `mgt-station/deployments/ring.template.json`.

| Component | Key | Default | Notes |
|---|---|---|---|
| Receiver | `Frequency` | `144.39M` | North American APRS frequency |
| Receiver | `Gain` / `PPM` | `42` / `0` | Tune for your dongle |
| Receiver | `DeviceIndex` | `0` | RTL-SDR index |
| Receiver | `MyCall` | `N0CALL` | From the manifest's `MYCALL` (validated callsign-SSID) |
| Receiver | `LogDir` | `/var/lib/aprs/logs` | Created by the host baseline |
| Uploader | `Bucket` | — | Set to `DATA_BUCKET` |
| Uploader | `Prefix` | `fleet` | Must stay `fleet`: devices may write only `aprs/thing=<own thing>/` |
| Uploader | `IntervalSec` | `300` | Upload check interval |
| Uploader | `RetentionDays` | `7` | Local days kept (only once uploaded) |

## Data layout and retention

- **Object key:** `s3://<data-bucket>/aprs/thing=<thing>/dt=<YYYY-MM-DD>/<thing>_<YYYY-MM-DD>.csv`. `<thing>` comes from Greengrass (`AWS_IOT_THING_NAME`).
- **Versions:** each upload rewrites the day's object, and prior versions are kept for 30 days.
- **Storage class:** current objects move to Glacier Instant Retrieval after 90 days and are kept indefinitely. Retirement never deletes data.

## Troubleshooting

| Symptom | Check |
|---|---|
| Receiver/Uploader `Install` fails ("not installed") | Baseline drift: the Pi lacks a package or setting the recipe checks for. `iotctl patch scan <thing>`, then `apply` a plan ([DEVICE-MANAGEMENT.md](DEVICE-MANAGEMENT.md#patch-the-os-and-baseline)) |
| `deploy APRS-Ring1` is refused | No canary pass for this exact manifest. Run `iotctl release verify-canary <release> <canary-thing>` |
| `prepare` says the manifest already exists | Manifests are immutable. Choose a new release name (`r3`, `r4`…) |
| Your component change doesn't reach the Pis; `publish` logged `already registered (DEPLOYABLE); artifacts left untouched` | That version was already published, so nothing was uploaded. Bump `ComponentVersion` and the artifact `URI` together, then prepare and publish a new release |
| No S3 data after a deployment | Wait 10–15 minutes, then `iotctl health <thing>` for component logs, and `iotctl status <thing>` for the deployment state |
