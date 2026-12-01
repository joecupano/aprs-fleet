#!/bin/bash 

# PI
rtl_test -t                                                  # dongle found? (stop Greengrass first if "usb_claim_interface error")
sudo tail -f /greengrass/v2/logs/com.ne2z.aprs.Receiver.log  # decoded packets appear here
sudo tail -f /greengrass/v2/logs/com.ne2z.aprs.Uploader.log  # "uploaded ..." lines
head -3 /var/lib/aprs/logs/$(date -u +%F).log
