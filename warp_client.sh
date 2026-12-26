#!/bin/bash
# ==============================================================================
# warp_client.sh - throwaway WARP devices, one per lab user
#
#   ./warp_client.sh up USER        build the image, start cvw-USER, enroll
#                                   it as the Entra user USER (engineer or
#                                   contractor), connect
#   ./warp_client.sh down [USER]    delete the registration, the container
#                                   and, with no USER, the image too
#   ./warp_client.sh status USER
#   ./warp_client.sh exec USER CMD...   run a command inside it
#
# Why containers: each is a device OUTSIDE the VPC with its own network
# namespace. WARP rewrites routes and DNS inside it and nowhere else, so
# this machine's own connectivity is never touched, and "down" leaves
# nothing installed.
#
# Enrollment is what a person does on a laptop: sign in at
# https://<team>.cloudflareaccess.com/warp with Entra (signin.py, headless)
# and hand the resulting link to the WARP client. The link carries a
# one-time registration token: it goes from signin.py to warp-cli through
# a pipe and is never written to disk or printed.
# ==============================================================================

set -euo pipefail

cd "$(dirname "$0")"
source ./lab.env

export AWS_DEFAULT_REGION="us-east-1"
export AWS_REGION="us-east-1"

image=cvw-client:latest
lab=aws-warp-vs-client-vpn
users=(engineer contractor)

name_of() { echo "cvw-$1"; }

check_user() {
  if [[ " ${users[*]} " != *" ${1:-} "* ]]; then
    echo "ERROR: USER must be one of: ${users[*]}" >&2
    exit 2
  fi
}

warp() {
  local user=$1
  shift
  docker exec "$(name_of "${user}")" warp-cli --accept-tos "$@"
}

running() {
  [[ "$(docker inspect -f '{{.State.Running}}' "$(name_of "$1")" \
        2>/dev/null)" == "true" ]]
}

wait_status() {
  local user=$1 want=$2 s=""
  for _ in $(seq 1 40); do
    s=$(warp "${user}" status 2>/dev/null | tr -d '\r' | head -n 1 || true)
    [[ "${s}" == *"${want}"* ]] && return 0
    sleep 3
  done
  echo "ERROR: WARP on $(name_of "${user}") is not ${want}: ${s:-no answer}"
  return 1
}

case "${1:-}" in
  up)
    user=${2:-}
    check_user "${user}"
    name=$(name_of "${user}")

    echo "NOTE: Building the WARP client image (cached after the first run)."
    docker build -q -t "${image}" --label "lab=${lab}" client >/dev/null

    if ! running "${user}"; then
      docker rm -f "${name}" >/dev/null 2>&1 || true
      # NET_ADMIN and /dev/net/tun let WARP make its tunnel inside the
      # container's own network namespace.
      docker run -d --name "${name}" --hostname "${name}" \
        --label "lab=${lab}" \
        --cap-add NET_ADMIN --device /dev/net/tun \
        --sysctl net.ipv4.conf.all.src_valid_mark=1 \
        "${image}" >/dev/null
    fi

    outputs=$(terraform -chdir=01-lab output -json)
    team=$(jq -r .team_name.value <<<"${outputs}")
    team_domain=$(jq -r .team_domain.value <<<"${outputs}")

    # The organization only: the user, not a service token, proves who
    # the device belongs to.
    printf '<dict>\n  <key>organization</key><string>%s</string>\n  <key>onboarding</key><false/>\n</dict>\n' \
      "${team}" | docker exec -i "${name}" sh -c \
        'mkdir -p /var/lib/cloudflare-warp && cat > /var/lib/cloudflare-warp/mdm.xml'
    docker exec "${name}" /usr/local/bin/start.sh >/dev/null

    if warp "${user}" registration show >/dev/null 2>&1; then
      echo "NOTE: ${name} is already enrolled."
    else
      echo "NOTE: Enrolling ${name} as the Entra user ${user}."
      secret=$(aws secretsmanager get-secret-value --secret-id "cvw/${user}" \
        --query SecretString --output text)
      upn=$(jq -r .username <<<"${secret}")
      result=$(SIGNIN_PASSWORD=$(jq -r .password <<<"${secret}") \
        SIGNIN_TOTP_FILE="keys/totp-${user}" \
        .venv/bin/python -I signin.py warp "${upn}" "${team_domain}")
      unset secret
      if [[ "$(jq -r .result <<<"${result}")" != "token" ]]; then
        echo "ERROR: Enrollment sign-in failed:"
        jq -c 'del(.url)' <<<"${result}" | sed 's/^/       /'
        exit 1
      fi
      jq -r .url <<<"${result}" | docker exec -i "${name}" \
        sh -c 'warp-cli --accept-tos registration token "$(cat)"' >/dev/null
      unset result
    fi

    warp "${user}" connect >/dev/null 2>&1 || true
    wait_status "${user}" Connected
    echo "NOTE: ${name} is enrolled as ${user} and connected."
    ;;

  down)
    targets=("${users[@]}")
    [[ -n "${2:-}" ]] && { check_user "$2"; targets=("$2"); }
    for user in "${targets[@]}"; do
      if running "${user}"; then
        warp "${user}" registration delete >/dev/null 2>&1 || true
      fi
      docker rm -f "$(name_of "${user}")" >/dev/null 2>&1 || true
    done
    if [[ -z "${2:-}" ]]; then
      docker rmi -f "${image}" >/dev/null 2>&1 || true
      echo "NOTE: WARP clients removed (registrations, containers, image)."
    else
      echo "NOTE: WARP client $(name_of "$2") removed."
    fi
    ;;

  status)
    check_user "${2:-}"
    warp "$2" status
    ;;

  exec)
    check_user "${2:-}"
    name=$(name_of "$2")
    shift 2
    docker exec -i "${name}" "$@"
    ;;

  *)
    echo "Usage: $0 up USER | down [USER] | status USER | exec USER CMD..." >&2
    exit 2
    ;;
esac
