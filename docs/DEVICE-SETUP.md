# Device setup

This document walks you through turning a Raspberry Pi 4/5 or an Intel N100 NUC into an enrolled edge device: building its image, preparing each device, and approving it when it first boots. You need a finished [first-time setup](FIRST-TIME-SETUP.md).

You build one image per platform (`rpi`, `nuc`) per management station, and again when the device baseline or Greengrass changes. You repeat the per-device steps for every new device. The image carries no service software: its one service (APRS, ADSB, …) arrives through Greengrass once the device is enrolled into that service's ring.

**Images are built entirely on the administrator workstation.** The management station builds nothing and runs no image commands. It only publishes its *public* identity, which every image must contain so that devices can recognise the station: the station CA certificate, the `iot-fleet` SSH public key and its address. `mgt-station/install.sh` writes these to `/etc/iot-fleet/public/` (readable by anyone, no secrets), and the workstation copies them with `scp`. The image scripts refuse to run on the management station.

## What you need

- **Devices:** a Raspberry Pi 4 or 5, or an Intel N100 NUC, each with wired Ethernet, at least 1 GB RAM and at least 32 GB of storage (SD card for the Pi, internal SSD or eMMC for the NUC). All run Ubuntu 24.04 LTS Server, 64-bit. No keyboard, screen or SSH access is needed once the image is on them. Plus whatever the services need (for APRS: an RTL-SDR dongle and a 2 m antenna).
- **On the workstation:** a clone of this repository at the **same commit the management station runs**, SSH access to the management station, `sudo`, and the image tools (`sudo apt install -y xz-utils qemu-utils qemu-user-static binfmt-support cloud-guest-utils e2fsprogs gpg ubuntu-keyring ubuntu-cloudimage-keyring`). For Pis, Raspberry Pi Imager and an SD-card reader; for NUCs, a USB stick for the token (and one to flash the disk from, see step 3). See [Step 1.3](FIRST-TIME-SETUP.md#step-13-install-the-image-building-tools).
- **Disk space on the workstation:** at least **25 GB free** for one platform, and **50 GB free** if you build both Pi and NUC images, rebuild, or keep older images. The build unpacks the base image to a raw file (about 4 GB, growing to the 8 GB image size while packages install), then compresses it to a `.img.xz` of 1 to 2 GB. The downloaded base image (1.3 GB for the Pi) stays cached under `build/`. A failed build now deletes its partial files; on older versions, remove leftovers with `rm -f build/image/*.img build/image/*.part`. To build on a bigger disk, set `FLEET_STATE_DIR=/path/with/space` for every `workstation/` command: `build/` then lives there instead of in the clone.
- **On the management station:** an account in the `iot-management` group, for tokens and approval (steps 4, 6 and 7).

## Steps at a glance

| Step | Where | What | How often |
|---|---|---|---|
| 1 | workstation | pin the base images and Greengrass, create a bundle per platform | once per image |
| 2 | workstation | build the image | once per image |
| 3 | workstation / device | write the image to the device's storage | per device |
| 4 | management station | create an enrollment token | per device |
| 5 | workstation | write the token onto the Pi card or a token stick | per device |
| 6 | device, then management station | boot the device, approve its request | per device |
| 7 | management station | verify the enrollment | per device |

## How a device joins the fleet

The image is the same for every device of a platform and holds nothing secret: no device keys, no certificates, no tokens. Each device gets its identity on its first boot:

1. The device derives its thing name from its hardware: `edge-rpi-<last 8 hex digits of the Pi serial>`, or `edge-nuc-<8 hex digits of sha256(SMBIOS UUID, board serial, built-in Ethernet MAC)>`. The MAC is included because cheap N100 boards often share an SMBIOS UUID.
2. It generates its own private key, a CSR (certificate signing request) and an SSH host key. The keys never leave the device.
3. It connects to the management station's enrollment service over MQTT/TLS. It checks the management station against the station CA built into the image, and logs in with the one-time token, which it reads, in order, from the Pi card's boot partition, the NUC's EFI partition, or a USB stick labelled `IOT-TOKEN`.
4. It asks to be enrolled, reporting its OS, architecture and platform, then waits. **Nothing happens in AWS yet.**
5. An administrator checks the request on the management station and approves it into its rings. Only then does AWS IoT issue the device's certificate from its CSR.
6. The device collects its certificate, starts Greengrass, receives its rings' deployments, and from then on is managed only through AWS: Greengrass deployments (services and host updates), AWS IoT Jobs (reboots, checks, certificate rotation) and, for interactive shells, secure tunnels opened from the management station.

See [Who proves what, and how](SECURITY-MODEL.md#who-proves-what-and-how) for how the keys and certificates fit together.

---

## Build the image

### 1. Pin the inputs and create the bundles (workstation)

In the workstation's clone. Pinning is done once per version and committed, so every image built from that commit uses exactly those inputs. **This repository already pins the releases in the commands below (checked 2026-12-10), so you can go straight to the bundles.** Re-run the pin commands only to move to newer releases: find them at the links under "Newer releases" below, and commit the result:

```bash
# Raspberry Pi: Ubuntu 24.04.5 preinstalled server image (Pi 4 and Pi 5)
workstation/image.sh pin-base rpi https://cdimage.ubuntu.com/releases/24.04/release/ubuntu-24.04.5-preinstalled-server-arm64+raspi.img.xz b23371a5c8d02f612c26e7c18cacb81c5a48f968c7c66a2645391320aa94351e
# NUC: Ubuntu 24.04 server cloud image, release 20261017
workstation/image.sh pin-base nuc https://cloud-images.ubuntu.com/releases/noble/release-20261017/ubuntu-24.04-server-cloudimg-amd64.img 04e8f2461a16a44e78a370284471f29616cdd9baf1893df25807b71f985b6c94
# Greengrass nucleus lite 2.7.0, one release .zip per architecture (arm64: Pi, amd64: NUC)
workstation/image.sh pin-greengrass --arch arm64 2.7.0 https://github.com/aws-greengrass/aws-greengrass-lite/releases/download/v2.7.0/aws-greengrass-lite-deb-arm64.zip bcf9906a697bf102e22aad6fa7ea21f4e2dc8918c70012a1bbc9e1e98c5d6e35
workstation/image.sh pin-greengrass --arch amd64 2.7.0 https://github.com/aws-greengrass/aws-greengrass-lite/releases/download/v2.7.0/aws-greengrass-lite-deb-x86-64.zip 5932bcdad632b1e1bf4dab95aae766ed15f82d9acb8dcbe842fc4101fff682e6
workstation/image.sh hostupdate-artifact               # the same nucleus lite pins, for host updates (HostUpdate component)
git add workstation/image/base-images.lock workstation/image/greengrass/artifacts.lock mgt-station/services/base/components/com.ne2z.platform.HostUpdate/nucleus-*.zip && git commit -m "Pin edge image inputs"

# one bundle per platform
workstation/image.sh bundle --platform rpi --station <you>@<management-station>   # writes edge-image-bundle-rpi.tar
workstation/image.sh bundle --platform nuc --station <you>@<management-station>   # writes edge-image-bundle-nuc.tar
```

- **What is pinned, and what isn't.** The pins are the Ubuntu base image per platform and the Greengrass nucleus lite package per architecture. AWS IoT Core and the Greengrass cloud service are managed by AWS and have no version to pin. The device also trusts Amazon Root CA 1, whose fingerprint `pin-greengrass` checks.
- **Newer releases.** Each `pin-*` command takes a URL and a sha256 that you copy from the publisher:
  - **Pi base image:** [SHA256SUMS](https://cdimage.ubuntu.com/releases/24.04/release/SHA256SUMS) in the [24.04 release folder](https://cdimage.ubuntu.com/releases/24.04/release/). Take the line for the highest `ubuntu-24.04.N-preinstalled-server-arm64+raspi.img.xz`; the first column is the sha256 (ignore the `*` before the name).
  - **NUC base image:** the [noble cloud images](https://cloud-images.ubuntu.com/releases/noble/). Open the newest `release-YYYYMMDD` folder and take the `ubuntu-24.04-server-cloudimg-amd64.img` line from its `SHA256SUMS`. Use the dated folder, not `release/`, which changes under you.
  - **Greengrass nucleus lite:** the [aws-greengrass-lite releases](https://github.com/aws-greengrass/aws-greengrass-lite/releases). Use the latest version number (without the `v`) and, for each architecture, the asset `aws-greengrass-lite-deb-arm64.zip` or `aws-greengrass-lite-deb-x86-64.zip`. The sha256 is the **digest** GitHub shows beside the asset. `pin-greengrass` unpacks the one `.deb` inside and records both hashes. It also accepts a direct `.deb` URL.
  - You don't have to trust the numbers you copy: `pin-base` checks the sha256 against Ubuntu's signed `SHA256SUMS`, and every pin refuses a download that doesn't match.
- **`pin-base`** downloads the release's `SHA256SUMS` and its signature `SHA256SUMS.gpg`, verifies the signature with Ubuntu's own keyring (`ubuntu-archive-keyring` for cdimage.ubuntu.com, `ubuntu-cloudimage-keyring` for cloud-images.ubuntu.com), checks that the signed list holds the sha256 you gave, then downloads the image and checks it. It writes `workstation/image/base-images.lock`. The Pi image (`preinstalled-server-arm64+raspi`) boots both Pi 4 and Pi 5. The NUC image is Ubuntu's amd64 server cloud image; the baseline adds the generic kernel, firmware and microcode for real hardware.
- **`pin-greengrass`** downloads the nucleus lite release for one architecture (a `.zip` holding one `.deb`, or the `.deb` itself), checks it against the release's SHA-256, checks that the package is for that architecture (its `Architecture` field, or, for a package labelled `all`, the machine type of every binary inside), checks Amazon Root CA 1, and writes `workstation/image/greengrass/artifacts.lock` (pinning one architecture keeps the other's pin). The downloads are cached under `build/` and not committed; on another clone they are downloaded again and checked against the locks.
- **`hostupdate-artifact`** packs the same pinned `.deb` per architecture into `nucleus-aarch64.zip` and `nucleus-x86_64.zip` in the HostUpdate component, so enrolled devices get that nucleus lite through a Base release. Re-run it, and bump the component's version, whenever you pin a new Greengrass version.
- **`bundle`** copies the management station's public files from `/etc/iot-fleet/public/` with `scp`, checks them, and packs the platform's bundle: this clone's `host-prep.sh` (the device baseline), the station's `station.conf`, CA certificate and SSH public key, and that architecture's pinned Greengrass files. It contains **no secrets**.
- **Same baseline as the station.** The management station also publishes the SHA-256 of its `host-prep.sh`. `bundle` refuses to continue if this clone's copy differs, because new devices would then start on a different baseline from the one the Base release's HostUpdate component maintains. Check out the commit the station runs, or update the station first. `--allow-baseline-mismatch` overrides the check; such devices converge on the Base release's baseline once enrolled.
- **No SSH access to the station from here?** Copy the four files in `/etc/iot-fleet/public/` some other way and use `bundle --platform <p> --from <dir>`.

### 2. Build the image (workstation)

```bash
workstation/image/build-image.sh --platform rpi --bundle edge-image-bundle-rpi.tar --prepare-only   # checks every input, no root
sudo workstation/image/build-image.sh --platform rpi --bundle edge-image-bundle-rpi.tar
sudo workstation/image/build-image.sh --platform nuc --bundle edge-image-bundle-nuc.tar

# record each image's package state, for HostUpdate change sets; commit it
workstation/hostupdate.sh states add arm64 build/image/edge-rpi-<date>-<baseline>.dpkg-status
workstation/hostupdate.sh states add amd64 build/image/edge-nuc-<date>-<baseline>.dpkg-status
git add mgt-station/services/base/components/com.ne2z.platform.HostUpdate/states && git commit -m "Record image package states"
```

- **What it does:** checks the base image against `base-images.lock` and the bundle against its `SHA256SUMS`; copies the base image to a raw image and grows it to 8 GB (`--size`); loop-mounts it; runs `host-prep.sh apply --image --platform <p>` in a chroot (the arm64 Pi image runs through `qemu-user-static` on an x86_64 workstation); removes SSH host keys, the machine-id, apt lists and logs; writes `/etc/iot-fleet/image-release`; and compresses the result to `build/image/edge-<platform>-<date>-<baseline>.img.xz`.
- **Records:** `build/image/<image>.manifest` lists the base image and its sha256, the `host-prep.sh` SHA-256 and version, the Greengrass version, the bundle's files and checksum, the station key fingerprint, the image's package state (`PACKAGES_SHA256`) and the image's sha256. `build/image/<image>.dpkg-status` is the image's dpkg database: record it with `hostupdate.sh states add` so change sets cover devices running this image. `iotctl device check <thing>` later reports which baseline and package state each device has.
- **Packages** come from the live Ubuntu archives at build time, on the workstation, so two builds of the same commit can differ in package versions; each build's package state is recorded. The finished image has no package sources and its update timers are masked: once enrolled, a device's packages change only through HostUpdate change sets ([DEVICE-MANAGEMENT.md](DEVICE-MANAGEMENT.md#package-change-sets)).
- `host-prep.sh apply` refuses anything but Ubuntu 24.04. It creates `iot-admin` (the only account), installs the firewall and Greengrass nucleus lite, purges cloud-init, snapd, unattended-upgrades and the WiFi supplicant, limits networking to wired Ethernet, and enables first-boot enrollment. On first boot each device grows its root filesystem to the whole disk (`iot-growfs`).

#### What the image contains

- A single account, `iot-admin`, which accepts only the management station's SSH key, and only from localhost (through a secure tunnel).
- A firewall that drops all inbound traffic and allows outbound traffic only to the management station.
- Greengrass nucleus lite for the platform's architecture, from the pinned `.deb`.
- Two trust anchors: the station CA (for enrollment) and Amazon Root CA 1 (for AWS).
- What components may use without root: USB devices, USB serial adapters, Bluetooth (BlueZ) and WiFi scan results, plus `/var/lib/iot-services/` for service data.
- No service software, no per-device identity and no token.

#### When to build a new image

- The device baseline (`edge/host-prep.sh`), a base image or the pinned Greengrass version changes. Enrolled devices get baseline, package and nucleus lite changes through a Base release instead; see [DEVICE-MANAGEMENT.md](DEVICE-MANAGEMENT.md#host-updates).
- The management station's SSH key, CA or address changes. Re-run `mgt-station/install.sh` on the station so it republishes `/etc/iot-fleet/public/`, then create new bundles. See [DEVICE-MANAGEMENT.md](DEVICE-MANAGEMENT.md#management-station-key-or-ca-change).

---

## Prepare and enroll each device

Each device needs a **one-time enrollment token**. The token is a password for a single enrollment: the management station creates it and keeps only a hash of it, and the device presents it on first boot to ask to join the fleet. The token is created on the management station, but you write it on the workstation, onto the Pi's card or a USB stick. You copy it from one terminal to the other. Two scripts on the workstation check the token and the target for you, because a device with a bad token fails without any message: it has no screen.

### 3. Write the image (workstation, or the NUC)

- **Pi:** write `edge-rpi-….img.xz` onto each card with Raspberry Pi Imager: **Choose OS → Use custom**. Don't apply Imager's OS customisation settings; the image already has its only account, and cloud-init (which would read them) is removed. Leave the card in the reader: Ubuntu mounts its boot partition at `/media/$USER/system-boot`.
- **NUC:** write `edge-nuc-….img.xz` onto the NUC's internal disk. Either take the SSD out and write it in a USB enclosure (`xz -dc edge-nuc-….img.xz | sudo dd of=/dev/sdX bs=4M conv=fsync status=progress`), or boot the NUC once from an Ubuntu live USB and write it from there the same way. Check the device name with `lsblk` first.

#### NUC firmware checklist

Set these once per NUC in its firmware setup (usually F2 or Del at power-on), before its first boot from the internal disk:

| Setting | Value | Why |
|---|---|---|
| Boot mode | UEFI only (CSM / legacy boot off) | the image boots through EFI; `/boot/efi` is also a token location |
| Boot order | internal disk first; USB boot off once the image is written | nobody can boot the NUC from a stick left in it |
| Secure Boot | may stay on | Ubuntu's shim, GRUB and kernel are signed |
| Firmware password | set, recorded with the device's records | keeps the boot settings as you left them |
| Power on after AC loss | on (often "AC Recovery" or "Restore on AC Power Loss") | an unattended NUC comes back after a power cut |
| Wake-on-LAN, PXE / network boot | off | nothing on the network can start or boot it |
| Onboard WiFi and Bluetooth | on | services may scan; the baseline never connects WiFi |
| Clock | correct to the minute (UTC is fine) | TLS checks fail on a far-off clock before NTP from the station takes over |

Also check that the wired Ethernet port is the one built into the board: the thing name is derived from the first built-in wired NIC (USB adapters are skipped), so it stays the same if you add a USB adapter later.

### 4. Create tokens (management station)

Each token is printed once and never again. The note is how you will recognise the device when it asks to enroll, so say where it goes (letters, digits, spaces and `._:/-` only).

```bash
iotctl token create --note "rack 2 card 7"                                     # one device
for n in 1 2 3; do iotctl token create --note "batch 2026-12-04 card $n"; done  # several: label the cards or sticks 1, 2, 3
```

- Tokens are single-use and expire after 14 days by default (`--expires-days N`, 1–90).
- The management station keeps only hashes. Housekeeping commands (`token list`, `token revoke`, `token purge`) are in [DEVICE-MANAGEMENT.md](DEVICE-MANAGEMENT.md#enrollment-tokens).

### 5. Write the tokens (workstation)

There are three places a token can go. The device looks in this order, and the scripts recognise each one from its contents:

| Target | Use for | How it's recognised | Notes |
|---|---|---|---|
| Pi boot partition (`system-boot`) | Pi | `config.txt` and `cmdline.txt` | the default: `/media/$USER/system-boot` |
| EFI partition of the NUC's disk | NUC, when you write the disk on the workstation | an `EFI/` folder | mount the disk's first partition after writing the image |
| USB stick labelled `IOT-TOKEN` | NUC (or a Pi) | a vfat filesystem with that label | prepare once with `sudo mkfs.vfat -n IOT-TOKEN /dev/sdX1`; Ubuntu mounts it at `/media/$USER/IOT-TOKEN` |

- **The stick** is plugged into the device for its first boot. The device mounts it read-only, copies the token, then remounts it writable only to wipe the token, so the stick can be reused for the next device.
- A path that matches none of the three is refused, so a token never lands on the wrong disk.

Copy the printed line or lines, then:

```bash
workstation/write-token.sh                          # one Pi card: paste the token when asked
workstation/write-token.sh /media/$USER/IOT-TOKEN   # one token stick
workstation/write-token.sh /mnt/nuc-efi             # the EFI partition of a NUC disk
workstation/write-tokens.sh                         # several cards or sticks: paste all the lines, press Enter
                                                    # on an empty line, then insert each numbered one in turn
```

- **What the scripts check:** the target is a Pi boot partition, a NUC EFI partition or a vfat stick labelled `IOT-TOKEN`; the token is complete (the same format check the device makes); the target doesn't already hold a token, which catches a card or stick you forgot to swap. They read the file back after writing it.
- **What they print:** only the token id (the part before the `.`), never the secret. Match the ids against `iotctl token list` on the management station. The pasted token isn't shown on screen.
- **Another mount point:** pass it as an argument, for example `workstation/write-token.sh /mnt/e`. On WSL2, mount the card's Windows drive letter first: `sudo mount -t drvfs E: /mnt/e`.
- **Replacing a token on a card or stick:** `workstation/write-token.sh --force`, then revoke the old token on the management station with `iotctl token revoke <id>` (the script prints the id).
- **Tokens not written** (skipped, or the batch ended early) stay valid until they expire. The batch script lists them; revoke any you won't use.
- **Eject each card or stick** before you remove it (eject icon in the Files app). The scripts flush the file to the card, but ejecting is still the safe way to remove it.

### 6. Boot and approve (device, then management station)

Put each card in its Pi (or plug the token stick into the NUC), connect the wired network and whatever the device's services need (for APRS, the RTL-SDR dongle and antenna), and power it on. The device moves the token off the card, EFI partition or stick, generates its keys and asks to be enrolled. Then, on the management station:

```bash
iotctl enroll queue                            # thing, token, SSH host key fingerprint, OS, last seen
iotctl enroll show edge-rpi-1a2b3c4d
iotctl enroll approve edge-rpi-1a2b3c4d --base Base-Canary --service APRS-Canary
                                               # ◀ APPROVAL POINT: type edge-rpi-1a2b3c4d:Base-Canary,APRS-Canary
```

- **The thing name** comes from the hardware: `edge-rpi-…` from the Pi's serial number, `edge-nuc-…` from the NUC's SMBIOS identity and built-in Ethernet MAC. `enroll show` also shows the reported platform (`rpi4`, `rpi5` or `nuc`).
- **Before approving,** check that the token id and note match the device you prepared. `enroll show` displays who created the token and its note.
- **Approving:**
  - checks the OS, architecture and platform the device reported (`enroll show`) against the supported targets: an `edge-rpi-…` must report `aarch64`, an `edge-nuc-…` `x86_64`
  - issues the certificate from the device's CSR, binds it exclusively to the thing, records its `platform` and `arch` as thing attributes, adds the thing to its rings, and pins the device's SSH host key
  - releases the certificate to the device
- **Which rings:**
  - `--base` is required: exactly one of `Base-Canary` or `Base-Prod`. The Base ring carries the secure tunnel and host updates.
  - `--service <ring>` is required, exactly once: every device runs exactly one service (for example `APRS-Canary` on one device, `ADSB-Canary` on another). Switch it later with `iotctl rings add <thing> <ring> --switch-service` ([DEVICE-MANAGEMENT.md](DEVICE-MANAGEMENT.md#change-a-devices-rings)).
  - Enroll new devices into canary rings unless you have a reason not to. Any production ring (`Base-Prod`, `APRS-Prod`, …) also requires `--approve-production`.
- **Refusals:** a request whose thing name is already in use, already in another group, or claimed by two tokens is refused or held as a conflict. `iotctl enroll reject <thing|token> --reason …` closes a request and revokes its token.
- **Retries:** an interrupted approval is safe to re-run; it never creates a second active certificate.

### 7. Verify the enrollment (management station)

```bash
iotctl enroll verify edge-rpi-1a2b3c4d          # after the device picked up its certificate (≤ ~10 min)
iotctl status edge-rpi-1a2b3c4d                 # deployments and installed components
```

The device destroys its token once enrolled. It then runs whatever releases are deployed to its rings. If a ring has no deployment yet, the device waits; publish and deploy one with [APP-MANAGEMENT.md](APP-MANAGEMENT.md#your-first-releases).

## Network at first boot

From its first boot, a device talks only to the management station, and only over wired Ethernet: WiFi is never associated. The image names the station by its IP address (`STATION_EDGE_IP`, published by the station as `STATION_HOST` in `station.conf`), so the device never sends a DNS query to any server but the station's; `bundle` refuses a `station.conf` that names the station otherwise. The only other traffic is DHCP and IPv6 neighbor discovery on the local link, which bring the network up.

## Troubleshooting

| Symptom | Check |
|---|---|
| `bundle` says `host-prep.sh` differs from the management station's | The workstation clone and the station run different commits. `git log -1` on both; check out the station's commit, or update the station first ([DEVICE-MANAGEMENT.md](DEVICE-MANAGEMENT.md#update-the-management-stations-code)) |
| `pin-base` says the signature does not verify | The URL points at a mirror or a release whose `SHA256SUMS.gpg` isn't signed by the expected key, or the keyring package is missing (`sudo apt install ubuntu-keyring ubuntu-cloudimage-keyring`). Use the cdimage.ubuntu.com (Pi) or cloud-images.ubuntu.com (NUC) release directory |
| `workstation/image/build-image.sh` says arm64 binfmt is not registered | `sudo apt install qemu-user-static binfmt-support`, then check `ls /proc/sys/fs/binfmt_misc/qemu-aarch64` |
| `bundle` asks for your SSH password, or your key passphrase more than once | `bundle` makes one SSH login to the management station. A password prompt means your key isn't installed there: run `ssh-copy-id <you>@<management-station>` ([Step 4.1](FIRST-TIME-SETUP.md#step-41-prepare-the-host-and-ssh-access)). To type the passphrase only once per session, run `ssh-add` first |
| `bundle` says a station file is missing | The station was installed before it published `/etc/iot-fleet/public/`. Re-run `sudo mgt-station/install.sh --env station.env` on it |
| A token script says the path is not a token target | The card or stick isn't mounted, or you passed the wrong path. Ubuntu mounts a Pi card at `/media/$USER/system-boot` and a token stick at `/media/$USER/IOT-TOKEN`; the stick must be vfat with exactly that label. On WSL2, mount the drive letter first |
| Device never appears in `iotctl enroll queue` | Is the token on the card's boot partition, the NUC's EFI partition or the `IOT-TOKEN` stick (`iot-enroll.token`) and not expired (`iotctl token list`)? Is the wired network connected (WiFi is never used)? Can the device reach the management station on 8884? Check `journalctl -u iot-enrolld` and the mosquitto log on the management station |
| Request shows `conflict` | Two tokens claimed one thing, or a device changed its CSR. Reject the wrong one with `iotctl enroll reject <token> --reason …` |
| NUC doesn't boot the image | Firmware still in legacy/CSM mode, or the internal disk isn't first in the boot order ([NUC firmware checklist](#nuc-firmware-checklist)) |
| NUC enrolled under a new thing name after a hardware change | The name comes from the SMBIOS UUID, board serial and built-in NIC MAC. A replaced board is a new device: retire the old thing ([DEVICE-MANAGEMENT.md](DEVICE-MANAGEMENT.md#retire-a-device)) and enroll it again |
| Approved, but `verify` says `NOT_REGISTERED` | The device checks back every 30 s, backing off to 10 min. Then check that Greengrass can reach AWS through the management station (nginx stream log `/var/log/nginx/iot-fleet-stream.log`) |
