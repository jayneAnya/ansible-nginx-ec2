variable "aws_region" {
  description = "AWS region to deploy into"
  type        = string
  default     = "eu-north-1"
}

variable "instance_type" {
  description = "EC2 instance type (t3.micro is free-tier eligible in eu-north-1)"
  type        = string
  default     = "t3.micro"
}

variable "public_key_path" {
  description = "Path to the SSH public key uploaded as the EC2 key pair"
  type        = string
  default     = "~/.ssh/ansible-nginx-ec2.pub"
}

variable "ssh_allowed_cidr" {
  description = "CIDR allowed to SSH in - your public IP/32"
  type        = string
}
