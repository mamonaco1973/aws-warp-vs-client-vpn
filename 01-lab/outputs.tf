# ==============================================================================
# OUTPUTS: what the scripts read. No secrets.
# ==============================================================================

output "account_id" {
  value = local.account_id
}

output "team_name" {
  value = local.team_name
}

output "team_domain" {
  value = local.team_domain
}

output "tenant_id" {
  value = local.tenant_id
}

output "vpc_id" {
  value = aws_vpc.lab.id
}

output "vpc_cidr" {
  value = var.vpc_cidr
}

output "app_cidr" {
  value = local.app_cidr
}

output "resolver_ip" {
  value = local.resolver_ip
}

output "ips" {
  value = {
    connector = local.connector_ip
    linux     = local.linux_ip
    windows   = local.windows_ip
    app       = local.app_ip
  }
}

output "instances" {
  value = {
    connector = aws_instance.connector.id
    linux     = aws_instance.linux.id
    windows   = aws_instance.windows.id
    app       = aws_instance.app.id
  }
}

output "clientvpn_endpoint_id" {
  value = aws_ec2_client_vpn_endpoint.lab.id
}

output "saml_provider_arn" {
  value = aws_iam_saml_provider.entra.arn
}

output "clientvpn_app_client_id" {
  value = azuread_application.clientvpn.client_id
}

output "groups" {
  value = { for u, g in local.lab_users : g => azuread_group.lab[u].object_id }
}

output "users" {
  value = { for u, _ in local.lab_users : u => azuread_user.lab[u].user_principal_name }
}

output "tunnel_id" {
  value = cloudflare_zero_trust_tunnel_cloudflared.lab.id
}

output "entra_idp_id" {
  value = cloudflare_zero_trust_access_identity_provider.entra.id
}

output "device_profile_id" {
  value = cloudflare_zero_trust_device_custom_profile.lab.policy_id
}

output "gateway_rule_ids" {
  value = { for k, r in cloudflare_zero_trust_gateway_policy.vpc : k => r.id }
}
