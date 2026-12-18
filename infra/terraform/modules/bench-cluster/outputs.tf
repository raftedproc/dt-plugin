locals {
  node_details = {
    for key, instance in aws_instance.node : key => {
      name              = instance.tags["Name"]
      role              = var.nodes[key].role
      instance_type     = instance.instance_type
      instance_id       = instance.id
      public_ip         = instance.public_ip
      private_ip        = instance.private_ip
      availability_zone = instance.availability_zone
      volume_iops       = instance.root_block_device[0].iops
      volume_throughput = instance.root_block_device[0].throughput
    }
  }
}

output "nodes" {
  description = "Per-node details keyed by node name: role, public and private IP, instance id."
  value       = local.node_details
}

output "public_ip" {
  description = "Public IP per node name."
  value       = { for key, node in local.node_details : key => node.public_ip }
}

output "private_ip" {
  description = "Private IP per node name."
  value       = { for key, node in local.node_details : key => node.private_ip }
}

output "instance_id" {
  description = "Instance id per node name."
  value       = { for key, node in local.node_details : key => node.instance_id }
}

output "public_ip_by_role" {
  description = "Public IP per role. Roles are unique across the cluster by validation."
  value       = { for key, node in local.node_details : node.role => node.public_ip }
}

output "private_ip_by_role" {
  description = "Private IP per role."
  value       = { for key, node in local.node_details : node.role => node.private_ip }
}

output "instance_id_by_role" {
  description = "Instance id per role."
  value       = { for key, node in local.node_details : node.role => node.instance_id }
}

output "security_group_id" {
  description = "Id of the shared security group."
  value       = aws_security_group.cluster.id
}

output "security_group_ids" {
  description = "Security group ids per node name: the shared group plus the extra groups of that node."
  value       = { for key, instance in aws_instance.node : key => instance.vpc_security_group_ids }
}

output "vpc_id" {
  description = "Id of the VPC the stand runs in."
  value       = local.vpc_id
}

output "backstop_user_data" {
  description = "User data given to every node (the power-off backstop), null when no lifetime is set."
  value       = local.backstop_user_data
}

output "iam_instance_profiles" {
  description = "IAM instance profile per node name; null where none is attached."
  value       = local.node_instance_profile
}
