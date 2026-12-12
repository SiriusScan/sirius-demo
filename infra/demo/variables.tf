variable "aws_region" {
  description = "AWS region for demo deployment"
  type        = string
  default     = "us-west-2"
}

variable "instance_type" {
  description = "EC2 instance type for demo (t3.medium provides 4 GB RAM for the full Sirius stack)"
  type        = string
  default     = "t3.medium"
}

variable "root_volume_size" {
  description = "Root EBS volume size in GB"
  type        = number
  default     = 30
}

variable "vpc_id" {
  description = "VPC ID where demo will be deployed (REQUIRED)"
  type        = string
}

variable "subnet_id" {
  description = "Public subnet ID for demo instance (REQUIRED)"
  type        = string
}

variable "demo_domain" {
  description = "Public HTTPS domain served by Caddy for the demo instance"
  type        = string
  default     = "scan.opensecurity.com"
}

variable "allowed_cidrs" {
  description = "CIDR blocks allowed to access demo HTTP/HTTPS ports 80 and 443"
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "image_tag" {
  description = "GHCR image tag to deploy (e.g. 'latest', 'v1.3.0')"
  type        = string
  default     = "latest"
}

variable "initial_admin_password_parameter_name" {
  description = "SSM Parameter Store name containing the fixed admin password for the demo UI"
  type        = string
  default     = "/sirius/demo/initial-admin-password"
}

variable "public_key" {
  description = "Public SSH key for demo instance access (leave empty to disable SSH; use SSM Session Manager)"
  type        = string
  default     = ""
}

variable "ssh_allowed_cidrs" {
  description = "Explicit CIDR blocks allowed for SSH access (port 22 remains closed unless non-empty; 0.0.0.0/0 is rejected)"
  type        = list(string)
  default     = []

  validation {
    condition     = !contains(var.ssh_allowed_cidrs, "0.0.0.0/0")
    error_message = "ssh_allowed_cidrs must not include 0.0.0.0/0; restrict SSH to specific operator CIDRs or use AWS SSM Session Manager."
  }
}

variable "common_tags" {
  description = "Common tags applied to all resources"
  type        = map(string)
  default = {
    Project     = "SiriusDemo"
    Environment = "demo"
    ManagedBy   = "Terraform"
    Owner       = "OpenSecurity"
    TTL         = "Demo"
  }
}
