locals {
  inventory_hosts = {
    for key, node in module.cluster.nodes : key => merge(
      {
        ansible_host = node.public_ip != "" ? node.public_ip : node.private_ip
        private_ip   = node.private_ip
        instance_id  = node.instance_id
        role         = node.role
      },
      var.ansible_ssh_private_key_file != null ? {
        ansible_ssh_private_key_file = var.ansible_ssh_private_key_file
      } : {},
    )
  }

  inventory_roles = distinct([for node in values(module.cluster.nodes) : node.role])

  ansible_inventory = {
    all = {
      vars = merge(
        {
          cluster      = var.cluster
          region       = var.region
          az           = var.az
          ansible_user = var.ansible_user
        },
        var.ansible_ssh_private_key_file != null ? {
          ansible_ssh_private_key_file = var.ansible_ssh_private_key_file
        } : {},
      )
      children = {
        for role in local.inventory_roles : role => {
          hosts = {
            for key, host in local.inventory_hosts : key => host if module.cluster.nodes[key].role == role
          }
        }
      }
    }
  }
}

output "cluster" {
  description = "Cluster name (also the tag on every resource)."
  value       = var.cluster
}

output "workspace" {
  description = "Terraform workspace that owns the state of this stand."
  value       = terraform.workspace
}

output "nodes" {
  description = "Per-node details keyed by node name: role, public/private IP, instance id."
  value       = module.cluster.nodes
}

output "public_ips_by_role" {
  description = "Public IP per role (source, replica, client, build, bench)."
  value       = module.cluster.public_ip_by_role
}

output "private_ips_by_role" {
  description = "Private IP per role."
  value       = module.cluster.private_ip_by_role
}

output "instance_ids_by_role" {
  description = "Instance id per role."
  value       = module.cluster.instance_id_by_role
}

output "ansible_inventory" {
  description = "Ansible inventory as an object. Use: terraform output -json ansible_inventory"
  value       = local.ansible_inventory
}

output "ansible_hosts_yml" {
  description = "Ready-to-use Ansible YAML inventory. Use: terraform output -raw ansible_hosts_yml > hosts.yml"
  value       = yamlencode(local.ansible_inventory)
}

output "grafana_url" {
  description = "Grafana on the public address of the client node; reachable only from grafana_cidrs, otherwise through the SSH tunnel."
  value       = { for key in local.grafana_host_keys : key => "http://${module.cluster.nodes[key].public_ip}:${var.grafana_port}/" }
}

output "grafana_cidrs" {
  description = "Addresses that may open Grafana directly."
  value       = var.grafana_cidrs
}
