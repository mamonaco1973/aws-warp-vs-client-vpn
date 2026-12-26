# ==============================================================================
# AWS CLIENT VPN vs CLOUDFLARE WARP: ONE PRIVATE VPC, TWO WAYS IN
# ==============================================================================
#
# The same laptop, the same Entra ID user, the same three private servers,
# reached two different ways, with the same rule in both: engineers get
# the whole VPC, contractors only the web app.
#
#   linux.lab.internal     Ubuntu, SSH            servers subnet
#   windows.lab.internal   Windows Server, RDP    servers subnet
#   app.lab.internal       NGINX, HTTP            app subnet
#
#   Way 1  AWS Client VPN      Entra SAML sign-in, split tunnel, DNS from
#                              the VPC resolver, authorization rules per
#                              Entra group (clientvpn.tf, entra.tf)
#   Way 2  Cloudflare WARP     Entra sign-in to enroll, a tunnel route to
#                              the VPC, Gateway network policies per
#                              Entra group (tunnel.tf, warp.tf)
#
# No instance has a public IP or an inbound rule from outside the VPC;
# the NAT gateway is only for the way out (packages, cloudflared).
#
#   network.tf     VPC, subnets, NAT, security groups, lab.internal zone
#   servers.tf     the three servers and their passwords
#   entra.tf       lab users and groups, the Client VPN SAML app, the app
#                  Cloudflare signs users in with
#   clientvpn.tf   server certificate, IAM SAML provider, the endpoint,
#                  its authorization rules, the .ovpn profile
#   tunnel.tf      the tunnel, its route to the VPC, the connector
#   warp.tf        Entra login at Cloudflare, enrollment, device profile,
#                  Gateway network policies
# ==============================================================================

terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    azuread = {
      source = "hashicorp/azuread"
    }
    cloudflare = {
      source  = "cloudflare/cloudflare"
      version = "~> 5.30"
    }
    http = {
      source = "hashicorp/http"
    }
    local = {
      source = "hashicorp/local"
    }
    random = {
      source = "hashicorp/random"
    }
    tls = {
      source = "hashicorp/tls"
    }
  }
}

# default_tags puts the lab's name on everything AWS makes, so
# destroy.sh's leftover check can find it.
provider "aws" {
  region = "us-east-1"

  default_tags {
    tags = {
      lab = local.lab
    }
  }
}

# The Entra tenant: ARM_CLIENT_ID, ARM_CLIENT_SECRET and ARM_TENANT_ID
# (see check_env.sh).
provider "azuread" {}

# Reads CLOUDFLARE_API_TOKEN from the environment, so the token is never
# in a .tf file, a tfvars file or the state.
provider "cloudflare" {}

# ==============================================================================
# INPUTS
# ==============================================================================

variable "cf_zone" {
  description = "Any active zone of the Cloudflare account. Set in lab.env."
  type        = string
}

variable "vpc_cidr" {
  description = "The VPC; also the only range either VPN sends to AWS"
  type        = string
  default     = "10.60.0.0/16"
}

variable "client_cidr" {
  description = "Addresses Client VPN hands out; must not overlap the VPC"
  type        = string
  default     = "172.16.0.0/22"
}

variable "cloudflared_version" {
  description = "cloudflare/cloudflared image tag the connector runs"
  type        = string
  default     = "2026.12.2"
}

# ==============================================================================
# SHARED VALUES
# ==============================================================================

locals {
  lab = "aws-warp-vs-client-vpn"

  # public: only the NAT gateway. servers: Linux, Windows, the connector
  # and Client VPN's network card. app: the web app alone, so "the web
  # app" is one subnet in both VPNs' rules.
  public_cidr  = cidrsubnet(var.vpc_cidr, 8, 0)
  servers_cidr = cidrsubnet(var.vpc_cidr, 8, 1)
  app_cidr     = cidrsubnet(var.vpc_cidr, 8, 2)

  # The VPC resolver is always the VPC's base address plus two. Both VPNs
  # send lab.internal lookups to it.
  resolver_ip = cidrhost(var.vpc_cidr, 2)

  # Fixed addresses, so the DNS records and the web page's "who asked"
  # line never change between builds.
  connector_ip = cidrhost(local.servers_cidr, 10)
  linux_ip     = cidrhost(local.servers_cidr, 20)
  windows_ip   = cidrhost(local.servers_cidr, 30)
  app_ip       = cidrhost(local.app_cidr, 10)

  dns_domain = "lab.internal"

  account_id  = data.cloudflare_zone.cf.account.id
  team_domain = data.cloudflare_zero_trust_organization.org.auth_domain
  team_name   = split(".", local.team_domain)[0]
}

# Looked up, never managed: destroy leaves the zone and the Zero Trust
# organization alone.
data "cloudflare_zone" "cf" {
  filter = {
    name = var.cf_zone
  }
}

data "cloudflare_zero_trust_organization" "org" {
  account_id = data.cloudflare_zone.cf.account.id
}

data "aws_ssm_parameter" "ubuntu_26_04" {
  name = "/aws/service/canonical/ubuntu/server/26.04/stable/current/amd64/hvm/ebs-gp3/ami-id"
}

data "aws_ssm_parameter" "windows_2025" {
  name = "/aws/service/ami-windows-latest/Windows_Server-2025-English-Full-Base"
}
