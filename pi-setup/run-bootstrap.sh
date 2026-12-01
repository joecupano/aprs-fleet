#!/bin/bash 
# PI
sudo mv /tmp/aprs-bootstrap /opt/aprs-bootstrap
sudo chmod -R go-rwx /opt/aprs-bootstrap
sudo bash /opt/aprs-bootstrap/bootstrap.sh APRS-Ring0

#
sudo systemctl status greengrass --no-pager       # "active (running)"
sudo tail -n 50 /greengrass/v2/logs/greengrass.log
