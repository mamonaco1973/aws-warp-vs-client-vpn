#!/bin/bash
# ==============================================================================
# app.sh.tpl - first boot of app.lab.internal
#
# NGINX with one page that says who asked and which way they came in.
# Neither VPN shows NGINX the laptop's own address: Client VPN source-NATs
# clients to its network card in the servers subnet, and WARP traffic
# leaves the tunnel at the connector (${connector_ip}). So the page can
# name the path from the source address alone.
# Log: /var/log/cvw-app.log
# ==============================================================================

set -euo pipefail

exec > >(tee -a /var/log/cvw-app.log) 2>&1

export DEBIAN_FRONTEND=noninteractive

for attempt in $(seq 1 30); do
  apt-get update -y && apt-get install -y nginx && break
  echo "NOTE: apt not ready yet (attempt $${attempt}), retrying."
  sleep 10
done

cat > /etc/nginx/sites-available/default <<'NGINX'
# Which way in, from the source address (see the header of app.sh.tpl).
map $remote_addr $way_in {
  ${connector_ip}  "Cloudflare WARP (via the cloudflared connector)";
  default          "AWS Client VPN (via the endpoint's network card)";
}

server {
  listen 80 default_server;
  server_name _;

  location = /health {
    default_type text/plain;
    return 200 "ok\n";
  }

  location / {
    default_type text/html;
    add_header Cache-Control no-store;
    return 200 '<!DOCTYPE html>
<html><head><meta charset="utf-8"><title>app.lab.internal</title>
<style>
body{font-family:system-ui,sans-serif;background:#0d1117;color:#e6edf3;
display:flex;align-items:center;justify-content:center;height:100vh;margin:0}
.card{background:#161b22;border:1px solid #30363d;border-radius:12px;
padding:40px 56px;min-width:520px}
h1{margin:0 0 8px;color:#58a6ff}p{color:#8b949e;margin:0 0 24px}
td{padding:6px 16px 6px 0}td:first-child{color:#8b949e}
</style></head><body><div class="card">
<h1>app.lab.internal</h1>
<p>A private web app: no public IP, no public DNS name.</p>
<table>
<tr><td>Way in</td><td id="way">$way_in</td></tr>
<tr><td>Seen from</td><td id="from">$remote_addr</td></tr>
<tr><td>Served by</td><td id="server">$server_addr</td></tr>
</table></div></body></html>
';
  }
}
NGINX

nginx -t
systemctl enable nginx
systemctl restart nginx
echo "user-data complete"
