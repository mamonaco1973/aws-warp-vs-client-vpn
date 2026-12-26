#!/bin/bash
# ==============================================================================
# apply.sh - build the Client VPN vs WARP lab, end to end
#
#   1  check_env.sh, and the Playwright venv signin.py needs
#   2  the account's Gateway proxy for TCP and UDP, which WARP-to-tunnel
#      traffic needs: turned on only if off, after saving the settings
#      (warp_settings.sh)
#   3  01-lab: the VPC and its three servers, lab.internal, the Entra
#      users, groups and apps, the Client VPN endpoint, the tunnel and
#      its connector, WARP enrollment, the lab device profile and the
#      Gateway network policies
#   4  waits for the servers, the tunnel and the endpoint
#   5  the Client VPN profile (.ovpn) a laptop imports
#   6  two WARP client containers, enrolled as engineer and contractor
#
# Then validate.sh. Needs AWS credentials, the ARM_* variables,
# CLOUDFLARE_API_TOKEN and Docker (check_env.sh). Idempotent: a rerun
# changes nothing.
# ==============================================================================

set -euo pipefail

cd "$(dirname "$0")"

export AWS_DEFAULT_REGION="us-east-1"
# AWS_REGION, if set in the caller's shell, overrides AWS_DEFAULT_REGION.
export AWS_REGION="us-east-1"

source ./lab.env

./check_env.sh

# ------------------------------------------------------------------------------
# Playwright
# ------------------------------------------------------------------------------
# Entra's sign-in page needs a real browser. Playwright and its Chromium
# go in .venv (git-ignored), once; a rerun reuses them.
# ------------------------------------------------------------------------------

if ! .venv/bin/python -c "import playwright" 2>/dev/null; then
  echo "NOTE: Installing Playwright and headless Chromium in .venv."
  python3 -m venv .venv
  .venv/bin/pip install -q playwright
  .venv/bin/playwright install chromium
fi

# ==============================================================================
# PHASE 1: THE ACCOUNT'S GATEWAY PROXY
# ==============================================================================

./warp_settings.sh enable

# ==============================================================================
# PHASE 2: THE LAB
# ==============================================================================

echo "NOTE: Building the VPC, the servers, Entra, Client VPN and WARP."
terraform -chdir=01-lab init -input=false
terraform -chdir=01-lab apply -auto-approve -input=false

outputs=$(terraform -chdir=01-lab output -json)
out() { jq -r "$1" <<<"${outputs}"; }

# ==============================================================================
# PHASE 3: WAIT FOR THE SERVERS, THE TUNNEL AND THE ENDPOINT
# ==============================================================================
#
# Each server's first boot ends by writing "user-data complete" to its
# log; SSM Run Command reads it. Windows registers with SSM about four
# minutes after launch. Polls for up to 15 minutes in all.
# ==============================================================================

source ./ssm.sh

declare -A boot_log=(
  [linux]="grep -q 'user-data complete' /var/log/cvw-linux.log"
  [app]="grep -q 'user-data complete' /var/log/cvw-app.log"
  [connector]="grep -q 'Bootstrap complete' /var/log/cvw-connector.log"
)

for server in linux app connector windows; do
  echo "NOTE: Waiting for ${server} to finish its first boot."
  id=$(out ".instances.value.${server}")
  ready=no
  for _ in $(seq 1 90); do
    if ssm_online "${id}"; then
      if [[ "${server}" == windows ]]; then
        if ssm_run "${id}" AWS-RunPowerShellScript \
            "if (Select-String -Quiet -Path C:\\ProgramData\\cvw-userdata.log -Pattern 'user-data complete') { exit 0 } else { exit 1 }" \
            >/dev/null 2>&1; then
          ready=yes
          break
        fi
      elif ssm_run "${id}" AWS-RunShellScript "${boot_log[${server}]}" \
          >/dev/null 2>&1; then
        ready=yes
        break
      fi
    fi
    sleep 10
  done
  if [[ "${ready}" != yes ]]; then
    echo "ERROR: ${server} did not finish its first boot. Check its log"
    echo "       over SSM (/var/log/cvw-*.log, C:\\ProgramData\\cvw-userdata.log)."
    exit 1
  fi
done
echo "NOTE: All four servers are ready."

echo "NOTE: Waiting for the cloudflared connector to bring the tunnel up."
status=unknown
for _ in $(seq 1 60); do
  status=$(curl -sS --max-time 20 \
    -H "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}" \
    "https://api.cloudflare.com/client/v4/accounts/$(out .account_id.value)/cfd_tunnel/$(out .tunnel_id.value)" \
    | jq -r '.result.status // "unknown"')
  [[ "${status}" == "healthy" ]] && break
  sleep 10
done
if [[ "${status}" != "healthy" ]]; then
  echo "ERROR: The tunnel is ${status}. Check the connector over SSM:"
  echo "       /var/log/cvw-connector.log, docker ps"
  exit 1
fi
echo "NOTE: Tunnel is healthy."

endpoint=$(out .clientvpn_endpoint_id.value)
echo "NOTE: Waiting for Client VPN endpoint ${endpoint} to be available."
state=unknown
for _ in $(seq 1 60); do
  state=$(aws ec2 describe-client-vpn-endpoints \
    --client-vpn-endpoint-ids "${endpoint}" \
    --query "ClientVpnEndpoints[0].Status.Code" --output text)
  [[ "${state}" == "available" ]] && break
  sleep 10
done
if [[ "${state}" != "available" ]]; then
  echo "ERROR: Client VPN endpoint is ${state}, not available."
  exit 1
fi
echo "NOTE: Client VPN endpoint is available."

# ==============================================================================
# PHASE 4: THE CLIENT VPN PROFILE
# ==============================================================================
#
# Exactly what the console's "Download client configuration" gives: the
# endpoint's address, the lab CA (public) and auth-federate, which tells
# the AWS VPN Client to sign in with a browser. No key, no password.
# ==============================================================================

ovpn=aws-warp-vs-client-vpn.ovpn
aws ec2 export-client-vpn-client-configuration \
  --client-vpn-endpoint-id "${endpoint}" \
  --query ClientConfiguration --output text > "${ovpn}"
if ! grep -q '^auth-federate' "${ovpn}"; then
  echo "ERROR: The exported profile has no auth-federate line."
  exit 1
fi
echo "NOTE: Client VPN profile written to ./${ovpn}."
if [[ -n "${OVPN_COPY}" && -d "${OVPN_COPY}" ]]; then
  cp "${ovpn}" "${OVPN_COPY}/${ovpn}"
  echo "NOTE: Copied to ${OVPN_COPY}/${ovpn}."
fi

# ==============================================================================
# PHASE 5: THE WARP CLIENTS
# ==============================================================================

./warp_client.sh up engineer
./warp_client.sh up contractor

./validate.sh
