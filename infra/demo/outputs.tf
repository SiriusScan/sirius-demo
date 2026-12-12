output "instance_id" {
  description = "EC2 instance ID"
  value       = aws_instance.demo.id
}

output "instance_public_ip" {
  description = "Public IP address of demo instance"
  value       = aws_eip.demo.public_ip
}

output "elastic_ip" {
  description = "Elastic IP address (static IP that persists across recreations)"
  value       = aws_eip.demo.public_ip
}

output "instance_public_dns" {
  description = "Public DNS name of demo instance"
  value       = aws_instance.demo.public_dns
}

output "ui_url" {
  description = "HTTPS URL to access SiriusScan UI"
  value       = "https://${var.demo_domain}"
}

output "health_url" {
  description = "HTTPS URL for read-only SiriusScan API health probe"
  value       = "https://${var.demo_domain}/health"
}

output "security_group_id" {
  description = "Security group ID"
  value       = aws_security_group.demo.id
}

output "instance_connect_command" {
  description = "AWS Systems Manager Session Manager command to connect to instance"
  value       = "aws ssm start-session --target ${aws_instance.demo.id} --region ${var.aws_region}"
}

output "ssh_connect_command" {
  description = "SSH command to connect to instance (only when public_key and ssh_allowed_cidrs are both configured)"
  value       = var.public_key != "" && length(var.ssh_allowed_cidrs) > 0 ? "ssh ubuntu@${aws_eip.demo.public_ip}" : "SSH disabled - use SSM Session Manager instead"
}
