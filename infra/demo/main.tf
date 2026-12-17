terraform {
  required_version = ">= 1.0.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }

  # Remote state. scripts/ensure-terraform-backend.sh creates this bucket and
  # lock table when they are missing (versioning, encryption, public access
  # block, and deletion protection). Cleanup workflows must not delete them.
  backend "s3" {
    bucket         = "sirius-demo-tfstate-463192224457"
    key            = "demo/terraform.tfstate"
    region         = "us-west-2"
    encrypt        = true
    dynamodb_table = "sirius-demo-tflock"
  }
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = var.common_tags
  }
}

data "aws_caller_identity" "current" {}

# Data source to get latest Ubuntu 22.04 LTS AMI
data "aws_ami" "ubuntu" {
  most_recent = true
  owners      = ["099720109477"] # Canonical

  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd/ubuntu-jammy-22.04-amd64-server-*"]
  }

  filter {
    name   = "virtualization-type"
    values = ["hvm"]
  }
}

# SSH Key Pair (conditional on public_key being provided)
resource "aws_key_pair" "demo" {
  count      = var.public_key != "" ? 1 : 0
  key_name   = "sirius-demo-key"
  public_key = var.public_key

  tags = {
    Name = "sirius-demo-key"
  }
}

# Security Group for demo instance
# Only HTTP (80) and HTTPS (443) are exposed publicly for Caddy TLS termination.
# Internal service ports (3000, 9001, 50051, 5432, 6379, 5672, 15672) stay closed
# and are bound strictly to 127.0.0.1 on the host.
# Outbound egress is restricted to HTTPS/HTTP/DNS/NTP to prevent arbitrary
# outbound port scanning from AWS EC2; demo scans target isolated local containers
# on the internal-only Docker network (demo-targets).
resource "aws_security_group" "demo" {
  name_prefix = "sirius-demo-sg-"
  description = "Hardened security group for SiriusScan demo environment"
  vpc_id      = var.vpc_id

  # HTTP for Let's Encrypt ACME HTTP-01 challenges and automatic HTTPS redirects
  ingress {
    description = "HTTP (ACME and HTTPS redirect)"
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = var.allowed_cidrs
  }

  # HTTPS served by Caddy reverse proxy (scan.opensecurity.com)
  ingress {
    description = "HTTPS (Caddy reverse proxy)"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = var.allowed_cidrs
  }

  # SSH access is disabled by default (use AWS SSM Session Manager).
  # Only opened when BOTH public_key and explicit non-empty ssh_allowed_cidrs are set.
  dynamic "ingress" {
    for_each = var.public_key != "" && length(var.ssh_allowed_cidrs) > 0 ? [1] : []
    content {
      description = "Restricted SSH Access"
      from_port   = 22
      to_port     = 22
      protocol    = "tcp"
      cidr_blocks = var.ssh_allowed_cidrs
    }
  }

  # Restricted egress: no unrestricted 0.0.0.0/0 all-protocol/all-port outbound rule.
  # Prevents arbitrary port scanning against external hosts from AWS EC2.
  egress {
    description = "HTTPS outbound (GHCR, GitHub, AWS SSM, ACME)"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    description = "HTTP outbound (Ubuntu apt mirrors, OCSP/ACME)"
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    description = "DNS outbound (UDP)"
    from_port   = 53
    to_port     = 53
    protocol    = "udp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    description = "DNS outbound (TCP)"
    from_port   = 53
    to_port     = 53
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    description = "NTP outbound (time sync)"
    from_port   = 123
    to_port     = 123
    protocol    = "udp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "sirius-demo-sg"
  }

  lifecycle {
    create_before_destroy = true
  }
}

# IAM role for EC2 instance (for SSM access)
resource "aws_iam_role" "demo_instance" {
  name_prefix = "sirius-demo-instance-role-"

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
    Name = "sirius-demo-instance-role"
  }

  lifecycle {
    create_before_destroy = true
  }
}

# Attach SSM managed policy for Session Manager access
resource "aws_iam_role_policy_attachment" "ssm_managed_instance" {
  role       = aws_iam_role.demo_instance.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

# Attach CloudWatch policy for logging
resource "aws_iam_role_policy_attachment" "cloudwatch_agent" {
  role       = aws_iam_role.demo_instance.name
  policy_arn = "arn:aws:iam::aws:policy/CloudWatchAgentServerPolicy"
}

resource "aws_iam_role_policy" "demo_instance_ssm_parameters" {
  name_prefix = "sirius-demo-ssm-parameters-"
  role        = aws_iam_role.demo_instance.id

  lifecycle {
    create_before_destroy = true
  }

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "ssm:GetParameter"
        ]
        Resource = [
          "arn:aws:ssm:${var.aws_region}:${data.aws_caller_identity.current.account_id}:parameter${var.initial_admin_password_parameter_name}"
        ]
      }
    ]
  })
}

# Instance profile
resource "aws_iam_instance_profile" "demo" {
  name_prefix = "sirius-demo-instance-profile-"
  role        = aws_iam_role.demo_instance.name

  tags = {
    Name = "sirius-demo-instance-profile"
  }

  lifecycle {
    create_before_destroy = true
  }
}

# Elastic IP for demo (static IP that persists across instance recreations)
resource "aws_eip" "demo" {
  domain = "vpc"

  tags = {
    Name = "sirius-demo-eip"
  }

  # Keep the address that scan.opensecurity.com points at. A replacement
  # would allocate a second EIP and orphan this one. Deleting it on purpose
  # requires removing prevent_destroy first.
  lifecycle {
    prevent_destroy       = true
    create_before_destroy = true
  }
}

# EC2 Instance for demo
resource "aws_instance" "demo" {
  ami           = data.aws_ami.ubuntu.id
  instance_type = var.instance_type
  subnet_id     = var.subnet_id

  vpc_security_group_ids = [aws_security_group.demo.id]
  iam_instance_profile   = aws_iam_instance_profile.demo.name

  # SSH key pair (conditional)
  key_name = var.public_key != "" ? aws_key_pair.demo[0].key_name : null

  # Enforce IMDSv2 and restrict hop limit to 1 so containers cannot query IMDS
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  root_block_device {
    volume_type           = "gp3"
    volume_size           = var.root_volume_size
    delete_on_termination = true
    encrypted             = true
  }

  user_data = templatefile("${path.module}/user_data.sh", {
    aws_region                            = var.aws_region
    demo_domain                           = var.demo_domain
    image_tag                             = var.image_tag
    initial_admin_password_parameter_name = var.initial_admin_password_parameter_name
  })

  # Ensure instance is replaced when user data changes
  user_data_replace_on_change = true

  tags = {
    Name = "sirius-demo"
  }
}

# Associate EIP with instance
resource "aws_eip_association" "demo" {
  instance_id         = aws_instance.demo.id
  allocation_id       = aws_eip.demo.id
  allow_reassociation = true
}
