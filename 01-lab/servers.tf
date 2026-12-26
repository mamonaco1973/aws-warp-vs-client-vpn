# ==============================================================================
# THE THREE SERVERS
# ==============================================================================
#
#   linux     Ubuntu 26.04, SSH with a password for "labadmin"
#   windows   Windows Server 2025, RDP for the local admin "labadmin"
#   app       Ubuntu 26.04, NGINX: one page that says which way the
#             request came in
#
# The two server passwords are <word>-<6 digits> (easy to type at a
# login prompt) in Secrets Manager; each server reads its own at first
# boot. They are also in Terraform state, as every generated secret is,
# so keep the state private.
# ==============================================================================

locals {
  memorable_words = [
    "bright", "simple", "orange", "window", "little", "people", "friend",
    "yellow", "animal", "family", "circle", "moment", "summer", "button",
    "planet", "rocket", "silver", "forest", "stream", "butter", "castle",
    "wonder", "gentle", "driver", "coffee",
  ]

  server_logins = toset(["linux", "windows"])
}

resource "random_shuffle" "word" {
  for_each = local.server_logins

  input        = local.memorable_words
  result_count = 1
}

resource "random_integer" "num" {
  for_each = local.server_logins

  min = 100000
  max = 999999
}

# No recovery window: destroy frees the name for the next build at once.
resource "aws_secretsmanager_secret" "server" {
  for_each = local.server_logins

  name                    = "cvw/${each.key}"
  description             = "labadmin on ${each.key}.lab.internal (${local.lab})"
  recovery_window_in_days = 0
}

resource "aws_secretsmanager_secret_version" "server" {
  for_each = local.server_logins

  secret_id = aws_secretsmanager_secret.server[each.key].id
  secret_string = jsonencode({
    username = "labadmin"
    password = "${random_shuffle.word[each.key].result[0]}-${random_integer.num[each.key].result}"
  })
}

# ==============================================================================
# ROLE: SSM Session Manager, plus each server's own password
# ==============================================================================

resource "aws_iam_role" "server" {
  for_each = toset(["linux", "windows", "app"])

  name = "cvw-${each.key}-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "server_ssm" {
  for_each = aws_iam_role.server

  role       = each.value.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_role_policy" "server_secret" {
  for_each = local.server_logins

  name = "read-own-password"
  role = aws_iam_role.server[each.key].id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "secretsmanager:GetSecretValue"
      Resource = aws_secretsmanager_secret.server[each.key].arn
    }]
  })
}

resource "aws_iam_instance_profile" "server" {
  for_each = aws_iam_role.server

  name = "cvw-${each.key}-profile"
  role = each.value.name
}

# ==============================================================================
# linux.lab.internal
# ==============================================================================

resource "aws_instance" "linux" {
  ami                         = data.aws_ssm_parameter.ubuntu_26_04.value
  instance_type               = "t3.micro"
  subnet_id                   = aws_subnet.servers.id
  private_ip                  = local.linux_ip
  associate_public_ip_address = false
  vpc_security_group_ids      = [aws_security_group.server["linux"].id]
  iam_instance_profile        = aws_iam_instance_profile.server["linux"].name

  root_block_device {
    volume_type = "gp3"
    volume_size = 8
    encrypted   = true
  }

  metadata_options {
    http_tokens = "required"
  }

  user_data_replace_on_change = true
  user_data = templatefile("${path.module}/scripts/linux.sh.tpl", {
    user_secret = aws_secretsmanager_secret.server["linux"].name
  })

  tags = { Name = "cvw-linux" }

  # First boot needs the way out, the permission and the password.
  depends_on = [
    aws_route_table_association.private,
    aws_iam_role_policy.server_secret,
    aws_secretsmanager_secret_version.server,
  ]

  lifecycle {
    ignore_changes = [ami]
  }
}

# ==============================================================================
# windows.lab.internal
# ==============================================================================

resource "aws_instance" "windows" {
  ami                         = data.aws_ssm_parameter.windows_2025.value
  instance_type               = "t3.medium"
  subnet_id                   = aws_subnet.servers.id
  private_ip                  = local.windows_ip
  associate_public_ip_address = false
  vpc_security_group_ids      = [aws_security_group.server["windows"].id]
  iam_instance_profile        = aws_iam_instance_profile.server["windows"].name

  root_block_device {
    volume_type = "gp3"
    encrypted   = true
  }

  metadata_options {
    http_tokens = "required"
  }

  user_data_replace_on_change = true
  user_data = templatefile("${path.module}/scripts/windows.ps1", {
    user_secret = aws_secretsmanager_secret.server["windows"].name
  })

  tags = { Name = "cvw-windows" }

  depends_on = [
    aws_route_table_association.private,
    aws_iam_role_policy.server_secret,
    aws_secretsmanager_secret_version.server,
  ]

  lifecycle {
    ignore_changes = [ami]
  }
}

# ==============================================================================
# app.lab.internal
# ==============================================================================

resource "aws_instance" "app" {
  ami                         = data.aws_ssm_parameter.ubuntu_26_04.value
  instance_type               = "t3.micro"
  subnet_id                   = aws_subnet.app.id
  private_ip                  = local.app_ip
  associate_public_ip_address = false
  vpc_security_group_ids      = [aws_security_group.server["app"].id]
  iam_instance_profile        = aws_iam_instance_profile.server["app"].name

  root_block_device {
    volume_type = "gp3"
    volume_size = 8
    encrypted   = true
  }

  metadata_options {
    http_tokens = "required"
  }

  user_data_replace_on_change = true
  user_data = templatefile("${path.module}/scripts/app.sh.tpl", {
    connector_ip = local.connector_ip
    servers_cidr = local.servers_cidr
    client_cidr  = var.client_cidr
  })

  tags = { Name = "cvw-app" }

  depends_on = [aws_route_table_association.private]

  lifecycle {
    ignore_changes = [ami]
  }
}
