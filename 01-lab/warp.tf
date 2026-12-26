# ==============================================================================
# WAY 2, PART 2: WHO MAY ENROLL, WHAT THE DEVICE SENDS, WHAT IT MAY REACH
# ==============================================================================
#
#   enrollment      the account's "who may enroll a device" app: Entra
#                   sign-in only, members of engineers or contractors only
#   device profile  matches only those two groups; INCLUDE split tunnel
#                   with the VPC alone, and lab.internal looked up at the
#                   VPC resolver through the tunnel (Local Domain Fallback)
#   Gateway         network policies by Entra group, the same rule as the
#                   Client VPN authorization rules:
#                     engineers    the whole VPC
#                     contractors  the app subnet and the resolver
#                     anyone else  nothing in the VPC
#
# Account-wide: the enrollment app (an account has at most one;
# check_env.sh refuses to build over one the lab did not make) and the
# Gateway proxy for TCP/UDP (warp_settings.sh turns it on only if off and
# restores it). Everything else here applies to lab devices only.
# ==============================================================================

# ------------------------------------------------------------------------------
# Cloudflare's built-in Entra ID login
# ------------------------------------------------------------------------------
# support_groups: Cloudflare looks each user's groups up in Graph, so the
# enrollment rule, the device profile and Gateway can match group IDs.
# ------------------------------------------------------------------------------

resource "cloudflare_zero_trust_access_identity_provider" "entra" {
  account_id = local.account_id
  name       = "cvw Entra ID"
  type       = "azureAD"

  config = {
    client_id      = azuread_application.cloudflare.client_id
    client_secret  = azuread_application_password.cloudflare.value
    directory_id   = local.tenant_id
    support_groups = true
  }

  depends_on = [azuread_service_principal_delegated_permission_grant.cloudflare]
}

locals {
  group_id = { for u, g in local.lab_users : u => azuread_group.lab[u].object_id }
}

# ------------------------------------------------------------------------------
# Who may enroll
# ------------------------------------------------------------------------------

resource "cloudflare_zero_trust_access_policy" "enroll" {
  account_id = local.account_id
  name       = "cvw: enroll engineers and contractors"
  decision   = "allow"

  include = [
    for u in keys(local.lab_users) : {
      azure_ad = {
        id                   = local.group_id[u]
        identity_provider_id = cloudflare_zero_trust_access_identity_provider.entra.id
      }
    }
  ]
}

resource "cloudflare_zero_trust_access_application" "enroll" {
  account_id = local.account_id
  # Cloudflare names this app itself; any other name shows as a change on
  # every plan.
  name   = "Warp Login App"
  type   = "warp"
  domain = "${local.team_domain}/warp"

  allowed_idps              = [cloudflare_zero_trust_access_identity_provider.entra.id]
  auto_redirect_to_identity = true

  policies = [
    {
      id         = cloudflare_zero_trust_access_policy.enroll.id
      precedence = 1
    },
  ]
}

# ------------------------------------------------------------------------------
# The lab's device profile
# ------------------------------------------------------------------------------
# Matches only members of the two lab groups, so the account's default
# profile and every other device are untouched.
#
# Mode "warp" (Traffic and DNS) because Local Domain Fallback needs WARP
# to handle DNS: lab.internal is asked of the VPC resolver through the
# tunnel; every other name goes to Cloudflare's resolver over DoH. Only
# the VPC's range is sent through WARP; all other traffic stays on the
# laptop's own network.
# ------------------------------------------------------------------------------

locals {
  # Cloudflare's default Local Domain Fallback list. A profile's own list
  # replaces the default, so it is repeated with lab.internal added.
  default_fallback = [
    "home.arpa", "intranet", "internal", "private", "localdomain",
    "domain", "lan", "home", "host", "corp", "local", "localhost",
    "invalid", "test",
  ]
}

resource "cloudflare_zero_trust_device_custom_profile" "lab" {
  account_id  = local.account_id
  name        = "cvw lab devices"
  description = "Split tunnel: only the ${local.lab} VPC"
  precedence  = 918
  match       = "any(identity.groups.id[*] in {${join(" ", [for id in values(local.group_id) : "\"${id}\""])}})"
  enabled     = true

  include = [
    {
      address     = var.vpc_cidr
      description = "${local.lab} VPC"
    },
  ]

  service_mode_v2 = {
    mode = "warp"
  }

  allowed_to_leave = true
  switch_locked    = false
}

# Terraform warns that this list "cannot be destroyed": it belongs to the
# profile above and goes when the profile is deleted.
resource "cloudflare_zero_trust_device_custom_profile_local_domain_fallback" "lab" {
  account_id = local.account_id
  policy_id  = cloudflare_zero_trust_device_custom_profile.lab.policy_id

  domains = concat(
    [
      {
        suffix      = local.dns_domain
        description = "${local.lab}: the VPC resolver, through the tunnel"
        dns_server  = [local.resolver_ip]
      },
    ],
    [for s in local.default_fallback : { suffix = s }],
  )
}

# ==============================================================================
# GATEWAY NETWORK POLICIES: THE CLIENT VPN AUTHORIZATION RULES, AGAIN
# ==============================================================================
#
# Evaluated in precedence order, first match wins. The block comes last,
# so a member of neither group (or a contractor going for SSH or RDP)
# reaches nothing in the VPC.
# ==============================================================================

locals {
  gateway_rules = {
    engineers = {
      precedence = 9101
      action     = "allow"
      identity   = "any(identity.groups.id[*] in {\"${local.group_id["engineer"]}\"})"
      traffic    = "net.dst.ip in {${var.vpc_cidr}}"
      what       = "engineers: the whole VPC (SSH, RDP, web)"
    }
    contractors = {
      precedence = 9102
      action     = "allow"
      identity   = "any(identity.groups.id[*] in {\"${local.group_id["contractor"]}\"})"
      # Gateway stores a single address without "/32", so none is written.
      traffic = "net.dst.ip in {${local.app_cidr} ${local.resolver_ip}}"
      what    = "contractors: the app subnet and the VPC resolver"
    }
    block = {
      precedence = 9103
      action     = "block"
      identity   = ""
      traffic    = "net.dst.ip in {${var.vpc_cidr}}"
      what       = "everyone else: nothing in the VPC"
    }
  }
}

resource "cloudflare_zero_trust_gateway_policy" "vpc" {
  for_each = local.gateway_rules

  account_id  = local.account_id
  name        = "cvw: ${each.value.what}"
  description = local.lab
  precedence  = each.value.precedence
  action      = each.value.action
  enabled     = true
  filters     = ["l4"]
  traffic     = each.value.traffic
  identity    = each.value.identity == "" ? null : each.value.identity
}
