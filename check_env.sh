#!/bin/bash
# ==============================================================================
# check_env.sh - confirm tools, the AWS, Entra and Cloudflare logins, and
#                that nothing in the way belongs to someone else
#
# The lab needs:
#
#   AWS credentials        the usual profile or environment, us-east-1
#   ARM_CLIENT_ID, ARM_CLIENT_SECRET, ARM_TENANT_ID
#                          an Entra service principal that may create
#                          users, groups, app registrations and claims
#                          mapping policies (the azuread provider and az
#                          read the same variables)
#   CLOUDFLARE_API_TOKEN   exported in the shell, with
#                            Account  Cloudflare Tunnel              Edit
#                            Account  Access: Apps and Policies      Edit
#                            Account  Access: Organizations,
#                                     Identity Providers, and Groups Edit
#                            Account  Zero Trust                     Edit
#                          (Gateway policies, device profiles, devices)
#                          and read access to the zone in lab.env
#   Zero Trust             set up once in the dashboard (a team name and
#                          a plan; Free is enough)
#   Docker                 for the throwaway WARP client containers
#
# On a fresh build (no Terraform state yet) it also refuses to start if
# the account or tenant already has what the lab creates under fixed
# names: it would take them over, and destroy would delete them.
# Read-only, apart from az's own login cache.
# ==============================================================================

set -euo pipefail

cd "$(dirname "$0")"
source ./lab.env

echo "NOTE: Validating that required commands are found in your PATH."
commands=("aws" "terraform" "jq" "curl" "az" "docker" "python3")

all_found=true
for cmd in "${commands[@]}"; do
  if ! command -v "$cmd" &> /dev/null; then
    echo "ERROR: $cmd is not found in the current PATH."
    all_found=false
  else
    echo "NOTE: $cmd is found in the current PATH."
  fi
done

if [ "$all_found" = true ]; then
  echo "NOTE: All required commands are available."
else
  echo "ERROR: One or more commands are missing."
  exit 1
fi

# ------------------------------------------------------------------------------
# AWS
# ------------------------------------------------------------------------------

echo "NOTE: Checking AWS cli connection."
if ! aws sts get-caller-identity --query "Account" --output text > /dev/null; then
  echo "ERROR: Failed to connect to AWS. Check your credentials."
  exit 1
fi
echo "NOTE: Successfully logged into AWS."

# ------------------------------------------------------------------------------
# Entra ID: the service principal
# ------------------------------------------------------------------------------

echo "NOTE: Checking the Entra ID service principal."
for var in ARM_CLIENT_ID ARM_CLIENT_SECRET ARM_TENANT_ID; do
  if [[ -z "${!var:-}" ]]; then
    echo "ERROR: $var is not set or is empty."
    exit 1
  fi
done
if ! az login --service-principal --username "$ARM_CLIENT_ID" \
    --password "$ARM_CLIENT_SECRET" --tenant "$ARM_TENANT_ID" \
    --allow-no-subscriptions > /dev/null 2>&1; then
  echo "ERROR: Entra login failed. Check the ARM_* variables."
  exit 1
fi
echo "NOTE: Logged in to Entra tenant ${ARM_TENANT_ID}."

# ------------------------------------------------------------------------------
# The Cloudflare token, the zone and Zero Trust
# ------------------------------------------------------------------------------

echo "NOTE: Checking the Cloudflare API token."
if [[ -z "${CLOUDFLARE_API_TOKEN:-}" ]]; then
  echo "ERROR: CLOUDFLARE_API_TOKEN is not set. Export it:"
  echo "         export CLOUDFLARE_API_TOKEN=..."
  exit 1
fi

zones=$(curl -sS --max-time 20 --retry 3 --retry-all-errors \
  -H "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}" \
  "https://api.cloudflare.com/client/v4/zones?name=${CF_ZONE}")
if [[ "$(jq -r '.success' <<<"${zones}")" != "true" ]]; then
  echo "ERROR: Cloudflare rejected the token:"
  jq -r '.errors[] | "       \(.code) \(.message)"' <<<"${zones}"
  exit 1
fi
if [[ "$(jq -r '.result[0].status // empty' <<<"${zones}")" != "active" ]]; then
  echo "ERROR: The token cannot see an active zone named ${CF_ZONE}."
  echo "       Check CF_ZONE in lab.env and the token's zone resources."
  exit 1
fi
account_id=$(jq -r '.result[0].account.id' <<<"${zones}")
echo "NOTE: Cloudflare account found through zone ${CF_ZONE}."

