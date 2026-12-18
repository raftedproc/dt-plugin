mock_provider "aws" {
  mock_data "aws_ami" {
    defaults = {
      id = "ami-0123456789abcdef0"
    }
  }

  mock_data "aws_vpc" {
    defaults = {
      id = "vpc-0123456789abcdef0"
    }
  }

  mock_data "aws_subnet" {
    defaults = {
      id                = "subnet-0123456789abcdef0"
      availability_zone = "us-east-1c"
    }
  }
}

variables {
  ssh_cidrs = ["203.0.113.10/32"]
  key_name  = "test-key"
}

run "demo_shape_has_three_nodes_and_its_own_cluster" {
  command = apply

  assert {
    condition     = toset(keys(output.private_ips_by_role)) == toset(["client", "replica", "source"])
    error_message = "the demo shape must have exactly source, replica and client"
  }

  assert {
    condition     = output.cluster == "htap-demo"
    error_message = "the demo stand must carry its own cluster name, never a benchmark one"
  }

  assert {
    condition     = output.ansible_inventory.all.vars.cluster == "htap-demo"
    error_message = "the inventory must carry the demo cluster name"
  }
}

run "only_the_database_nodes_get_the_dataset_instance_profile" {
  command = apply

  variables {
    iam_instance_profile = "htap-demo-data-node"
  }

  assert {
    condition     = module.cluster.iam_instance_profiles["src"] == "htap-demo-data-node" && module.cluster.iam_instance_profiles["rep"] == "htap-demo-data-node"
    error_message = "the source and replica nodes must use the instance profile of envs/demo-data"
  }

  assert {
    condition     = module.cluster.iam_instance_profiles["cli"] == null
    error_message = "the client node runs Grafana and must not reach the dataset bucket"
  }
}

run "no_instance_profile_unless_given" {
  command = apply

  assert {
    condition     = alltrue([for key, profile in module.cluster.iam_instance_profiles : profile == null])
    error_message = "without iam_instance_profile no node may get one"
  }
}

run "grafana_is_closed_by_default" {
  command = apply

  assert {
    condition     = length(aws_vpc_security_group_ingress_rule.grafana) == 0
    error_message = "without grafana_cidrs no Grafana rule may exist"
  }
}

run "grafana_group_is_on_the_client_node_only" {
  command = apply

  variables {
    grafana_cidrs = ["198.51.100.7/32"]
  }

  assert {
    condition     = alltrue([for rule in aws_vpc_security_group_ingress_rule.grafana : rule.security_group_id == aws_security_group.grafana.id])
    error_message = "the Grafana rule must live in the Grafana group, not in the group shared by every node"
  }

  assert {
    condition     = aws_security_group.grafana.id != module.cluster.security_group_id
    error_message = "the Grafana group must be a group of its own"
  }

  assert {
    condition     = module.cluster.security_group_ids["cli"] == toset([module.cluster.security_group_id, aws_security_group.grafana.id])
    error_message = "the client node must be in the shared group and in the Grafana group"
  }

  assert {
    condition     = alltrue([for key in ["src", "rep"] : module.cluster.security_group_ids[key] == toset([module.cluster.security_group_id])])
    error_message = "the source and replica nodes must not be in the Grafana group"
  }
}

run "grafana_opens_only_to_the_named_addresses" {
  command = apply

  variables {
    grafana_cidrs = ["198.51.100.7/32", "203.0.113.0/24"]
  }

  assert {
    condition     = length(aws_vpc_security_group_ingress_rule.grafana) == 2
    error_message = "one Grafana rule per named CIDR"
  }

  assert {
    condition     = alltrue([for rule in aws_vpc_security_group_ingress_rule.grafana : rule.from_port == 3000 && rule.to_port == 3000 && rule.ip_protocol == "tcp"])
    error_message = "the Grafana rule must open tcp/3000 only"
  }

  assert {
    condition     = length(output.grafana_url) == 1
    error_message = "the Grafana address must point at the client node only"
  }
}

run "world_open_grafana_is_rejected" {
  command = plan

  variables {
    grafana_cidrs = ["0.0.0.0/0"]
  }

  expect_failures = [var.grafana_cidrs]
}

run "volume_override_replaces_iops_and_throughput" {
  command = apply

  variables {
    volume_overrides = { rep = { volume_iops = 12000, volume_throughput = 1000 } }
  }

  assert {
    condition     = output.nodes["rep"].volume_iops == 12000 && output.nodes["rep"].volume_throughput == 1000
    error_message = "the replica root volume must take the overridden IOPS and throughput"
  }

  assert {
    condition     = output.nodes["src"].volume_iops == 3000 && output.nodes["src"].volume_throughput == 500
    error_message = "nodes without an override keep the shape volume"
  }
}

run "volume_override_throughput_above_a_quarter_of_iops_is_rejected" {
  command = plan

  variables {
    volume_overrides = { rep = { volume_iops = 3000, volume_throughput = 1000 } }
  }

  expect_failures = [var.volume_overrides]
}

run "volume_override_of_unknown_node_is_rejected" {
  command = plan

  variables {
    volume_overrides = { nope = { volume_iops = 12000, volume_throughput = 500 } }
  }

  expect_failures = [var.volume_overrides]
}

run "instance_type_override_of_the_other_architecture_is_rejected" {
  command = plan

  variables {
    instance_type_overrides = { src = "m7i.24xlarge" }
  }

  expect_failures = [var.instance_type_overrides]
}

run "cluster_tag_in_extra_tags_is_rejected" {
  command = plan

  variables {
    tags = { cluster = "another-stand" }
  }

  expect_failures = [var.tags]
}

run "lifetime_timer_is_on_without_stand_sh" {
  command = apply

  assert {
    condition     = can(regex("shutdown -P \\+840 ", module.cluster.backstop_user_data))
    error_message = "a plan made without stand.sh must still carry the power-off backstop"
  }
}

run "lifetime_timer_is_written_to_user_data" {
  command = apply

  variables {
    max_lifetime_minutes = 360
  }

  assert {
    condition     = can(regex("shutdown -P \\+360 ", module.cluster.backstop_user_data))
    error_message = "the demo nodes must carry the power-off backstop"
  }
}

run "world_open_ssh_is_rejected" {
  command = plan

  variables {
    ssh_cidrs = ["0.0.0.0/0"]
  }

  expect_failures = [var.ssh_cidrs]
}

run "world_open_ssh_split_in_halves_is_rejected" {
  command = plan

  variables {
    ssh_cidrs = ["0.0.0.0/1", "128.0.0.0/1"]
  }

  expect_failures = [var.ssh_cidrs]
}
