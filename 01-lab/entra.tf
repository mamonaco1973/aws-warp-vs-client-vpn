# ==============================================================================
# MICROSOFT ENTRA ID: ONE SET OF USERS AND GROUPS, TWO APPS THAT TRUST IT
# ==============================================================================
#
#   engineer@<tenant>    in group "engineers"    the whole VPC
#   contractor@<tenant>  in group "contractors"  the web app only
#
#   cvw-clientvpn   a SAML enterprise app: AWS Client VPN's sign-in. The
#                   assertion carries the user's group object IDs in an
#                   attribute named memberOf, which Client VPN's
#                   authorization rules match
#   cvw-cloudflare  an OAuth app: Cloudflare's built-in Entra ID login, for
#                   WARP enrollment. Cloudflare reads the groups from
#                   Microsoft Graph, and Gateway policies match them
#
# Same users, same groups, same object IDs in both VPNs' rules.
# ==============================================================================

data "azuread_client_config" "current" {}

data "azuread_domains" "default" {
  only_default = true
}

data "azuread_application_published_app_ids" "well_known" {}

data "azuread_service_principal" "graph" {
  client_id = data.azuread_application_published_app_ids.well_known.result["MicrosoftGraph"]
}

locals {
  tenant_id     = data.azuread_client_config.current.tenant_id
  tenant_domain = data.azuread_domains.default.domains[0].domain_name
  graph_app_id  = data.azuread_application_published_app_ids.well_known.result["MicrosoftGraph"]

  # user -> the group it is in
  lab_users = {
    engineer   = "engineers"
    contractor = "contractors"
  }
}

# ==============================================================================
# THE USERS AND THE GROUPS
# ==============================================================================
#
# Random passwords, no change forced at first sign-in, no expiry, no
# mailbox, no licence. With security defaults on, Entra makes each user
# register MFA at the first sign-in; validate.sh does that once (signin.py)
# so the laptop only ever sees a code prompt. get_password.sh prints the
# password and the current code.
# ==============================================================================

resource "random_password" "user" {
  for_each = local.lab_users

  length      = 20
  special     = false
  min_upper   = 2
  min_lower   = 2
  min_numeric = 2
}

resource "azuread_user" "lab" {
  for_each = local.lab_users

  user_principal_name         = "${each.key}@${local.tenant_domain}"
  display_name                = "cvw ${each.key}"
  given_name                  = "cvw"
  surname                     = each.key
  mail_nickname               = "cvw-${each.key}"
  password                    = random_password.user[each.key].result
  force_password_change       = false
  disable_password_expiration = true
}

resource "azuread_group" "lab" {
  for_each = local.lab_users

  display_name     = each.value
  description      = "Lab group (${local.lab})"
  security_enabled = true
  members          = [azuread_user.lab[each.key].object_id]
}

# No recovery window: destroy frees the name for the next build at once.
resource "aws_secretsmanager_secret" "user" {
  for_each = local.lab_users

  name                    = "cvw/${each.key}"
  description             = "Entra lab user ${each.key} (${local.lab})"
  recovery_window_in_days = 0
}

resource "aws_secretsmanager_secret_version" "user" {
  for_each = local.lab_users

  secret_id = aws_secretsmanager_secret.user[each.key].id
  secret_string = jsonencode({
    username = azuread_user.lab[each.key].user_principal_name
    password = random_password.user[each.key].result
  })
}

# ==============================================================================
# THE CLIENT VPN SAML APP
# ==============================================================================
#
# What AWS's Client VPN + Entra guide sets up in the portal, as Terraform:
#
#   Identifier (entity ID)  urn:amazon:webservices:clientvpn
#   Reply URL (ACS)         http://127.0.0.1:35001/: the AWS VPN Client
#                           listens there on the laptop for the assertion
#   Attributes              memberOf = the user's group object IDs, plus
#                           FirstName / LastName; NameID = the UPN
#
# Entra names its group attribute ".../claims/groups"; Client VPN only
# reads one named exactly memberOf. A claims mapping policy renames it.
# Only assigned users may sign in (app_role_assignment_required).
# ==============================================================================

