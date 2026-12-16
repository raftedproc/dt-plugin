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

  mock_data "aws_subnets" {
    defaults = {
      ids = ["subnet-0123456789abcdef0"]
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

run "nodes_get_the_dataset_instance_profile" {
  command = apply

  assert {
    condition     = alltrue([for node in module.cluster.nodes : node.instance_id != ""]) && var.iam_instance_profile == "htap-demo-data-node"
    error_message = "the demo nodes must use the instance profile of envs/demo-data"
  }
}

run "grafana_is_closed_by_default" {
  command = apply

  assert {
    condition     = length(aws_vpc_security_group_ingress_rule.grafana) == 0
    error_message = "without grafana_cidrs no Grafana rule may exist"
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
