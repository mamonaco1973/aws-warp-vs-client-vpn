#!/bin/bash
# ==============================================================================
# validate.sh - the same private VPC, two ways in, the same rule in both
#
#   Nothing public      no instance in the VPC has a public IP
#   lab.internal        inside the VPC, app.lab.internal resolves to the
#                       web app and its page loads
#   AWS CLIENT VPN
#     Endpoint          available, Entra SAML sign-in, split tunnel, the
#                       VPC resolver as DNS server, route to the VPC
#     Auth rules        engineers -> the VPC, plus the app subnet and the
#                       resolver (the most specific rule wins); contractors
#                       -> the app subnet and the resolver, by group ID
#     SAML provider     IAM's copy of the Entra app's metadata
#     SAML engineer     the sign-in the AWS VPN Client starts, done for
#     SAML contractor   real: a signed assertion for Client VPN whose
#                       memberOf holds the user's group
#   CLOUDFLARE WARP
#     Tunnel            healthy, with the VPC's route
#     Enrollment        Entra sign-in only, the two lab groups only
#     Device profile    the lab groups, INCLUDE the VPC only, DNS for
#                       lab.internal at the VPC resolver
#     Gateway           network policies in order: engineers the VPC,
#                       contractors the app subnet and the resolver,
#                       block the rest; the proxy handles TCP and UDP
#     WARP engineer     a container enrolled as engineer: resolves
#                       app.lab.internal, loads the page, logs in over
#                       SSH, gets an answer from RDP
#     WARP contractor   enrolled as contractor: the page loads, SSH and
#                       RDP are blocked
#
# Client VPN is not connected end to end from here: its OpenVPN sign-in
# hands a browser's SAML assertion to a patched OpenVPN, which only the
# AWS VPN Client does. The SAML checks run everything up to that hand-off.
# ==============================================================================

set -euo pipefail

cd "$(dirname "$0")"

source ./lab.env
source ./ssm.sh

export AWS_DEFAULT_REGION="us-east-1"
export AWS_REGION="us-east-1"

if [[ -z "${CLOUDFLARE_API_TOKEN:-}" ]]; then
  echo "ERROR: CLOUDFLARE_API_TOKEN is not set; several checks read the"
  echo "       tunnel, Gateway and devices from the Cloudflare API."
  exit 1
fi

# ------------------------------------------------------------------------------
# Lab values
# ------------------------------------------------------------------------------

outputs=$(terraform -chdir=01-lab output -json 2>/dev/null || echo '{}')
out() { jq -r "$1 // empty" <<<"${outputs}"; }

endpoint=$(out .clientvpn_endpoint_id.value)
if [[ -z "${endpoint}" ]]; then
  echo "ERROR: The lab is not deployed. Run ./apply.sh first."
  exit 1
fi

account_id=$(out .account_id.value)
team=$(out .team_domain.value)
tenant=$(out .tenant_id.value)
tunnel_id=$(out .tunnel_id.value)
vpc_id=$(out .vpc_id.value)
vpc_cidr=$(out .vpc_cidr.value)
app_cidr=$(out .app_cidr.value)
resolver=$(out .resolver_ip.value)
app_ip=$(out .ips.value.app)
connector_ip=$(out .ips.value.connector)
saml_arn=$(out .saml_provider_arn.value)
idp_id=$(out .entra_idp_id.value)
profile_id=$(out .device_profile_id.value)
eng_gid=$(out .groups.value.engineers)
con_gid=$(out .groups.value.contractors)

cf_api() {
  curl -sS --max-time 20 --retry 2 --retry-all-errors \
    -H "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}" \
    "https://api.cloudflare.com/client/v4/accounts/${account_id}/$1"
}

echo ""
echo "============================================================"
echo "AWS Client VPN vs Cloudflare WARP - Validation"
echo "============================================================"
echo ""
printf "NOTE: %-14s %s\n" "VPC:" "${vpc_cidr} (app subnet ${app_cidr})"
printf "NOTE: %-14s %s\n" "Client VPN:" "${endpoint}"
printf "NOTE: %-14s %s\n" "WARP team:" "${team}"
printf "NOTE: %-14s %s\n" "Tunnel:" "${tunnel_id:0:8} -> ${vpc_cidr}"
echo ""

failed=0
n=0

