# Device setup

This document walks you through turning a Raspberry Pi into an enrolled fleet receiver: building the SD-card image, preparing each card, and approving the Pi when it first boots. You need a finished [first-time setup](FIRST-TIME-SETUP.md).

You build the image once per management station, and again when the Pi baseline or Greengrass changes. You repeat the per-card steps for every new Pi.

## What you need

- **For each receiver:** a Raspberry Pi that runs 64-bit Raspberry Pi OS (Bookworm), an SD card, an RTL-SDR dongle and a 2 m antenna. No keyboard, screen or SSH access is needed.
- **For the default image build:** one extra Pi and SD card to use as the *build Pi*.
- **On the workstation:** Raspberry Pi Imager and an SD-card reader. For the optional pi-gen build, Docker. See [Install the software](FIRST-TIME-SETUP.md#install-the-software).
- **On the management station:** an account in the `iot-management` group.

## Steps at a glance

| Step | Where | What | How often |
|---|---|---|---|
| 1 | management station | pin the Greengrass version and create the image bundle | once per image |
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

### 1. Pin Greengrass and create the image bundle (management station)

```bash
iotctl image pin-greengrass 2.2.0 <deb-url> <sha256-from-the-release-page>
iotctl image bundle > aprs-image-bundle.tar
```

- **`pin-greengrass`** records which Greengrass nucleus lite `.deb` package goes into the image, and its SHA-256 checksum, so every image gets exactly that version.
- **The bundle** holds `host-prep.sh` (the Pi baseline), `station.conf`, the station CA certificate, the management station's public SSH key and the pinned `.deb`. It contains **no secrets**.

### 2. Build the image (workstation)

Copy the bundle to the workstation:

```bash
scp <you>@<management-station>:aprs-image-bundle.tar .
```

Then build the image one of two ways. Both apply the same bundle, so Pis from either path end up with the same baseline.

#### Default: apply the bundle on a build Pi

1. Flash Raspberry Pi OS Lite 64-bit (Bookworm) onto the build Pi's card with Raspberry Pi Imager. Boot the build Pi with network access and copy `aprs-image-bundle.tar` to it.
2. On the build Pi:
   ```bash
   tar -xf aprs-image-bundle.tar && cd bundle && sha256sum -c SHA256SUMS
   sudo bash host-prep.sh apply --station-conf station.conf --station-ca station-ca.pem \
     --station-key station-key.pub --greengrass greengrass
   ```
   This creates `iot-manager` and locks every other login account, including the one Raspberry Pi Imager created. It also installs the firewall and Greengrass nucleus lite, and enables first-boot enrollment.
3. Remove per-device identity, then shut down and capture the card as your image:
   ```bash
   sudo rm -f /etc/ssh/ssh_host_* && sudo truncate -s0 /etc/machine-id
   ```
4. Record the bundle's SHA-256. `iotctl patch detect <thing>` later reports which baseline each device runs.

#### Optional: reproducible build with pi-gen

```bash
PIGEN_REF=<pi-gen tag or commit> image/build-pi-gen.sh --bundle aprs-image-bundle.tar   # needs git + Docker
```

- **Version:** the pi-gen ref is required and has no default. For 64-bit images, use a release from pi-gen's arm64 line.
- **Accounts:** `iot-manager` is the image's only user. It has no password (`FIRST_USER_PASS` unset, `PUBKEY_ONLY_SSH=1`), and its only key is the management station's.
- **Records:** the build writes `build/image/<image>.manifest` and `/etc/iot-fleet/image-release` with the pi-gen commit, the `host-prep.sh` SHA-256 and the bundle checksum.
- **Reproducibility:** packages come from the live archives at build time. Point `APT_PROXY` at a snapshot mirror for bit-for-bit reproducibility.

An rpi-image-gen build works the same way: run `host-prep.sh apply --image …` from the bundle in the chroot, then remove the host keys and empty the machine-id, as `image/pi-gen/stage-aprs/00-host-prep/00-run.sh` does. A ready-made layer is not included.

#### What the image contains

- A single account, `iot-manager`, which accepts only the management station's SSH key, and only from localhost (through a secure tunnel).
- A firewall that drops all inbound traffic and allows outbound traffic only to the management station.
- Greengrass nucleus lite, from the pinned `.deb`.
- Two trust anchors: the station CA (for enrollment) and Amazon Root CA 1 (for AWS).
- No per-device identity and no token.

#### When to build a new image

- The Pi baseline (`device/host-prep.sh`) or the pinned Greengrass version changes. Enrolled Pis get baseline changes through `iotctl patch` instead; see [DEVICE-MANAGEMENT.md](DEVICE-MANAGEMENT.md#patch-the-os-and-baseline).
- The management station's SSH key, CA or address changes. See [DEVICE-MANAGEMENT.md](DEVICE-MANAGEMENT.md#management-station-key-or-ca-change).

---

## Prepare and enroll each Pi

Each Pi needs a **one-time enrollment token** on its SD card. The token is a password for a single enrollment: the management station creates it and keeps only a hash of it, and the Pi presents it on first boot to ask to join the fleet. The token is created on the management station, but you write it onto the card on the workstation, where the card reader is. You copy it from one terminal to the other. Two scripts on the workstation check the token and the card for you, because a Pi with a bad token fails without any message: it has no screen.

### 3. Flash the card (workstation)

Write the image from step 2 onto each card with Raspberry Pi Imager. Leave the card in the reader. Ubuntu mounts its boot partition at `/media/$USER/bootfs`.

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
iotctl enroll show aprs-pi-1a2b3c4d
iotctl enroll approve aprs-pi-1a2b3c4d APRS-Ring0     # ◀ APPROVAL POINT: type aprs-pi-1a2b3c4d:APRS-Ring0
```

- **The thing name** (`aprs-pi-…`) comes from the Pi's serial number.
- **Before approving,** check that the token id and note match the card you prepared. `enroll show` displays who created the token and its note.
- **Approving:**
  - issues the certificate from the Pi's CSR, binds it exclusively to the thing, adds the thing to the ring, and pins the Pi's SSH host key
  - releases the certificate to the Pi
- **Which ring:** enroll new Pis into `APRS-Ring0` (canary) unless you have a reason not to. Enrolling directly into `APRS-Ring1` (production) also requires `--approve-production`.
- **Refusals:** a request whose thing name is already in use, already in another group, or claimed by two tokens is refused or held as a conflict. `iotctl enroll reject <thing|token> --reason …` closes a request and revokes its token.
- **Retries:** an interrupted approval is safe to re-run; it never creates a second active certificate.

### 7. Verify the enrollment (management station)

```bash
iotctl enroll verify aprs-pi-1a2b3c4d          # after the Pi picked up its certificate (≤ ~10 min)
iotctl status aprs-pi-1a2b3c4d                 # deployments and installed components
```

The Pi destroys its token once enrolled. It then runs whatever release is deployed to its ring. If its ring has no deployment yet, the Pi waits; publish and deploy one with [APP-MANAGEMENT.md](APP-MANAGEMENT.md#your-first-release).

## Network at first boot

After enrollment, a Pi talks only to the management station. The one exception is the very first boot of an image that names the management station by DNS name instead of IP address in `STATION_HOST`: DNS to the DHCP-provided resolvers is allowed just long enough to learn the management station's address, then closed. To avoid even that, use an IP address in `STATION_HOST`.

## Troubleshooting

| Symptom | Check |
|---|---|
| A token script says the card is not a Raspberry Pi boot partition | The card isn't mounted, or you passed the wrong path. Ubuntu mounts it at `/media/$USER/bootfs`; on WSL2, mount the drive letter first |
| Pi never appears in `iotctl enroll queue` | Is the token on the boot partition (`iot-enroll.token`) and not expired (`iotctl token list`)? Can the Pi reach the management station on 8884? Check `journalctl -u iot-enrolld` and the mosquitto log on the management station |
| Request shows `conflict` | Two tokens claimed one thing, or a device changed its CSR. Reject the wrong one with `iotctl enroll reject <token> --reason …` |
| Approved, but `verify` says `NOT_REGISTERED` | The Pi checks back every 30 s, backing off to 10 min. Then check that Greengrass can reach AWS through the management station (nginx stream log `/var/log/nginx/iot-fleet-stream.log`) |
