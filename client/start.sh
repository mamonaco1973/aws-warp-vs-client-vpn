#!/bin/bash
# ==============================================================================
# start.sh - start the client's services (run by warp_client.sh)
#
#   dbus      warp-svc talks to warp-cli over the system bus
#   warp-svc  the WARP daemon; reads /var/lib/cloudflare-warp/mdm.xml
# ==============================================================================

set -euo pipefail

mkdir -p /run/dbus
pgrep -x dbus-daemon >/dev/null || dbus-daemon --system --fork
pgrep -x warp-svc >/dev/null \
  || nohup warp-svc > /var/log/warp-svc.log 2>&1 &
sleep 3
echo "NOTE: dbus and warp-svc are running."
