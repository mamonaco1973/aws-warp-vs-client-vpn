# ==============================================================================
# WAY 1: AWS CLIENT VPN, SIGNED IN WITH ENTRA ID
# ==============================================================================
#
#   laptop (AWS VPN Client) --OpenVPN/UDP 443--> endpoint ENI in the VPC
#
# The AWS VPN Client opens the browser at Entra; Entra posts the signed
# SAML assertion back to the client on 127.0.0.1:35001; the client hands
# it to the endpoint, which checks it against the IAM SAML provider and
# reads the user's groups from its memberOf attribute.
#
#   split tunnel        only the VPC's route is pushed; the laptop's own
#                       internet traffic never goes through AWS
#   DNS                 the VPC resolver, so lab.internal resolves
#   authorization       per Entra group, by object ID:
#                         engineers    the whole VPC
#                         contractors  the app subnet, plus the resolver
#                                      so they can look the name up
#
# The endpoint still needs a server certificate (the laptop checks it);
# users sign in with Entra, so there is no client certificate.
# ==============================================================================

# ------------------------------------------------------------------------------
# Server certificate: a lab CA signs it, ACM holds it
# ------------------------------------------------------------------------------
# RSA 2048: Client VPN takes nothing larger. ACM only imports a
# certificate that names a domain, so it has one, which nobody looks up.
# ------------------------------------------------------------------------------

locals {
  server_name = "server.${local.lab}"
}

resource "tls_private_key" "ca" {
  algorithm = "RSA"
  rsa_bits  = 2048
}

resource "tls_self_signed_cert" "ca" {
  private_key_pem       = tls_private_key.ca.private_key_pem
  is_ca_certificate     = true
  validity_period_hours = 8760

  subject {
    common_name  = "${local.lab} CA"
    organization = local.lab
  }

  allowed_uses = ["cert_signing", "crl_signing", "digital_signature"]
}

resource "tls_private_key" "server" {
  algorithm = "RSA"
  rsa_bits  = 2048
}

resource "tls_cert_request" "server" {
  private_key_pem = tls_private_key.server.private_key_pem
  dns_names       = [local.server_name]

  subject {
    common_name  = local.server_name
    organization = local.lab
  }
}

resource "tls_locally_signed_cert" "server" {
  cert_request_pem      = tls_cert_request.server.cert_request_pem
  ca_private_key_pem    = tls_private_key.ca.private_key_pem
  ca_cert_pem           = tls_self_signed_cert.ca.cert_pem
  validity_period_hours = 8760

  allowed_uses = ["digital_signature", "key_encipherment", "server_auth"]
}

resource "aws_acm_certificate" "server" {
  private_key       = tls_private_key.server.private_key_pem
  certificate_body  = tls_locally_signed_cert.server.cert_pem
  certificate_chain = tls_self_signed_cert.ca.cert_pem
  tags              = { Name = "cvw-clientvpn-server" }
}

# ------------------------------------------------------------------------------
# IAM SAML provider: AWS's record of the Entra app
# ------------------------------------------------------------------------------

# Entra signs its metadata afresh on every download, so the document never
# reads the same twice. What matters in it is the signing certificate:
# the provider is replaced when that changes, and otherwise left alone.
resource "aws_iam_saml_provider" "entra" {
  name                   = "cvw-entra"
  saml_metadata_document = data.http.clientvpn_metadata.response_body

  lifecycle {
    ignore_changes       = [saml_metadata_document]
    replace_triggered_by = [terraform_data.clientvpn_metadata_ready]
  }
}

# ------------------------------------------------------------------------------
# The endpoint
# ------------------------------------------------------------------------------

resource "aws_cloudwatch_log_group" "clientvpn" {
  name              = "/cvw/clientvpn"
  retention_in_days = 1
}

resource "aws_cloudwatch_log_stream" "clientvpn" {
  name           = "connections"
  log_group_name = aws_cloudwatch_log_group.clientvpn.name
}

resource "aws_ec2_client_vpn_endpoint" "lab" {
  description            = local.lab
  server_certificate_arn = aws_acm_certificate.server.arn
  client_cidr_block      = var.client_cidr
  split_tunnel           = true
  dns_servers            = [local.resolver_ip]
  transport_protocol     = "udp"
  vpn_port               = 443
  vpc_id                 = aws_vpc.lab.id
  security_group_ids     = [aws_security_group.egress_only["clientvpn"].id]

  authentication_options {
    type              = "federated-authentication"
    saml_provider_arn = aws_iam_saml_provider.entra.arn
  }

  # Each connect attempt and its result (for example a rejected SAML
  # assertion) goes to CloudWatch.
  connection_log_options {
    enabled               = true
    cloudwatch_log_group  = aws_cloudwatch_log_group.clientvpn.name
    cloudwatch_log_stream = aws_cloudwatch_log_stream.clientvpn.name
  }

  tags = { Name = "cvw-clientvpn" }
}

# The association puts the endpoint's network card in the servers subnet,
# adds the route to the VPC and starts the hourly charge.
resource "aws_ec2_client_vpn_network_association" "servers" {
  client_vpn_endpoint_id = aws_ec2_client_vpn_endpoint.lab.id
  subnet_id              = aws_subnet.servers.id
}

# ------------------------------------------------------------------------------
# Authorization rules, by Entra group object ID (memberOf)
# ------------------------------------------------------------------------------
# A rule lets a group use a destination; with no rule for it, a connected
# client's packets to that range are dropped at the endpoint.
#
# The endpoint uses only the MOST SPECIFIC rule that matches a destination.
# The contractors' rules for the app subnet (/24) and the resolver (/32)
# therefore hide the engineers' /16 for those addresses, so engineers need
# their own rules for both as well.
# ------------------------------------------------------------------------------

locals {
  clientvpn_rules = {
    engineers-vpc = {
      group = "engineer"
      cidr  = var.vpc_cidr
      what  = "engineers: the whole VPC"
    }
    engineers-app = {
      group = "engineer"
      cidr  = local.app_cidr
      what  = "engineers: the app subnet (the /24 rule wins over the /16)"
    }
    engineers-dns = {
      group = "engineer"
      cidr  = "${local.resolver_ip}/32"
      what  = "engineers: the VPC resolver (the /32 rule wins over the /16)"
    }
    contractors-app = {
      group = "contractor"
      cidr  = local.app_cidr
      what  = "contractors: the app subnet"
    }
    contractors-dns = {
      group = "contractor"
      cidr  = "${local.resolver_ip}/32"
      what  = "contractors: the VPC resolver, for lab.internal"
    }
  }
}

resource "aws_ec2_client_vpn_authorization_rule" "group" {
  for_each = local.clientvpn_rules

  client_vpn_endpoint_id = aws_ec2_client_vpn_endpoint.lab.id
  target_network_cidr    = each.value.cidr
  access_group_id        = azuread_group.lab[each.value.group].object_id
  description            = each.value.what
}
