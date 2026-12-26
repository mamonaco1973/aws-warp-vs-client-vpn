#!/bin/bash
# ==============================================================================
# destroy.sh - tear down the Client VPN vs WARP lab
#
#   WARP devices   the client containers (registrations, containers, the
#                  image), then every WARP device registered by a lab
#                  user, a laptop included
#   01-lab         everything Terraform made: servers, VPC, NAT, the
#                  private zone, Client VPN, the IAM SAML provider, the
#                  tunnel and its route, Entra users, groups and apps,
#                  the Cloudflare login, enrollment app, device profile
#                  and Gateway policies, the secrets
#   Gateway proxy  the account's device settings, put back exactly as
#                  they were before apply, if apply had to change them
#                  (warp_settings.sh)
#
# Then it looks for anything left, by name and tag rather than from
# state, in AWS, Entra ID, Cloudflare (WARP devices included) and Docker.
# The Cloudflare zone, the Zero Trust organization and the rest of the
# tenant are never touched. Safe to rerun.
# ==============================================================================

set -euo pipefail

cd "$(dirname "$0")"

export AWS_DEFAULT_REGION="us-east-1"
# AWS_REGION, if set in the caller's shell, overrides AWS_DEFAULT_REGION.
export AWS_REGION="us-east-1"

source ./lab.env

./check_env.sh > /dev/null

lab=aws-warp-vs-client-vpn

zones=$(curl -sS --max-time 20 \
  -H "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}" \
  "https://api.cloudflare.com/client/v4/zones?name=${CF_ZONE}")
account_id=$(jq -r '.result[0].account.id' <<<"${zones}")

cf_api() {
  local method=$1 path=$2
  curl -sS --max-time 30 -X "${method}" \
    -H "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}" \
    "https://api.cloudflare.com/client/v4/accounts/${account_id}/${path}"
}

tenant_domain=$(az rest --method GET \
  --url "https://graph.microsoft.com/v1.0/domains" \
  --query "value[?isDefault].id | [0]" -o tsv)