result() {
  local name=$1 detail=$2 ok=$3 status=PASS
  n=$((n + 1))
  if [[ "${ok}" != "yes" ]]; then
    status=FAIL
    failed=$((failed + 1))
  fi
  printf "%-2s %-17s %-52s %s\n" "${n}" "${name}" "${detail:0:52}" "${status}"
}

printf "%-2s %-17s %-52s %s\n" "#" "Check" "Result" "Status"
printf "%-2s %-17s %-52s %s\n" "--" "----------------" \
  "----------------------------------------------------" "------"

# ==============================================================================
# THE VPC
# ==============================================================================

public=$(aws ec2 describe-instances \
  --filters "Name=vpc-id,Values=${vpc_id}" \
            "Name=instance-state-name,Values=pending,running" \
  --query "Reservations[].Instances[].[InstanceId, PublicIpAddress]" \
  --output json)
total=$(jq length <<<"${public}")
with_ip=$(jq '[.[] | select(.[1] != null)] | length' <<<"${public}")
ok=no
[[ "${total}" -eq 4 && "${with_ip}" -eq 0 ]] && ok=yes
result "Nothing public" "${total} instances, ${with_ip} with a public IP" "${ok}"

# From the Linux server: the private zone, through the VPC resolver.
inside=$(ssm_run "$(out .instances.value.linux)" AWS-RunShellScript \
  "getent hosts app.lab.internal | awk '{print \$1}'; curl -s --max-time 10 http://app.lab.internal/ | grep -o '<h1>[^<]*' | head -1" \
  2>/dev/null || true)
ok=no
[[ "$(sed -n 1p <<<"${inside}")" == "${app_ip}" \
   && "${inside}" == *"<h1>app.lab.internal"* ]] && ok=yes
result "lab.internal" "app.lab.internal = $(sed -n 1p <<<"${inside}"), page loads in VPC" "${ok}"

# ==============================================================================
# AWS CLIENT VPN
# ==============================================================================

ep=$(aws ec2 describe-client-vpn-endpoints --client-vpn-endpoint-ids "${endpoint}" \
  --query "ClientVpnEndpoints[0]" --output json)
routes=$(aws ec2 describe-client-vpn-routes --client-vpn-endpoint-id "${endpoint}" \
  --query "Routes[?Status.Code=='active'].DestinationCidr" --output text)
ok=no
if [[ "$(jq -r '.Status.Code' <<<"${ep}")" == "available" \
   && "$(jq -r '.AuthenticationOptions[0].Type' <<<"${ep}")" == "federated-authentication" \
   && "$(jq -r '.AuthenticationOptions[0].FederatedAuthentication.SamlProviderArn' <<<"${ep}")" == "${saml_arn}" \
   && "$(jq -r '.SplitTunnel' <<<"${ep}")" == "true" \
   && "$(jq -r '.DnsServers | join(",")' <<<"${ep}")" == "${resolver}" \
   && " ${routes} " == *" ${vpc_cidr} "* ]]; then
  ok=yes
fi
result "Endpoint" "available, SAML, split, DNS ${resolver}, route ${vpc_cidr}" "${ok}"

rules=$(aws ec2 describe-client-vpn-authorization-rules \
  --client-vpn-endpoint-id "${endpoint}" \
  --query "AuthorizationRules[?Status.Code=='active'].[GroupId, DestinationCidr]" \
  --output json | jq -c 'sort')
want=$(jq -nc --arg e "${eng_gid}" --arg c "${con_gid}" --arg v "${vpc_cidr}" \
  --arg a "${app_cidr}" --arg r "${resolver}/32" \
  '[[$e, $v], [$e, $a], [$e, $r], [$c, $a], [$c, $r]] | sort')
ok=no
[[ "${rules}" == "${want}" ]] && ok=yes
result "Auth rules" "engineers VPC + app + DNS; contractors app + DNS" "${ok}"

meta=$(aws iam get-saml-provider --saml-provider-arn "${saml_arn}" \
  --query SAMLMetadataDocument --output text)
ok=no
[[ "${meta}" == *"entityID=\"https://sts.windows.net/${tenant}/\""* \
   && "${meta}" == *"<X509Certificate>"* ]] && ok=yes
result "SAML provider" "Entra tenant metadata with signing certificate" "${ok}"

