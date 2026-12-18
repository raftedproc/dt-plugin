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

run "default_shape_has_three_nodes_and_no_proxy" {
  command = apply

  assert {
    condition     = toset(keys(output.private_ips_by_role)) == toset(["client", "replica", "source"])
    error_message = "the default shape must have exactly source, replica and client"
  }

  assert {
    condition     = !contains(keys(output.ansible_inventory.all.children), "proxy")
    error_message = "the proxy group must not exist while enable_proxy is false"
  }
}

run "enable_proxy_adds_the_proxy_node_and_group" {
  command = apply

  variables {
    enable_proxy = true
  }

  assert {
    condition     = toset(keys(output.private_ips_by_role)) == toset(["client", "proxy", "replica", "source"])
    error_message = "enable_proxy must add the proxy node"
  }

  assert {
    condition     = contains(keys(output.ansible_inventory.all.children), "proxy")
    error_message = "the inventory must carry the proxy group"
  }
}

run "world_open_ssh_is_rejected" {
  command = plan

  variables {
    ssh_cidrs = ["0.0.0.0/0"]
  }

  expect_failures = [var.ssh_cidrs]
}

run "ssh_cidrs_is_required" {
  command = plan

  variables {
    ssh_cidrs = []
  }

  expect_failures = [var.ssh_cidrs]
}

run "instance_type_override_replaces_one_node" {
  command = apply

  variables {
    instance_type_overrides = { src = "m7i.24xlarge" }
  }

  assert {
    condition     = output.private_ips_by_role != null
    error_message = "the override must still plan and apply"
  }
}

run "volume_override_replaces_iops_and_throughput" {
  command = apply

  variables {
    volume_overrides = { src = { volume_iops = 12000, volume_throughput = 500 } }
  }

  assert {
    condition     = output.nodes["src"].volume_iops == 12000 && output.nodes["src"].volume_throughput == 500
    error_message = "the source root volume must take the overridden IOPS and throughput"
  }

  assert {
    condition     = output.nodes["rep"].volume_iops == 16000
    error_message = "nodes without an override keep the shape volume"
  }
}

run "volume_override_of_unknown_node_is_rejected" {
  command = plan

  variables {
    volume_overrides = { nope = { volume_iops = 12000, volume_throughput = 500 } }
  }

  expect_failures = [var.volume_overrides]
}

run "override_of_unknown_node_is_rejected" {
  command = plan

  variables {
    instance_type_overrides = { nope = "m7i.24xlarge" }
  }

  expect_failures = [var.instance_type_overrides]
}

run "lifetime_timer_is_written_to_user_data" {
  command = apply

  variables {
    max_lifetime_minutes = 600
  }

  assert {
    condition     = can(regex("shutdown -P \\+600 ", module.cluster.backstop_user_data))
    error_message = "the user data of every node must carry the power-off backstop"
  }
}

run "negative_lifetime_is_rejected" {
  command = plan

  variables {
    max_lifetime_minutes = -5
  }

  expect_failures = [var.max_lifetime_minutes]
}
