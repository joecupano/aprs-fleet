# Project folder layout

See README "Repository layout".

Tracked: AWS bootstrap scripts (1-5, 7, 8, 11), station/ (install.sh, iotctl,
station.env.example), ops/, lib/, device/host-prep.sh, components/,
deployments/ring.template.json, image/ (optional pi-gen build), pi-setup/,
tests/, docs/, releases/<rel>.env manifests.

On the management station: /opt/iot-fleet (code, read-only), /var/lib/iot-fleet
(state and secrets, iot-manager only), /etc/iot-fleet (configuration),
/var/log/iot-fleet/audit.log.

Generated locally and ignored by Git: env.sh, station.env, ssh/, build/, iam/,
iot/, enrollments/, rotations/, patches/, retirements/, releases/*.history,
releases/*.canary-ok.