# The AWS VPN Client's sign-in, up to the assertion it would receive.
saml_check() {
  local user=$1 gid=$2 secret run ok=no
  secret=$(aws secretsmanager get-secret-value --secret-id "cvw/${user}" \
    --query SecretString --output text)
  run=$(SIGNIN_PASSWORD=$(jq -r .password <<<"${secret}") \
    SIGNIN_TOTP_FILE="keys/totp-${user}" \
    .venv/bin/python -I signin.py saml "$(jq -r .username <<<"${secret}")" \
    "${tenant}" || echo '{"result":"error"}')
  if [[ "$(jq -r .result <<<"${run}")" == "assertion" \
     && "$(jq -r .status <<<"${run}")" == "Success" \
     && "$(jq -r .signed <<<"${run}")" == "true" \
     && "$(jq -r .response_signed <<<"${run}")" == "true" \
     && "$(jq -r .recipient <<<"${run}")" == "http://127.0.0.1:35001" \
     && "$(jq -r .audience <<<"${run}")" == "urn:amazon:webservices:clientvpn" \
     && "$(jq -r --arg g "${gid}" '.member_of | index($g) != null' <<<"${run}")" == "true" ]]; then
    ok=yes
    result "SAML ${user}" "response + assertion signed; memberOf ${gid:0:8}..." "${ok}"
  else
    result "SAML ${user}" "$(jq -r '.detail // ("status " + (.status // "?") + ", response signed " + (.response_signed | tostring) + ", memberOf " + ((.member_of // []) | join(",")))' <<<"${run}")" "${ok}"
  fi
}
saml_check engineer "${eng_gid}"
saml_check contractor "${con_gid}"

# ==============================================================================
# CLOUDFLARE WARP
# ==============================================================================

tunnel=$(cf_api "cfd_tunnel/${tunnel_id}" | jq -r '.result.status // "unknown"')
route=$(cf_api "teamnet/routes?is_deleted=false&tunnel_id=${tunnel_id}" \
  | jq -r '[.result[]?.network] | join(",")')
ok=no
[[ "${tunnel}" == "healthy" && "${route}" == "${vpc_cidr}" ]] && ok=yes
result "Tunnel" "${tunnel}, private route ${route:-none}" "${ok}"

warp_app=$(cf_api "access/apps" | jq -c '[.result[]? | select(.type == "warp")][0]')
policy=$(cf_api "access/policies" | jq -c '[.result[]? | select(.name | startswith("cvw: enroll"))][0]')
ok=no
if [[ "$(jq -c '.allowed_idps' <<<"${warp_app}")" == "[\"${idp_id}\"]" \
   && "$(jq -r '[.include[]?.azureAD.id] | sort | join(",")' <<<"${policy}")" \
        == "$(printf '%s\n' "${eng_gid}" "${con_gid}" | sort | paste -sd,)" ]]; then
  ok=yes
fi
result "Enrollment" "Entra login only; engineers or contractors" "${ok}"

profile=$(cf_api "devices/policy/${profile_id}")
fallback=$(cf_api "devices/policy/${profile_id}/fallback_domains")
ok=no
if [[ "$(jq -r '.result.service_mode_v2.mode' <<<"${profile}")" == "warp" \
   && "$(jq -r '[.result.include[]?.address] | join(",")' <<<"${profile}")" == "${vpc_cidr}" \
   && "$(jq -r '.result.match' <<<"${profile}")" == *"${eng_gid}"* \
   && "$(jq -r '.result.match' <<<"${profile}")" == *"${con_gid}"* \
   && "$(jq -r '.result[]? | select(.suffix == "lab.internal") | .dns_server | join(",")' <<<"${fallback}")" == "${resolver}" ]]; then
  ok=yes
fi
result "Device profile" "lab groups; include ${vpc_cidr}; lab.internal -> ${resolver}" "${ok}"

gw=$(cf_api "gateway/rules" | jq -c '[.result[]? | select(.name | startswith("cvw:"))
  | select(.enabled) | {p: .precedence, a: .action, i: .identity, t: .traffic}]
  | sort_by(.p)')
ok=no
if [[ "$(jq -r 'map(.a) | join(",")' <<<"${gw}")" == "allow,allow,block" \
   && "$(jq -r '.[0].i' <<<"${gw}")" == *"${eng_gid}"* \
   && "$(jq -r '.[1].i' <<<"${gw}")" == *"${con_gid}"* \
   && "$(jq -r '.[1].t' <<<"${gw}")" == *"${app_cidr}"* \
   && "$(jq -r '.[2].t' <<<"${gw}")" == *"${vpc_cidr}"* ]]; then
  ok=yes
