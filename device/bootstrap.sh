#!/usr/bin/env bash
# Usage: sudo bash bootstrap.sh [APRS-Ring0|APRS-Ring1]
set -euo pipefail
B="$(cd "$(dirname "$0")" && pwd)"            # folder this script lives in
GROUP="${1:-APRS-Ring1}"
source "$B/fleet.env"                         # AWS_REGION, IOT_DATA_EP, IOT_CRED_EP, TES_ALIAS, FP_TEMPLATE
[ -n "${IOT_DATA_EP:-}" ] && [ -n "${IOT_CRED_EP:-}" ] || { echo "fleet.env has no endpoints: run 9_show_iot-endpoints.sh on the workstation"; exit 1; }

# Stable, unique identity from the Pi SoC serial
SERIAL=$(tr -d '\0' < /sys/firmware/devicetree/base/serial-number)
THING="aprs-pi-${SERIAL: -8}"
hostnamectl set-hostname "$THING"
echo "Device name: $THING   Group: $GROUP"

# UTC everywhere: Direwolf daily file rollover and S3 date folders line up
timedatectl set-timezone UTC
# The Pi has no battery clock; TLS fails until the time is synced from the network
systemctl enable --now systemd-time-wait-sync.service || true
timedatectl status | grep -q "synchronized: yes" || { echo "Waiting for NTP..."; sleep 20; }

export DEBIAN_FRONTEND=noninteractive
apt-get update && apt-get -y full-upgrade
apt-get install -y default-jre-headless unzip curl

# Greengrass installer + fleet provisioning plugin
mkdir -p /opt/GreengrassInstaller
curl -fsSL https://d2s8p88vqu9w66.cloudfront.net/releases/greengrass-nucleus-latest.zip -o /tmp/gg.zip
unzip -q -o /tmp/gg.zip -d /opt/GreengrassInstaller
curl -fsSL https://d2s8p88vqu9w66.cloudfront.net/releases/aws-greengrass-FleetProvisioningByClaim/fleetprovisioningbyclaim-latest.jar \
  -o /opt/GreengrassInstaller/aws.greengrass.FleetProvisioningByClaim.jar

# Read the nucleus version from the installer we just downloaded (prints e.g. "AWS Greengrass v2.15.0")
NUCLEUS_VERSION=$(java -jar /opt/GreengrassInstaller/lib/Greengrass.jar --version | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)
echo "Greengrass nucleus version: $NUCLEUS_VERSION"

# Claim material
install -d -m 0700 /greengrass/v2/claim-certs
install -m 0600 "$B/claim-certs/claim.pem.crt" "$B/claim-certs/claim.private.pem.key" /greengrass/v2/claim-certs/
install -m 0644 "$B/claim-certs/AmazonRootCA1.pem" /greengrass/v2/AmazonRootCA1.pem

sed -e "s|NUCLEUS_VERSION|$NUCLEUS_VERSION|" -e "s|AWS_REGION|$AWS_REGION|" \
    -e "s|IOT_DATA_EP|$IOT_DATA_EP|" -e "s|IOT_CRED_EP|$IOT_CRED_EP|" \
    -e "s|TES_ALIAS|$TES_ALIAS|" -e "s|FP_TEMPLATE|$FP_TEMPLATE|" \
    -e "s|THING_NAME|$THING|" -e "s|THING_GROUP|$GROUP|" \
    "$B/config.yaml.tmpl" > /opt/GreengrassInstaller/config.yaml

java -Droot="/greengrass/v2" -Dlog.store=FILE \
  -jar /opt/GreengrassInstaller/lib/Greengrass.jar \
  --trusted-plugin /opt/GreengrassInstaller/aws.greengrass.FleetProvisioningByClaim.jar \
  --init-config /opt/GreengrassInstaller/config.yaml \
  --component-default-user ggc_user:ggc_group \
  --setup-system-service true

# Remove claim material once the device has its own certificate
for i in $(seq 1 12); do
  [ -f /greengrass/v2/thingCert.crt ] && break
  sleep 10
done
if [ -f /greengrass/v2/thingCert.crt ]; then
  shred -u /greengrass/v2/claim-certs/* "$B"/claim-certs/claim.* || true
  echo "SUCCESS: $THING enrolled into $GROUP"
else
  echo "Enrollment not confirmed yet. Check: sudo tail -n 100 /greengrass/v2/logs/greengrass.log"
fi