cf_get() {
  curl -sS --max-time 20 --retry 3 --retry-all-errors \
    -H "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}" \
    "https://api.cloudflare.com/client/v4/accounts/${account_id}/$1"
}

team=$(cf_get "access/organizations" | jq -r '.result.auth_domain // empty')
if [[ -z "${team}" ]]; then
  echo "ERROR: No Zero Trust organization found for this account, or the"
  echo "       token lacks Access: Organizations, Identity Providers, and"
  echo "       Groups. Set up Zero Trust in the dashboard and check the token."
  exit 1
fi
echo "NOTE: Zero Trust team domain is ${team}."

perm_ok=true
for check in "cfd_tunnel?is_deleted=false|Cloudflare Tunnel" \
             "access/apps|Access: Apps and Policies" \
             "access/identity_providers|Access: Organizations, Identity Providers, and Groups" \
             "devices/settings|Zero Trust" \
             "devices/policies|Zero Trust" \
             "gateway/rules|Zero Trust"; do
  path=${check%%|*}
  perm=${check#*|}
  if [[ "$(cf_get "${path}" | jq -r '.success')" != "true" ]]; then
    echo "ERROR: The token cannot read ${path%%\?*}: add Account > ${perm} > Edit."
    perm_ok=false
  fi
done
[[ "${perm_ok}" == true ]] || exit 1
echo "NOTE: The token can read tunnels, Access, Gateway and device settings."

if ! docker info >/dev/null 2>&1; then
  echo "ERROR: Docker is installed but not usable by this user."
  exit 1
fi
echo "NOTE: Docker is usable for the WARP client containers."

# ==============================================================================
# NOTHING IN THE WAY
# ==============================================================================
#
# The device enrollment app is one per account, whoever made it. The rest
# only matters before the first build: once Terraform state exists, the
# lab's own objects are expected to be there.
# ==============================================================================

foreign=$(cf_get "access/apps" | jq -r '.result[]?
  | select(.type == "warp")
  | select([.policies[]?.name | select(startswith("cvw:"))] | length == 0)
  | "Cloudflare device enrollment app \"\(.name)\""')

if [[ -z "$(terraform -chdir=01-lab state list 2>/dev/null || true)" ]]; then
  graph_count() {
    az rest --method GET --url "https://graph.microsoft.com/v1.0/$1" \
      --query "length(value)" -o tsv
  }
  domain=$(az rest --method GET \
    --url "https://graph.microsoft.com/v1.0/domains" \
    --query "value[?isDefault].id | [0]" -o tsv)
  for u in engineer contractor; do
    [[ "$(graph_count "users?\$filter=userPrincipalName%20eq%20'${u}@${domain}'")" == "0" ]] \
      || foreign+=$'\n'"Entra user ${u}@<tenant>"
  done
  for g in engineers contractors; do
    [[ "$(graph_count "groups?\$filter=displayName%20eq%20'${g}'")" == "0" ]] \
      || foreign+=$'\n'"Entra group ${g}"
  done
  # An identifier URI is unique in a tenant: only one Client VPN SAML app.
  [[ "$(graph_count "applications?\$filter=identifierUris/any(x:x%20eq%20'urn:amazon:webservices:clientvpn')")" == "0" ]] \
    || foreign+=$'\n'"Entra app with identifier urn:amazon:webservices:clientvpn"
  [[ "$(graph_count "policies/tokenIssuancePolicies?\$filter=displayName%20eq%20'cvw-clientvpn%20sign%20response'")" == "0" ]] \
    || foreign+=$'\n'"Entra token issuance policy cvw-clientvpn sign response"
  aws iam list-saml-providers --query "SAMLProviderList[].Arn" --output text \
    | tr '\t' '\n' | grep -q ':saml-provider/cvw-entra$' \
    && foreign+=$'\n'"IAM SAML provider cvw-entra"
  foreign+=$'\n'$(cf_get "gateway/rules" | jq -r '.result[]?
    | select(.precedence >= 9101 and .precedence <= 9103)
    | "Gateway rule \"\(.name)\" at precedence \(.precedence)"')
fi

foreign=$(sed '/^$/d' <<<"${foreign}")
if [[ -n "${foreign}" ]]; then
  echo "ERROR: Already present, and not this lab's:"
  sed 's/^/         /' <<<"${foreign}"
  echo "       The lab creates these itself and deletes them on destroy;"
  echo "       it will not take over or delete what it did not make."
  exit 1
fi
echo "NOTE: Nothing in the account or tenant is in the lab's way."
