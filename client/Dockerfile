# ==============================================================================
# A throwaway WARP device: Ubuntu 24.04 with the Cloudflare WARP client
#
# warp_client.sh runs one per lab user (cvw-engineer, cvw-contractor).
# Each container has its own network namespace: WARP changes routes and
# DNS inside it only, never on the host. The tools are what validate.sh
# tries the servers with: dig, curl, nc and ssh (with sshpass).
# ==============================================================================

FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates curl gnupg dbus iproute2 dnsutils netcat-openbsd \
      openssh-client sshpass \
 && curl -fsSL https://pkg.cloudflareclient.com/pubkey.gpg \
      | gpg --dearmor -o /usr/share/keyrings/cloudflare-warp.gpg \
 && echo "deb [signed-by=/usr/share/keyrings/cloudflare-warp.gpg] https://pkg.cloudflareclient.com/ noble main" \
      > /etc/apt/sources.list.d/cloudflare-client.list \
 && apt-get update \
 && apt-get install -y --no-install-recommends cloudflare-warp \
 && rm -rf /var/lib/apt/lists/*

COPY start.sh /usr/local/bin/start.sh

# Idle until warp_client.sh has written the organization file and runs
# start.sh: warp-svc reads that file when it starts.
CMD ["sleep", "infinity"]
