output "instance_id" {
  description = "ID of the EC2 instance"
  value       = aws_instance.web.id
}

output "public_ip" {
  description = "Public IP of the EC2 instance - goes into ansible/inventory.ini"
  value       = aws_instance.web.public_ip
}

output "ssh_command" {
  description = "Command to SSH into the instance"
  value       = "ssh -i ~/.ssh/ansible-nginx-ec2 ubuntu@${aws_instance.web.public_ip}"
}

output "website_url" {
  description = "URL of the deployed site"
  value       = "http://${aws_instance.web.public_ip}"
}
