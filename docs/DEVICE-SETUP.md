# Device setup

This document walks you through turning a Raspberry Pi into an enrolled fleet receiver: building the SD-card image, preparing each card, and approving the Pi when it first boots. You need a finished [first-time setup](FIRST-TIME-SETUP.md).

You build the image once per management station, and again when the Pi baseline or Greengrass changes. You repeat the per-card steps for every new Pi.

**Images are built entirely on the administrator workstation.** The management station builds nothing and runs no image commands. It only publishes its *public* identity, which every image must contain so that Pis can recognise the station: the station CA certificate, the `iot-fleet` SSH public key and its address. `mgt-station/install.sh` writes these to `/etc/iot-fleet/public/` (readable by anyone, no secrets), and the workstation copies them with `scp`. The image scripts refuse to run on the management station.

## What you need

- **For each receiver:** a Raspberry Pi 4 or 5 (devices run Ubuntu 24.04 LTS Server, 64-bit), an SD card of at least 32 GB, an RTL-SDR dongle and a 2 m antenna. No keyboard, screen or SSH access is needed.
- **For the default image build:** one extra Pi and SD card to use as the *build Pi*.
- **On the workstation:** a checkout of this repository at the **same commit the management station runs**, SSH access to the management station, Raspberry Pi Imager and an SD-card reader. For the optional pi-gen build, Docker. See [Install the software](FIRST-TIME-SETUP.md#install-the-software).
- **On the management station:** an account in the `iot-management` group, for tokens and approval (steps 4, 6 and 7).

## Steps at a glance

| Step | Where | What | How often |
|---|---|---|---|
| 1 | workstation | pin the Greengrass version and create the image bundle | once per image |
| 2 | workstation | build the image | once per image |
| 3 | workstation | flash the receiver's SD card | per Pi |
| 4 | management station | create an enrollment token | per Pi |
| 5 | workstation | write the token onto the card | per Pi |
| 6 | Pi, then management station | boot the Pi, approve its request | per Pi |
| 7 | management station | verify the enrollment | per Pi |

## How a Pi joins the fleet

The image is the same for every Pi and holds nothing secret: no device keys, no certificates, no tokens. Each Pi gets its identity on its first boot:

1. The Pi generates its own private key, a CSR (certificate signing request) and an SSH host key. The keys never leave the Pi.
2. It connects to the management station's enrollment service over MQTT/TLS. It checks the management station against the station CA built into the image, and logs in with the one-time token from its SD card.
3. It asks to be enrolled, then waits. **Nothing happens in AWS yet.**
4. An administrator checks the request on the management station and approves it into a ring. Only then does AWS IoT issue the Pi's certificate from its CSR.
5. The Pi collects its certificate, starts Greengrass, and from then on is managed only through secure tunnels opened from the management station.

See [Who proves what, and how](FIRST-TIME-SETUP.md#who-proves-what-and-how) for how the keys and certificates fit together.

---

## Build the image

### 1. Pin Greengrass and create the image bundle (workstation)

In the workstation's checkout:

```bash
workstation/image.sh pin-greengrass 2.2.0 <deb-url> <sha256-from-the-release-page>   # once per Greengrass version
git add workstation/image/greengrass/artifacts.lock && git commit -m "Pin Greengrass nucleus lite 2.2.0"
workstation/image.sh bundle --station <you>@<management-station>                       # writes edge-image-bundle.tar
```

- **`pin-greengrass`** downloads the Greengrass nucleus lite `.deb`, checks it against the SHA-256 from the release page, checks Amazon Root CA 1, and writes `workstation/image/greengrass/artifacts.lock`. Commit the lock file: it is the pin, so every image built from that commit gets exactly that version. The `.deb` itself is cached under `build/` and not committed. On another checkout, `bundle` downloads it again and checks it against the lock.
- **`bundle`** copies the management station's public files from `/etc/iot-fleet/public/` with `scp`, checks them, and packs `edge-image-bundle.tar`. It holds this checkout's `host-prep.sh` (the Pi baseline), the station's `station.conf`, CA certificate and SSH public key, and the pinned Greengrass files. It contains **no secrets**.
- **Same baseline as the station.** The management station also publishes the SHA-256 of its `host-prep.sh`. `bundle` refuses to continue if this checkout's copy differs, because new Pis would then start on a different baseline from the one `iotctl patch` maintains. Check out the commit the station runs, or update the station first. `--allow-baseline-mismatch` overrides the check; such Pis show as baseline `outdated` until patched.
- **No SSH access to the station from here?** Copy the four files in `/etc/iot-fleet/public/` some other way and use `workstation/image.sh bundle --from <dir>`.
- `--out FILE` writes the bundle somewhere other than `./edge-image-bundle.tar`.

### 2. Build the image (workstation)

Build the image from the bundle one of two ways. Both apply the same bundle, so Pis from either path end up with the same baseline. Raspberry Pi Imager, the SD-card reader and Docker (for pi-gen) are all on the workstation.

#### Default: apply the bundle on a build Pi

1. **Workstation:** flash **Ubuntu Server 24.04 LTS (64-bit)** onto the build Pi's card with Raspberry Pi Imager (*Other general-purpose OS → Ubuntu*). In Imager's settings, create a user and turn on SSH so you can reach the build Pi; `host-prep.sh` locks that user later and removes cloud-init, which Imager used to create it. Boot the build Pi with internet access and copy the bundle to it: `scp edge-image-bundle.tar <user>@<build-pi>:`.
2. **Build Pi:** apply the baseline, remove per-device identity and shut down, all in **one** `sudo` command:
   ```bash
   tar -xf edge-image-bundle.tar && cd bundle && sha256sum -c SHA256SUMS
   sudo sh -c 'bash host-prep.sh apply --platform rpi --station-conf station.conf --station-ca station-ca.pem \
       --station-key station-key.pub --greengrass greengrass \
     && rm -f /etc/ssh/ssh_host_* && truncate -s0 /etc/machine-id && poweroff'
   ```
   - `host-prep.sh apply` refuses anything but Ubuntu 24.04. It creates `iot-admin`, installs the firewall and Greengrass nucleus lite, purges cloud-init, snapd, unattended-upgrades and the WiFi supplicant, limits networking to wired Ethernet, and enables first-boot enrollment. On first boot each device grows its root filesystem to the whole card (`iot-growfs`). It also **locks and expires every other login account, including the one Raspberry Pi Imager created, and removes it from `sudo`**. From then on your account can't use `sudo` or log in again, which is why the cleanup has to run in the same command.
   - Your SSH session drops when the Pi powers off. Don't boot the card again, or it gets a new identity and you have to rebuild it.
   - If `apply` fails partway, your account may already be locked. Reflash the build card and start again.
3. **Workstation:** put the build Pi's card in the reader and copy it to an image file. Raspberry Pi Imager can write cards but can't read them, so use `dd`:
   ```bash
   lsblk -o NAME,SIZE,MODEL,MOUNTPOINTS            # find the card, e.g. sdb; check the size so you don't pick a system disk
   sudo umount /dev/sdX?* 2>/dev/null || true      # unmount its partitions (bootfs, rootfs)
   sudo dd if=/dev/sdX of=aprs-base.img bs=4M status=progress conv=fsync
   sha256sum aprs-base.img > aprs-base.img.sha256
   ```
   Replace `sdX` with the card's device name. The image is as large as the card, so a small build card (8–16 GB) keeps it small. It works on any receiver card of the same size or larger.
   - **WSL2:** WSL2 can't see the card reader. Read the card on Windows with a tool that can read cards, such as Win32 Disk Imager (**Read**).
4. Record the bundle's SHA-256 (`sha256sum edge-image-bundle.tar`) with the image. `iotctl patch detect <thing>` later reports which baseline each device runs.

#### Optional: reproducible build with pi-gen

> **Not usable with host baseline v4.** pi-gen builds Raspberry Pi OS, and the baseline now requires Ubuntu 24.04, so `host-prep.sh apply` stops with an error inside the pi-gen chroot. A workstation image builder for Ubuntu (Pi and NUC) replaces it; until then use the build Pi.

```bash
PIGEN_REF=<pi-gen tag or commit> workstation/image/build-pi-gen.sh --bundle edge-image-bundle.tar   # needs git + Docker
```

- **Version:** the pi-gen ref is required and has no default. For 64-bit images, use a release from pi-gen's arm64 line.
- **Accounts:** `iot-admin` is the image's only user. It has no password (`FIRST_USER_PASS` unset, `PUBKEY_ONLY_SSH=1`), and its only key is the management station's.
- **Records:** the build writes `build/image/<image>.manifest` and `/etc/iot-fleet/image-release` with the pi-gen commit, the `host-prep.sh` SHA-256 and the bundle checksum.
- **Reproducibility:** packages come from the live archives at build time. Point `APT_PROXY` at a snapshot mirror for bit-for-bit reproducibility.

An rpi-image-gen build works the same way: run `host-prep.sh apply --image …` from the bundle in the chroot, then remove the host keys and empty the machine-id, as `workstation/image/pi-gen/stage-aprs/00-host-prep/00-run.sh` does. A ready-made layer is not included.

#### What the image contains

- A single account, `iot-admin`, which accepts only the management station's SSH key, and only from localhost (through a secure tunnel).
- A firewall that drops all inbound traffic and allows outbound traffic only to the management station.
- Greengrass nucleus lite, from the pinned `.deb`.
- Two trust anchors: the station CA (for enrollment) and Amazon Root CA 1 (for AWS).
- No per-device identity and no token.

#### When to build a new image

- The Pi baseline (`edge/host-prep.sh`) or the pinned Greengrass version changes. Enrolled Pis get baseline changes through `iotctl patch` instead; see [DEVICE-MANAGEMENT.md](DEVICE-MANAGEMENT.md#patch-the-os-and-baseline).
- The management station's SSH key, CA or address changes. Re-run `mgt-station/install.sh` on the station so it republishes `/etc/iot-fleet/public/`, then create a new bundle. See [DEVICE-MANAGEMENT.md](DEVICE-MANAGEMENT.md#management-station-key-or-ca-change).

---

## Prepare and enroll each Pi

Each Pi needs a **one-time enrollment token** on its SD card. The token is a password for a single enrollment: the management station creates it and keeps only a hash of it, and the Pi presents it on first boot to ask to join the fleet. The token is created on the management station, but you write it onto the card on the workstation, where the card reader is. You copy it from one terminal to the other. Two scripts on the workstation check the token and the card for you, because a Pi with a bad token fails without any message: it has no screen.

### 3. Flash the card (workstation)

Write the image from step 2 (`aprs-base.img`, or the pi-gen image in `build/image/pi-gen/deploy/`) onto each card with Raspberry Pi Imager: **Choose OS → Use custom**. Don't apply Imager's OS customisation settings to receiver cards; the image already has its only account. Leave the card in the reader. Ubuntu mounts its boot partition at `/media/$USER/bootfs`.

### 4. Create tokens (management station)

Each token is printed once and never again. The note is how you will recognise the Pi when it asks to enroll, so say where the card goes (letters, digits, spaces and `._:/-` only).

```bash
iotctl token create --note "rack 2 card 7"                                     # one card
for n in 1 2 3; do iotctl token create --note "batch 2026-12-04 card $n"; done  # several cards: label the cards 1, 2, 3
```

- Tokens are single-use and expire after 14 days by default (`--expires-days N`, 1–90).
- The management station keeps only hashes. Housekeeping commands (`token list`, `token revoke`, `token purge`) are in [DEVICE-MANAGEMENT.md](DEVICE-MANAGEMENT.md#enrollment-tokens).

### 5. Write the tokens onto the cards (workstation)

Copy the printed line or lines, then:

```bash
workstation/write-token.sh          # one card: paste the token when asked
workstation/write-tokens.sh         # several cards: paste all the lines, press Enter on an empty line,
                                    # then insert each numbered card in turn when asked
```

- **What the scripts check:** the target is a Pi boot partition; the token is complete (the same format check the Pi makes); the card doesn't already hold a token, which catches a card you forgot to swap. They read the file back after writing it.
- **What they print:** only the token id (the part before the `.`), never the secret. Match the ids against `iotctl token list` on the management station. The pasted token isn't shown on screen.
- **Another mount point:** pass it as an argument, for example `workstation/write-token.sh /mnt/e`. On WSL2, mount the card's Windows drive letter first: `sudo mount -t drvfs E: /mnt/e`.
- **Replacing a token on a card:** `workstation/write-token.sh --force`, then revoke the old token on the management station with `iotctl token revoke <id>` (the script prints the id).
- **Tokens not written** (skipped, or the batch ended early) stay valid until they expire. The batch script lists them; revoke any you won't use.
- **Eject each card** before you remove it (eject icon in the Files app). The scripts flush the file to the card, but ejecting is still the safe way to remove it.

### 6. Boot and approve (Pi, then management station)

Put each card in its Pi, connect the RTL-SDR dongle and antenna, and power it on. The Pi moves the token off the boot partition, generates its keys and asks to be enrolled. Then, on the management station:

```bash
iotctl enroll queue                            # thing, token, SSH host key fingerprint, OS, last seen
iotctl enroll show edge-rpi-1a2b3c4d
iotctl enroll approve edge-rpi-1a2b3c4d --base Base-Canary --service APRS-Canary
                                               # ◀ APPROVAL POINT: type edge-rpi-1a2b3c4d:Base-Canary,APRS-Canary
```

- **The thing name** (`edge-rpi-…`) comes from the Pi's serial number.
- **Before approving,** check that the token id and note match the card you prepared. `enroll show` displays who created the token and its note.
- **Approving:**
  - checks the OS, architecture and platform the device reported (`enroll show`) against the supported targets: an `edge-rpi-…` must report `aarch64`, an `edge-nuc-…` `x86_64`
  - issues the certificate from the Pi's CSR, binds it exclusively to the thing, records its `platform` and `arch` as thing attributes, adds the thing to its rings, and pins the Pi's SSH host key
  - releases the certificate to the Pi
- **Which rings:**
  - `--base` is required: exactly one of `Base-Canary` or `Base-Prod`. The Base ring carries the secure tunnel, the only management path to the device.
  - `--service <ring>` (repeatable) adds the services the device runs, at most one ring per service. With no `--service` the device runs only the Base components; add services later with `iotctl rings add` ([DEVICE-MANAGEMENT.md](DEVICE-MANAGEMENT.md#change-a-devices-rings)).
  - Enroll new devices into canary rings unless you have a reason not to. Any production ring (`Base-Prod`, `APRS-Prod`, …) also requires `--approve-production`.
- **Refusals:** a request whose thing name is already in use, already in another group, or claimed by two tokens is refused or held as a conflict. `iotctl enroll reject <thing|token> --reason …` closes a request and revokes its token.
- **Retries:** an interrupted approval is safe to re-run; it never creates a second active certificate.

### 7. Verify the enrollment (management station)

```bash
iotctl enroll verify edge-rpi-1a2b3c4d          # after the Pi picked up its certificate (≤ ~10 min)
iotctl status edge-rpi-1a2b3c4d                 # deployments and installed components
```

The Pi destroys its token once enrolled. It then runs whatever releases are deployed to its rings. If a ring has no deployment yet, the Pi waits; publish and deploy one with [APP-MANAGEMENT.md](APP-MANAGEMENT.md#your-first-release).

## Network at first boot

After enrollment, a Pi talks only to the management station. The one exception is the very first boot of an image that names the management station by DNS name instead of IP address in `STATION_HOST`: DNS to the DHCP-provided resolvers is allowed just long enough to learn the management station's address, then closed. To avoid even that, use an IP address in `STATION_HOST`.

## Troubleshooting

| Symptom | Check |
|---|---|
| `bundle` says `host-prep.sh` differs from the management station's | The workstation checkout and the station run different commits. `git log -1` on both; check out the station's commit, or update the station first ([DEVICE-MANAGEMENT.md](DEVICE-MANAGEMENT.md#update-the-management-stations-code)) |
| `bundle` says a station file is missing | The station was installed before it published `/etc/iot-fleet/public/`. Re-run `sudo mgt-station/install.sh --env station.env` on it |
| A token script says the card is not a Raspberry Pi boot partition | The card isn't mounted, or you passed the wrong path. Ubuntu mounts it at `/media/$USER/bootfs`; on WSL2, mount the drive letter first |
| Pi never appears in `iotctl enroll queue` | Is the token on the boot partition (`iot-enroll.token`) and not expired (`iotctl token list`)? Can the Pi reach the management station on 8884? Check `journalctl -u iot-enrolld` and the mosquitto log on the management station |
| Request shows `conflict` | Two tokens claimed one thing, or a device changed its CSR. Reject the wrong one with `iotctl enroll reject <token> --reason …` |
| Approved, but `verify` says `NOT_REGISTERED` | The Pi checks back every 30 s, backing off to 10 min. Then check that Greengrass can reach AWS through the management station (nginx stream log `/var/log/nginx/iot-fleet-stream.log`) |
