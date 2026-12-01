# ==============================================================================
# ORBIT IAC - PLATAFORMA DE OBSERVABILIDAD (GRAFANA + POSTGRES + LGTM)
# ==============================================================================
# Instancia EC2 ARM64 dedicada (t4g.small) aislada del plano multimedia
# Mediasoup para garantizar cero impacto en latencia/CPU de videollamadas.

locals {
  observability_fqdn = "${var.observability_subdomain}.${var.root_domain_name}"
}

# Consulta dinámica de la última AMI oficial Ubuntu 24.04 LTS ARM64 (Graviton)
data "aws_ami" "ubuntu_24_04_arm64" {
  most_recent = true
  owners      = ["099720109477"] # Canonical

  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-arm64-server-*"]
  }

  filter {
    name   = "virtualization-type"
    values = ["hvm"]
  }

  filter {
    name   = "root-device-type"
    values = ["ebs"]
  }
}

# ------------------------------------------------------------------------------
# IAM ROLE E INSTANCE PROFILE PARA OBSERVABILIDAD (SSM + PARAMETER STORE)
# ------------------------------------------------------------------------------

resource "aws_iam_role" "observability_ec2_role" {
  name        = "${var.project_name}-observability-ec2-role-${var.environment}"
  description = "Rol IAM para la instancia EC2 de observabilidad con acceso a SSM y Parameter Store"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Action = "sts:AssumeRole"
        Effect = "Allow"
        Principal = {
          Service = "ec2.amazonaws.com"
        }
      }
    ]
  })

  tags = {
    Name        = "${var.project_name}-observability-ec2-role-${var.environment}"
    Environment = var.environment
  }
}

resource "aws_iam_role_policy_attachment" "observability_ssm_core" {
  role       = aws_iam_role.observability_ec2_role.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_role_policy_attachment" "observability_parameter_store" {
  role       = aws_iam_role.observability_ec2_role.name
  policy_arn = aws_iam_policy.parameter_store_read.arn
}

resource "aws_iam_policy" "observability_bundle_read" {
  name        = "${var.project_name}-observability-bundle-read-${var.environment}"
  description = "Permite a la EC2 de observabilidad descargar bundles de dashboards y compose desde S3"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "AllowReadObservabilityBundles"
        Effect = "Allow"
        Action = [
          "s3:GetObject"
        ]
        Resource = "${aws_s3_bucket.terraform_state.arn}/observability-bundles/*"
      }
    ]
  })
}

resource "aws_iam_role_policy_attachment" "observability_bundle_read_attachment" {
  role       = aws_iam_role.observability_ec2_role.name
  policy_arn = aws_iam_policy.observability_bundle_read.arn
}

resource "aws_iam_instance_profile" "observability_instance_profile" {
  name = "${var.project_name}-observability-instance-profile-${var.environment}"
  role = aws_iam_role.observability_ec2_role.name

  tags = {
    Name        = "${var.project_name}-observability-instance-profile-${var.environment}"
    Environment = var.environment
  }
}

# ------------------------------------------------------------------------------
# SECURITY GROUP DE OBSERVABILIDAD (SOLO HTTP/HTTPS, SIN PUERTOS MEDIASOUP)
# ------------------------------------------------------------------------------

resource "aws_security_group" "observability_sg" {
  name        = "${var.project_name}-observability-sg-${var.environment}"
  description = "Reglas de firewall para la plataforma de observabilidad Orbit (HTTP/HTTPS y SSM)"
  vpc_id      = data.aws_vpc.default.id

  ingress {
    description = "HTTP public ingress for ACME challenge and HTTPS redirect"
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    description = "HTTPS public ingress for Grafana UI and GitHub Webhooks"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  dynamic "ingress" {
    for_each = length(var.admin_ssh_cidr) > 0 ? [1] : []
    content {
      description = "SSH restricted administrator ingress"
      from_port   = 22
      to_port     = 22
      protocol    = "tcp"
      cidr_blocks = var.admin_ssh_cidr
    }
  }

  egress {
    description = "Allow all outbound traffic"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name        = "${var.project_name}-observability-sg-${var.environment}"
    Environment = var.environment
  }
}

# ------------------------------------------------------------------------------
# INSTANCIA EC2 DEDICADA DE OBSERVABILIDAD + ELASTIC IP + ROUTE 53
# ------------------------------------------------------------------------------

resource "aws_instance" "observability" {
  ami                         = data.aws_ami.ubuntu_24_04_arm64.id
  instance_type               = var.observability_instance_type
  subnet_id                   = data.aws_subnets.default_public.ids[0]
  associate_public_ip_address = false
  iam_instance_profile        = aws_iam_instance_profile.observability_instance_profile.name

  vpc_security_group_ids = [
    aws_security_group.observability_sg.id
  ]

  user_data                   = file("${path.module}/observability_user_data.sh")
  user_data_replace_on_change = true

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  root_block_device {
    volume_size           = var.observability_root_volume_size
    volume_type           = "gp3"
    encrypted             = true
    delete_on_termination = true

    tags = {
      Name        = "${var.project_name}-observability-root-disk-${var.environment}"
      Environment = var.environment
    }
  }

  tags = {
    Name        = "${var.project_name}-observability-instance-${var.environment}"
    Role        = "Observability-Grafana"
    Environment = var.environment
  }
}

resource "aws_eip" "observability_eip" {
  domain   = "vpc"
  instance = aws_instance.observability.id

  tags = {
    Name        = "${var.project_name}-observability-eip-${var.environment}"
    Purpose     = "Grafana Observability Public IP"
    Environment = var.environment
  }

  depends_on = [aws_instance.observability]
}

resource "aws_route53_record" "observability" {
  zone_id         = data.aws_route53_zone.primary.zone_id
  name            = local.observability_fqdn
  type            = "A"
  ttl             = 300
  records         = [aws_eip.observability_eip.public_ip]
  allow_overwrite = true
}