# lab_devices: WARP devices registered by a lab user (the containers and
# any laptop). The older /devices API finds them but cannot delete them;
# the same ID deletes the registration and the physical-device record.
lab_devices() {
  cf_api GET "devices?per_page=100" | jq -r --arg d "@${tenant_domain,,}" '
    .result[]?
    | select((.user.email // "" | ascii_downcase) as $e
             | $e == "engineer" + $d or $e == "contractor" + $d)
    | .id'
}

# ==============================================================================
# PHASE 1: WARP DEVICES
# ==============================================================================
#
# Before Terraform, while the lab users still exist to find them by.
# ==============================================================================

echo "NOTE: Removing the WARP clients and every lab user's WARP device."
./warp_client.sh down
for id in $(lab_devices); do
  cf_api DELETE "devices/registrations/${id}" >/dev/null || true
  cf_api DELETE "devices/physical-devices/${id}" >/dev/null || true
done

# ==============================================================================
# PHASE 2: 01-lab
# ==============================================================================
#
# Cloudflare keeps the connector's connections open for a minute or two
# after the instance is gone and refuses to delete the tunnel until they
# close (error 1022). Everything else is gone by then, so waiting and
# running destroy again finishes the job.
# ==============================================================================

terraform -chdir=01-lab init -input=false > /dev/null
if [[ -n "$(terraform -chdir=01-lab state list 2>/dev/null)" ]]; then
  echo "NOTE: Destroying the lab in AWS, Entra ID and Cloudflare."
  for attempt in 1 2 3 4; do
    if terraform -chdir=01-lab destroy -auto-approve -input=false; then
      break
    fi
    if [[ "${attempt}" -eq 4 ]]; then
      echo "ERROR: terraform destroy failed four times; rerun destroy.sh."
      exit 1
    fi
    echo "NOTE: Retrying in 60s (the tunnel may still show connections)."
    sleep 60
  done
else
  echo "NOTE: 01-lab has nothing deployed."
fi

# The lab users' authenticator secrets and the profile: their users and
# endpoint are gone.
rm -f keys/totp-* aws-warp-vs-client-vpn.ovpn
if [[ -n "${OVPN_COPY}" ]]; then
  rm -f "${OVPN_COPY}/aws-warp-vs-client-vpn.ovpn"
fi

# ==============================================================================
# PHASE 3: THE ACCOUNT'S DEVICE SETTINGS (GATEWAY PROXY)
# ==============================================================================

./warp_settings.sh restore

# ==============================================================================
# VERIFY: NOTHING LEFT BEHIND
# ==============================================================================

echo "NOTE: Checking for anything the lab left behind."

cf_get() { cf_api GET "$1"; }

graph_count() {
  az rest --method GET --url "https://graph.microsoft.com/v1.0/$1" \
    --query "length(value)" -o tsv 2>/dev/null || echo "?"
}

# ec2_exists ARN: true if EC2 still has the resource. Types the lab does
# not make are assumed to exist, so they are reported.
ec2_exists() {
  local id=${1##*/} kind
  kind=${1#*:ec2:*:*:}
  kind=${kind%%/*}
  case "${kind}" in
    subnet)           aws ec2 describe-subnets --subnet-ids "${id}" ;;
    vpc)              aws ec2 describe-vpcs --vpc-ids "${id}" ;;
    security-group)   aws ec2 describe-security-groups --group-ids "${id}" ;;
    security-group-rule) aws ec2 describe-security-group-rules \
                        --security-group-rule-ids "${id}" ;;
    route-table)      aws ec2 describe-route-tables --route-table-ids "${id}" ;;
    internet-gateway) aws ec2 describe-internet-gateways \
                        --internet-gateway-ids "${id}" ;;
    elastic-ip)       aws ec2 describe-addresses --allocation-ids "${id}" ;;
    volume)           aws ec2 describe-volumes --volume-ids "${id}" ;;
    network-interface) aws ec2 describe-network-interfaces \
                        --network-interface-ids "${id}" ;;
    client-vpn-endpoint) [[ "$(aws ec2 describe-client-vpn-endpoints \
                        --client-vpn-endpoint-ids "${id}" \
                        --query 'ClientVpnEndpoints[0].Status.Code' \
                        --output text)" != deleted ]] ;;
    *)                true ;;
  esac >/dev/null 2>&1
}

leftovers() {
  # AWS: anything tagged with the lab. The tag index lags deletes by
  # minutes, so hits are confirmed with the service itself.
  aws resourcegroupstaggingapi get-resources \
    --tag-filters "Key=lab,Values=${lab}" \
    --query "ResourceTagMappingList[].ResourceARN" --output text \
    | tr '\t' '\n' | sed '/^$/d' | while read -r arn; do
      id=${arn##*/}
      case "${arn}" in
        *":instance/"*)
          state=$(aws ec2 describe-instances --instance-ids "${id}" \
            --query "Reservations[0].Instances[0].State.Name" \
            --output text 2>/dev/null || echo gone)
          [[ "${state}" =~ ^(terminated|gone|None)$ ]] && continue ;;
        *":natgateway/"*)
          state=$(aws ec2 describe-nat-gateways --nat-gateway-ids "${id}" \
            --query "NatGateways[0].State" --output text \
            2>/dev/null || echo gone)
          [[ "${state}" =~ ^(deleted|gone|None)$ ]] && continue ;;
        *":ec2:"*)
          ec2_exists "${arn}" || continue ;;
        *":secret:"*)
          aws secretsmanager describe-secret --secret-id "${arn}" \
            >/dev/null 2>&1 || continue ;;
        *":certificate/"*)
          aws acm describe-certificate --certificate-arn "${arn}" \
            >/dev/null 2>&1 || continue ;;
        *":hostedzone/"*)
          aws route53 get-hosted-zone --id "${id}" >/dev/null 2>&1 \
            || continue ;;
      esac
      echo "AWS ${arn}"
    done

  # By name, for what the tag search may not list.
  aws secretsmanager list-secrets --filters Key=name,Values=cvw/ \
    --query "SecretList[].Name" --output text | tr '\t' '\n' \
    | sed '/^$/d; s/^/AWS secret /'
  aws ssm get-parameter --name /cvw/tunnel-token >/dev/null 2>&1 \
    && echo "AWS SSM parameter /cvw/tunnel-token"
  aws iam list-roles --query "Roles[?starts_with(RoleName, 'cvw-')].RoleName" \
    --output text | tr '\t' '\n' | sed '/^$/d; s/^/AWS IAM role /'
  aws iam list-saml-providers --query "SAMLProviderList[].Arn" --output text \
    | tr '\t' '\n' | grep ':saml-provider/cvw-' | sed 's/^/AWS /'
  aws route53 list-hosted-zones-by-name --dns-name lab.internal \
    --query "HostedZones[?Name=='lab.internal.' && Config.Comment!=null && contains(Config.Comment, '${lab}')].Id" \
    --output text | tr '\t' '\n' | sed '/^$/d; s/^/AWS hosted zone /'

  # Entra ID
  for app in cvw-clientvpn cvw-cloudflare; do
    c=$(graph_count "applications?\$filter=displayName%20eq%20'${app}'")
    [[ "${c}" == "0" ]] || echo "Entra app registration ${app} (${c})"
  done
  for u in engineer contractor; do
    c=$(graph_count "users?\$filter=userPrincipalName%20eq%20'${u}@${tenant_domain}'")
    [[ "${c}" == "0" ]] || echo "Entra user ${u}@<tenant>"
  done
  for g in engineers contractors; do
    c=$(graph_count "groups?\$filter=displayName%20eq%20'${g}'")
    [[ "${c}" == "0" ]] || echo "Entra group ${g} (${c})"
  done
  c=$(graph_count "policies/claimsMappingPolicies?\$filter=displayName%20eq%20'cvw-clientvpn%20memberOf'")
  [[ "${c}" == "0" ]] || echo "Entra claims mapping policy cvw-clientvpn memberOf"
  c=$(graph_count "policies/tokenIssuancePolicies?\$filter=displayName%20eq%20'cvw-clientvpn%20sign%20response'")
  [[ "${c}" == "0" ]] || echo "Entra token issuance policy cvw-clientvpn sign response"

  # Cloudflare
  cf_get "cfd_tunnel?is_deleted=false&name=cvw" \
    | jq -r '.result[]? | "Cloudflare tunnel \(.name) \(.id)"'
  cf_get "teamnet/routes?is_deleted=false" \
    | jq -r --arg l "${lab}" '.result[]? | select((.comment // "") | contains($l))
             | "Tunnel route \(.network)"'
  cf_get "access/policies" \
    | jq -r '.result[]? | select(.name | startswith("cvw:")) | "Access policy \(.name)"'
  cf_get "access/identity_providers" \
    | jq -r '.result[]? | select(.name | startswith("cvw ")) | "Access login \(.name)"'
  # None existed before the lab, and check_env.sh refuses to build over
  # one, so any device enrollment app is the lab's.
  cf_get "access/apps" \
    | jq -r '.result[]? | select(.type == "warp") | "Device enrollment app \(.name)"'
  cf_get "devices/policies" \
    | jq -r '.result[]? | select((.name // "") | startswith("cvw")) | "Device profile \(.name)"'
  cf_get "gateway/rules" \
    | jq -r '.result[]? | select(.name | startswith("cvw:")) | "Gateway rule \(.name)"'
  [[ -n "$(lab_devices)" ]] && echo "WARP device registration(s) of a lab user"
  [[ -f .state/device-settings.json ]] \
    && echo "Device settings not restored (.state/device-settings.json)"

  # Docker
  docker ps -a --filter "label=lab=${lab}" -q | sed 's/^/Docker container /'
  docker images --filter "label=lab=${lab}" -q | sed 's/^/Docker image /'
  return 0
}

left=""
for _ in $(seq 1 8); do
  left=$(leftovers | sed '/^$/d')
  [[ -z "${left}" ]] && break
  sleep 15
done

if [[ -n "${left}" ]]; then
  echo "ERROR: Still present:"
  sed 's/^/       /' <<<"${left}"
  exit 1
fi

echo "NOTE: Nothing left in AWS, Entra ID, Cloudflare or Docker."
echo "NOTE: Teardown complete."
