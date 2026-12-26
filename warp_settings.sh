#!/bin/bash
# ==============================================================================
# warp_settings.sh - the one account-wide WARP switch this lab needs
#
#   ./warp_settings.sh enable    save the account's device settings, then
#                                turn on the Gateway proxy for TCP and
#                                UDP if either is off
#   ./warp_settings.sh restore   put the saved settings back exactly, and
#                                check they match
#
# Why: traffic from a WARP device to a private network behind a tunnel
# only flows when the Gateway proxy handles it: TCP for SSH, RDP and the
# web app, UDP for the lab.internal lookups sent to the VPC resolver
# (Local Domain Fallback). The switches are account
# wide (Settings > Network > Firewall in the dashboard; gateway_proxy_*
# in the API's device settings), so it is not Terraform's to own: apply
# turns it on if needed, destroy puts back whatever was there before.
#
# The saved copy lives in .state/device-settings.json (git-ignored). It is
# written once, before the first change; a rerun of enable keeps it, so
# the "before" is never overwritten by the lab's own setting. If both
# were already on, nothing is changed and nothing is saved.
# ==============================================================================

set -euo pipefail

cd "$(dirname "$0")"
source ./lab.env

saved=.state/device-settings.json

cf() {
  local method=$1 body=${2:-}
  local account_id
  account_id=$(curl -sS --max-time 20 \
    -H "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}" \
    "https://api.cloudflare.com/client/v4/zones?name=${CF_ZONE}" \
    | jq -r '.result[0].account.id')
  curl -sS --max-time 30 -X "${method}" \
    -H "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}" \
    -H "Content-Type: application/json" \
    ${body:+--data "${body}"} \
    "https://api.cloudflare.com/client/v4/accounts/${account_id}/devices/settings"
}

ok() {
  if [[ "$(jq -r .success <<<"$1")" != "true" ]]; then
    echo "ERROR: Cloudflare refused the device settings call:"
    jq -r '.errors[]? | "       \(.code) \(.message)"' <<<"$1"
    exit 1
  fi
}

case "${1:-}" in
  enable)
    current=$(cf GET)
    ok "${current}"
    if [[ "$(jq -r '.result | (.gateway_proxy_enabled == true
              and .gateway_udp_proxy_enabled == true)' <<<"${current}")" == "true" ]]; then
      echo "NOTE: Gateway proxy for TCP and UDP is already on; nothing to change."
      exit 0
    fi
    if [[ ! -f "${saved}" ]]; then
      install -d -m 700 .state
      jq '.result' <<<"${current}" > "${saved}"
      echo "NOTE: Saved the account's device settings to ${saved}."
    fi
    ok "$(cf PATCH '{"gateway_proxy_enabled": true, "gateway_udp_proxy_enabled": true}')"
    echo "NOTE: Gateway proxy for TCP and UDP is on (account-wide)."
    ;;

  restore)
    if [[ ! -f "${saved}" ]]; then
      echo "NOTE: The lab changed no account settings; nothing to restore."
      exit 0
    fi
    ok "$(cf PUT "$(jq -c 'del(.managed)' "${saved}")")"
    now=$(cf GET)
    ok "${now}"
    if [[ "$(jq -S '.result' <<<"${now}")" != "$(jq -S . "${saved}")" ]]; then
      echo "ERROR: Device settings differ from the saved copy:"
      diff <(jq -S . "${saved}") <(jq -S '.result' <<<"${now}") \
        | sed 's/^/       /' || true
      exit 1
    fi
    rm -f "${saved}"
    echo "NOTE: Device settings restored to what they were before the lab."
    ;;

  *)
    echo "Usage: $0 enable|restore" >&2
    exit 2
    ;;
esac