fi
proxy=$(cf_api "devices/settings" | jq -r '.result | "\(.gateway_proxy_enabled)/\(.gateway_udp_proxy_enabled)"')
[[ "${proxy}" == "true/true" ]] || ok=no
result "Gateway" "allow eng, allow con (app+DNS), block; proxy TCP/UDP" "${ok}"

# ------------------------------------------------------------------------------
# The WARP clients
# ------------------------------------------------------------------------------
# What each container reaches. SSH is a real login (labadmin's password);
# RDP is a protocol answer: an X.224 connection request, which a Windows
# RDP listener always answers with a confirm starting 03 00. A blocked
# connection gets no bytes back, however WARP's proxy closes it.
# ------------------------------------------------------------------------------

devices=$(cf_api "devices?per_page=100")
linux_pw=$(aws secretsmanager get-secret-value --secret-id cvw/linux \
  --query SecretString --output text | jq -r .password)

in_warp() { ./warp_client.sh exec "$@" 2>/dev/null; }

warp_ready() {
  local user=$1 upn ok=no status
  upn=$(out ".users.value.${user}")
  status=$(./warp_client.sh status "${user}" 2>/dev/null | head -n 1 || true)
  if [[ "${status}" == *Connected* ]] && jq -e --arg e "${upn,,}" \
      '[.result[]? | select((.user.email // "" | ascii_downcase) == $e
        and .name == "cvw-'"${user}"'")] | length == 1' <<<"${devices}" >/dev/null; then
    ok=yes
  fi
  result "WARP ${user}" "cvw-${user}: ${status#Status update: }, as ${user}@" "${ok}"
}

web() {
  in_warp "$1" curl -s --max-time 15 http://app.lab.internal/ \
    | grep -o '<td id="way">[^<]*' | sed 's/.*>//' || true
}

ssh_login() {
  printf '%s' "${linux_pw}" | in_warp "$1" sh -c \
    'sshpass -d 0 ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
       -o ConnectTimeout=10 -o LogLevel=ERROR labadmin@linux.lab.internal hostname' \
    || true
}

rdp_answer() {
  in_warp "$1" sh -c "printf '\003\000\000\023\016\340\000\000\000\000\000\001\000\010\000\003\000\000\000' \
    | nc -w 8 windows.lab.internal 3389 | od -An -tx1 -N2 | tr -d ' \n'" || true
}

warp_ready engineer
resolved=$(in_warp engineer dig +short +time=5 +tries=2 app.lab.internal | tail -n 1 || true)
way=$(web engineer)
ok=no
[[ "${resolved}" == "${app_ip}" && "${way}" == "Cloudflare WARP"* ]] && ok=yes
result "Eng: web" "app.lab.internal = ${resolved:-?}; page via ${way%% (*}" "${ok}"

host=$(ssh_login engineer)
ok=no
[[ -n "${host}" ]] && ok=yes
result "Eng: SSH" "labadmin@linux.lab.internal -> ${host:-no login}" "${ok}"

rdp=$(rdp_answer engineer)
ok=no
[[ "${rdp}" == "0300" ]] && ok=yes
result "Eng: RDP" "windows.lab.internal:3389 answers (${rdp:-nothing})" "${ok}"

warp_ready contractor
way=$(web contractor)
ok=no
[[ "${way}" == "Cloudflare WARP"* ]] && ok=yes
result "Con: web" "page via ${way%% (*}" "${ok}"

host=$(ssh_login contractor)
ok=no
[[ -z "${host}" ]] && ok=yes
result "Con: SSH" "linux.lab.internal:22 ${host:+NOT }blocked" "${ok}"

rdp=$(rdp_answer contractor)
ok=no
[[ -z "${rdp}" ]] && ok=yes
result "Con: RDP" "windows.lab.internal:3389 ${rdp:+NOT }blocked" "${ok}"

echo ""
echo "NOTE: Client VPN was checked up to the SAML assertion; connect it"
echo "NOTE: from a laptop: AWS VPN Client, profile aws-warp-vs-client-vpn.ovpn."
echo "NOTE: Logins: ./get_password.sh (engineer, contractor, linux, windows)."
echo ""

if [[ ${failed} -gt 0 ]]; then
  echo "ERROR: ${failed} of ${n} checks failed."
  exit 1
fi
echo "NOTE: All ${n} checks passed."
