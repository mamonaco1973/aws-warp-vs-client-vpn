# ==============================================================================
# NETWORK
# ==============================================================================
#
#   10.60.0.0/24  public   the NAT gateway only
#   10.60.1.0/24  servers  Linux, Windows, the cloudflared connector, and
#                          Client VPN's network card
#   10.60.2.0/24  app      the web app
#
# Both VPNs land in the servers subnet: Client VPN source-NATs every
# client to its network card there, and WARP traffic leaves the tunnel at
# the connector. So the security groups allow the VPC and nothing else,
# and WHO may reach WHAT is decided before the VPC, by each VPN's own
# rules. That is the comparison.
# ==============================================================================

resource "aws_vpc" "lab" {
  cidr_block           = var.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true
  tags                 = { Name = "cvw-vpc" }
}

data "aws_availability_zones" "available" {
  state = "available"
}

locals {
  az = data.aws_availability_zones.available.names[0]
}

resource "aws_subnet" "public" {
  vpc_id            = aws_vpc.lab.id
  cidr_block        = local.public_cidr
  availability_zone = local.az
  tags              = { Name = "cvw-public" }
}

resource "aws_subnet" "servers" {
  vpc_id            = aws_vpc.lab.id
  cidr_block        = local.servers_cidr
  availability_zone = local.az
  tags              = { Name = "cvw-servers" }
}

resource "aws_subnet" "app" {
  vpc_id            = aws_vpc.lab.id
  cidr_block        = local.app_cidr
  availability_zone = local.az
  tags              = { Name = "cvw-app" }
}

# ------------------------------------------------------------------------------
# The way out: internet gateway for the NAT, NAT for everything else
# ------------------------------------------------------------------------------

resource "aws_internet_gateway" "lab" {
  vpc_id = aws_vpc.lab.id
  tags   = { Name = "cvw-igw" }
}

resource "aws_eip" "nat" {
  domain = "vpc"
  tags   = { Name = "cvw-nat-eip" }
}

resource "aws_nat_gateway" "lab" {
  allocation_id = aws_eip.nat.id
  subnet_id     = aws_subnet.public.id
  tags          = { Name = "cvw-nat" }

  depends_on = [aws_internet_gateway.lab]
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.lab.id
  tags   = { Name = "cvw-public-rt" }

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.lab.id
  }
}

resource "aws_route_table" "private" {
  vpc_id = aws_vpc.lab.id
  tags   = { Name = "cvw-private-rt" }

  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.lab.id
  }
}

resource "aws_route_table_association" "public" {
  subnet_id      = aws_subnet.public.id
  route_table_id = aws_route_table.public.id
}

resource "aws_route_table_association" "private" {
  for_each = {
    servers = aws_subnet.servers.id
    app     = aws_subnet.app.id
  }

  subnet_id      = each.value
  route_table_id = aws_route_table.private.id
}

# ==============================================================================
# SECURITY GROUPS
# ==============================================================================
#
# One port per server, from the VPC only. Nothing from the internet: the
# NAT gateway carries no inbound connections.
# ==============================================================================

locals {
  server_ports = {
    linux   = { port = 22, what = "SSH" }
    windows = { port = 3389, what = "RDP" }
    app     = { port = 80, what = "HTTP" }
  }
}

resource "aws_security_group" "server" {
  for_each = local.server_ports

  name        = "cvw-${each.key}-sg"
  description = "${each.value.what} from inside the VPC only"
  vpc_id      = aws_vpc.lab.id
  tags        = { Name = "cvw-${each.key}-sg" }
}

resource "aws_vpc_security_group_ingress_rule" "server" {
  for_each = local.server_ports

  security_group_id = aws_security_group.server[each.key].id
  cidr_ipv4         = var.vpc_cidr
  ip_protocol       = "tcp"
  from_port         = each.value.port
  to_port           = each.value.port
  description       = "${each.value.what} from the VPC (both VPNs land here)"
}

resource "aws_vpc_security_group_egress_rule" "server" {
  for_each = local.server_ports

  security_group_id = aws_security_group.server[each.key].id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
  description       = "Packages and updates through the NAT gateway"
}

# The connector and Client VPN's network card only send: no inbound rule.
resource "aws_security_group" "egress_only" {
  for_each = toset(["connector", "clientvpn"])

  name        = "cvw-${each.key}-sg"
  description = "${each.key}: outbound only"
  vpc_id      = aws_vpc.lab.id
  tags        = { Name = "cvw-${each.key}-sg" }
}

resource "aws_vpc_security_group_egress_rule" "egress_only" {
  for_each = aws_security_group.egress_only

  security_group_id = each.value.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
  description       = "Out to the VPC (and, for the connector, Cloudflare)"
}

# ==============================================================================
# lab.internal: A PRIVATE HOSTED ZONE
# ==============================================================================
#
# Answered only by the VPC resolver (10.60.0.2), never by public DNS. Each
# VPN gets a laptop's lookups there its own way:
#
#   Client VPN  pushes 10.60.0.2 as the laptop's DNS server while connected
#   WARP        Local Domain Fallback: lab.internal -> 10.60.0.2, through
#               the tunnel (warp.tf)
# ==============================================================================

resource "aws_route53_zone" "lab" {
  name    = local.dns_domain
  comment = "Private names of the ${local.lab} lab"

  vpc {
    vpc_id = aws_vpc.lab.id
  }
}

resource "aws_route53_record" "server" {
  for_each = {
    app     = local.app_ip
    linux   = local.linux_ip
    windows = local.windows_ip
  }

  zone_id = aws_route53_zone.lab.zone_id
  name    = "${each.key}.${local.dns_domain}"
  type    = "A"
  ttl     = 60
  records = [each.value]
}
