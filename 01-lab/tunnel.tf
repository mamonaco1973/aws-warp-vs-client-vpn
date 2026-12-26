# ==============================================================================
# WAY 2, PART 1: A CLOUDFLARE TUNNEL WITH A ROUTE TO THE VPC
# ==============================================================================
#
#   laptop (WARP) -> Cloudflare -> tunnel -> cloudflared (10.60.1.10)
#                 -> 10.60.0.0/16
#
# cloudflared dials out from the VPC through the NAT gateway; nothing
# listens for the internet. The route tells Cloudflare that WARP traffic
# for the VPC's range goes down this tunnel. There are no public host
# names at all: the tunnel only carries private-network traffic.
# ==============================================================================

resource "cloudflare_zero_trust_tunnel_cloudflared" "lab" {
  account_id = local.account_id
  name       = "cvw"
  config_src = "cloudflare"
}

# No public host names: anything arriving by name gets a 404.
resource "cloudflare_zero_trust_tunnel_cloudflared_config" "lab" {
  account_id = local.account_id
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.lab.id

  config = {
    ingress = [
      {
        service = "http_status:404"
      },
    ]
  }
}

# In the account's default virtual network, where WARP devices look.
resource "cloudflare_zero_trust_tunnel_cloudflared_route" "vpc" {
  account_id = local.account_id
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.lab.id
  network    = var.vpc_cidr
  comment    = "VPC of the ${local.lab} lab"
}

data "cloudflare_zero_trust_tunnel_cloudflared_token" "lab" {
  account_id = local.account_id
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.lab.id
}

# ==============================================================================
# THE TUNNEL TOKEN, IN SSM PARAMETER STORE
# ==============================================================================
#
# Anyone holding the token can run a connector for this tunnel, and user
# data is readable with ec2:DescribeInstanceAttribute. So user data gets
# the parameter's name only, and the connector's role may read just that
# one parameter.
# ==============================================================================

resource "aws_ssm_parameter" "tunnel_token" {
  name  = "/cvw/tunnel-token"
  type  = "SecureString"
  value = data.cloudflare_zero_trust_tunnel_cloudflared_token.lab.token
  tags  = { Name = "cvw-tunnel-token" }
}

resource "aws_iam_role" "connector" {
  name = "cvw-connector-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "connector_ssm" {
  role       = aws_iam_role.connector.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_role_policy" "connector_token" {
  name = "read-tunnel-token"
  role = aws_iam_role.connector.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "ssm:GetParameter"
      Resource = aws_ssm_parameter.tunnel_token.arn
    }]
  })
}

resource "aws_iam_instance_profile" "connector" {
  name = "cvw-connector-profile"
  role = aws_iam_role.connector.name
}

# ==============================================================================
# THE CONNECTOR
# ==============================================================================
#
# cloudflared in Docker on a t3.micro in the servers subnet, at a fixed
# address so the web app can tell WARP traffic apart (app.sh.tpl). One
# connector is a single point of failure; production runs two or more
# with the same token in different Availability Zones.
# ==============================================================================

resource "aws_instance" "connector" {
  ami                         = data.aws_ssm_parameter.ubuntu_26_04.value
  instance_type               = "t3.micro"
  subnet_id                   = aws_subnet.servers.id
  private_ip                  = local.connector_ip
  associate_public_ip_address = false
  vpc_security_group_ids      = [aws_security_group.egress_only["connector"].id]
  iam_instance_profile        = aws_iam_instance_profile.connector.name

  root_block_device {
    volume_type = "gp3"
    volume_size = 8
    encrypted   = true
  }

  metadata_options {
    http_tokens = "required"
  }

  user_data_replace_on_change = true
  user_data = templatefile("${path.module}/scripts/connector.sh.tpl", {
    token_parameter     = aws_ssm_parameter.tunnel_token.name
    cloudflared_version = var.cloudflared_version
  })

  tags = { Name = "cvw-connector" }

  depends_on = [
    aws_route_table_association.private,
    aws_iam_role_policy.connector_token,
  ]

  lifecycle {
    ignore_changes = [ami]
  }
}