locals {
  clientvpn_entity_id = "urn:amazon:webservices:clientvpn"
  clientvpn_acs       = "http://127.0.0.1:35001/"
}

resource "azuread_application" "clientvpn" {
  display_name            = "cvw-clientvpn"
  sign_in_audience        = "AzureADMyOrg"
  identifier_uris         = [local.clientvpn_entity_id]
  group_membership_claims = ["SecurityGroup"]

  web {
    redirect_uris = [local.clientvpn_acs]
  }

  # A tenant's default app policy only accepts identifier URIs on a
  # verified domain or the tenant / app ID, unless the app asks for v2
  # access tokens. Client VPN's entity ID is a fixed URN, and SAML
  # sign-in does not use access tokens, so v2 it is.
  api {
    requested_access_token_version = 2
  }

  feature_tags {
    enterprise            = true
    custom_single_sign_on = true
  }
}

resource "azuread_service_principal" "clientvpn" {
  client_id                     = azuread_application.clientvpn.client_id
  preferred_single_sign_on_mode = "saml"
  app_role_assignment_required  = true

  feature_tags {
    enterprise            = true
    custom_single_sign_on = true
  }
}

# The certificate Entra signs assertions with; its public half is in the
# federation metadata that the IAM SAML provider is made from.
resource "azuread_service_principal_token_signing_certificate" "clientvpn" {
  service_principal_id = azuread_service_principal.clientvpn.id
  display_name         = "CN=cvw-clientvpn"
}

resource "azuread_claims_mapping_policy" "clientvpn" {
  display_name = "cvw-clientvpn memberOf"

  definition = [jsonencode({
    ClaimsMappingPolicy = {
      Version              = 1
      IncludeBasicClaimSet = "true"
      ClaimsSchema = [
        {
          Source        = "user"
          ID            = "userprincipalname"
          SamlClaimType = "http://schemas.xmlsoap.org/ws/2005/05/identity/claims/nameidentifier"
        },
        { Source = "user", ID = "givenname", SamlClaimType = "FirstName" },
        { Source = "user", ID = "surname", SamlClaimType = "LastName" },
        { Source = "user", ID = "groups", SamlClaimType = "memberOf" },
      ]
    }
  })]
}

resource "azuread_service_principal_claims_mapping_policy_assignment" "clientvpn" {
  service_principal_id     = azuread_service_principal.clientvpn.id
  claims_mapping_policy_id = azuread_claims_mapping_policy.clientvpn.id
}

# Sign the SAML Response as well as the assertion inside it. Entra signs only
# the assertion by default, and Client VPN then rejects the sign-in with
# "The provided credentials are incorrect". The azuread provider has no
# resource for token issuance policies, so Graph is called through az rest.
resource "terraform_data" "clientvpn_sign_response" {
  input = {
    sp   = azuread_service_principal.clientvpn.object_id
    name = "cvw-clientvpn sign response"
  }

  provisioner "local-exec" {
    command = <<-EOT
      set -e
      url=https://graph.microsoft.com/v1.0/policies/tokenIssuancePolicies
      body=$(jq -nc --arg n '${self.input.name}' '{displayName: $n,
        definition: [({TokenIssuancePolicy: {Version: 1,
          SigningAlgorithm: "http://www.w3.org/2001/04/xmldsig-more#rsa-sha256",
          TokenResponseSigningPolicy: "ResponseAndToken",
          SamlTokenVersion: "2.0"}} | tostring)]}')
      id=$(az rest --method get --url "$url" \
        --query "value[?displayName=='${self.input.name}'].id | [0]" -o tsv)
      [ -n "$id" ] || id=$(az rest --method post --url "$url" \
        --headers Content-Type=application/json --body "$body" \
        --query id -o tsv)
      # A new policy can take a moment before it can be assigned.
      for i in $(seq 1 30); do
        az rest --method post \
          --url 'https://graph.microsoft.com/v1.0/servicePrincipals/${self.input.sp}/tokenIssuancePolicies/$ref' \
          --headers Content-Type=application/json \
          --body "{\"@odata.id\": \"$url/$id\"}" && exit 0
        sleep 10
      done
      exit 1
    EOT
  }

  provisioner "local-exec" {
    when    = destroy
    command = <<-EOT
      url=https://graph.microsoft.com/v1.0/policies/tokenIssuancePolicies
      for id in $(az rest --method get --url "$url" \
        --query "value[?displayName=='${self.input.name}'].id" -o tsv); do
        az rest --method delete \
          --url "https://graph.microsoft.com/v1.0/servicePrincipals/${self.input.sp}/tokenIssuancePolicies/$id/\$ref" || true
        az rest --method delete --url "$url/$id"
      done
    EOT
  }
}

