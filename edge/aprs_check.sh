#!/bin/bash
# Checks to run ON THE DEVICE, in a session opened from the station with:
#   iotctl tunnel ssh <thing>        (you are iot-admin; sudo works without a password)
sudo systemctl status iot-firstboot greengrass-lite.target --no-pager   # enrollment / Greengrass state
sudo journalctl -u iot-firstboot -n 30 --no-pager                      # first-boot enrollment log
sudo journalctl -u 'ggl.*' --since -30min --no-pager | tail -50        # Greengrass nucleus lite + components
sudo nft list table inet iotfw                                         # firewall: station-only egress
RT="$(sudo find /var/lib/greengrass -type d -path '*com.ne2z.aprs.Receiver*/runtime' -print -quit)"  # the Receiver's unpacked runtime
sudo systemctl stop greengrass-lite.target && sudo -u ggc_user env LD_LIBRARY_PATH="$RT/lib" "$RT/bin/rtl_test" -t; sudo systemctl start greengrass-lite.target   # dongle check
head -3 /var/lib/iot-services/aprs/logs/$(date -u +%F).log             # decoded packets today
