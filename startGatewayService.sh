#!/bin/bash

set -e

APP_DIR="/opt/edge-gateway"

iptables-legacy -I SECURITY_LOCAL_ACCESS 3 -p tcp -s 192.168.3.0/24 --dport 8088 -j ACCEPT

python3 -u ${APP_DIR}/gateway.py >${APP_DIR}/gateway.log 2>&1 &

python3 -u ${APP_DIR}/ui/app.py >${APP_DIR}/ui.log 2>&1 &