# Default access (the all-zero role): the app defines no roles of its own.
resource "azuread_app_role_assignment" "clientvpn" {
  for_each = local.lab_users

  app_role_id         = "00000000-0000-0000-0000-000000000000"
  principal_object_id = azuread_user.lab[each.key].object_id
  resource_object_id  = azuread_service_principal.clientvpn.object_id
}

# The federation metadata: entity ID, sign-in URL and signing certificate.
# It then goes to IAM as-is.
#
# For a few seconds to minutes after the certificate is made, Entra still
# serves the app's metadata WITHOUT it, and Client VPN rejects that ("No
# valid signing certificates"). So the download waits until the
# certificate is in it, and the postcondition stops the build if not.
locals {
  clientvpn_metadata_url = "https://login.microsoftonline.com/${local.tenant_id}/federationmetadata/2007-06/federationmetadata.xml?appid=${azuread_application.clientvpn.client_id}"
}

resource "terraform_data" "clientvpn_metadata_ready" {
  triggers_replace = [azuread_service_principal_token_signing_certificate.clientvpn.thumbprint]

  provisioner "local-exec" {
    command = <<-EOT
      for i in $(seq 1 60); do
        curl -s --max-time 20 '${local.clientvpn_metadata_url}' \
          | grep -q '<X509Certificate>' && exit 0
        sleep 10
      done
      echo "Entra never published the signing certificate" >&2
      exit 1
    EOT
  }
}

data "http" "clientvpn_metadata" {
  url = local.clientvpn_metadata_url

  depends_on = [terraform_data.clientvpn_metadata_ready]

  lifecycle {
    postcondition {
      condition     = strcontains(self.response_body, "<X509Certificate>")
      error_message = "Entra's metadata for cvw-clientvpn has no signing certificate yet."
    }
  }
}

# ==============================================================================
# THE CLOUDFLARE APP (WARP ENROLLMENT)
# ==============================================================================
#
# Cloudflare's built-in Entra ID login is an OAuth client of the tenant
# with the delegated Graph permissions Cloudflare documents, so it can
# look up each user's groups. Admin consent is granted here so no user
# sees a consent prompt.
# ==============================================================================

locals {
  cloudflare_scopes = [
    "openid", "email", "profile", "offline_access",
    "User.Read", "Directory.Read.All", "GroupMember.Read.All",
  ]
}

resource "azuread_application" "cloudflare" {
  display_name            = "cvw-cloudflare"
  sign_in_audience        = "AzureADMyOrg"
  group_membership_claims = ["SecurityGroup"]

  web {
    redirect_uris = ["https://${local.team_domain}/cdn-cgi/access/callback"]
  }

  required_resource_access {
    resource_app_id = local.graph_app_id

    dynamic "resource_access" {
      for_each = local.cloudflare_scopes
      content {
        id   = data.azuread_service_principal.graph.oauth2_permission_scope_ids[resource_access.value]
        type = "Scope"
      }
    }
  }
}

resource "azuread_service_principal" "cloudflare" {
  client_id = azuread_application.cloudflare.client_id
}

resource "azuread_service_principal_delegated_permission_grant" "cloudflare" {
  service_principal_object_id          = azuread_service_principal.cloudflare.object_id
  resource_service_principal_object_id = data.azuread_service_principal.graph.object_id
  claim_values                         = local.cloudflare_scopes
}

resource "azuread_application_password" "cloudflare" {
  application_id = azuread_application.cloudflare.id
  display_name   = "cloudflare-access"
  end_date       = timeadd(timestamp(), "8760h")

  lifecycle {
    ignore_changes = [end_date]
  }
}
