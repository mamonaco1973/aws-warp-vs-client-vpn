#!/bin/bash
# ==============================================================================
# linux.sh.tpl - first boot of linux.lab.internal
#
# A local user "labadmin" whose password comes from Secrets Manager, and
# SSH password logins turned on for it: a person connects over either VPN
# with nothing to copy to the laptop but the password. The VPC's security
# group admits SSH from inside the VPC only.
# Log: /var/log/cvw-linux.log
# ==============================================================================

set -euo pipefail

exec > >(tee -a /var/log/cvw-linux.log) 2>&1

export DEBIAN_FRONTEND=noninteractive
export PATH="$PATH:/snap/bin"

# The AWS CLI is a snap. During first boot snapd can fail to reach the
# Snap Store for a short while, so it is retried.
for attempt in $(seq 1 30); do
  snap install aws-cli --classic && break
  echo "NOTE: Snap Store not reachable yet (attempt $${attempt}), retrying."
  sleep 10
done

secret=""
for attempt in $(seq 1 30); do
  if secret=$(aws secretsmanager get-secret-value --region us-east-1 \
      --secret-id "${user_secret}" --query SecretString --output text); then
    break
  fi
  echo "NOTE: Password not readable yet (attempt $${attempt}), retrying."
  sleep 10
done
[[ -n "$${secret}" ]] || { echo "ERROR: no password"; exit 1; }

user=$(python3 -c 'import json,sys; print(json.load(sys.stdin)["username"])' <<<"$${secret}")
id "$${user}" >/dev/null 2>&1 || useradd -m -s /bin/bash -G sudo "$${user}"
python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["username"]+":"+d["password"])' \
  <<<"$${secret}" | chpasswd
unset secret

# Ubuntu's cloud image turns password logins off in a drop-in; sshd takes
# the first value it reads, and 01- sorts before it.
cat > /etc/ssh/sshd_config.d/01-cvw.conf <<'SSHD'
PasswordAuthentication yes
KbdInteractiveAuthentication no
SSHD
systemctl restart ssh

echo "user-data complete"
