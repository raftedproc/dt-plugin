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

  assert {
    condition     = can(regex("shutdown -P \\+840 ", module.cluster.backstop_user_data))
    error_message = "a plan made without stand.sh must still carry the power-off backstop"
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

run "world_open_ssh_split_in_halves_is_rejected" {
  command = plan

  variables {
    ssh_cidrs = ["0.0.0.0/1", "128.0.0.0/1"]
  }

  expect_failures = [var.ssh_cidrs]
}

run "ssh_block_wider_than_16_is_rejected" {
  command = plan

  variables {
    ssh_cidrs = ["203.0.113.10/32", "10.0.0.0/15"]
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
    condition     = output.nodes["src"].instance_type == "m7i.24xlarge"
    error_message = "the source node must take the overridden instance type"
  }

  assert {
    condition     = output.nodes["rep"].instance_type == "r7a.2xlarge"
    error_message = "nodes without an override keep the shape instance type"
  }
}

run "instance_type_override_of_the_other_architecture_is_rejected" {
  command = plan

  variables {
    instance_type_overrides = { src = "m7g.16xlarge" }
  }

  expect_failures = [var.instance_type_overrides]
}

run "node_of_the_other_architecture_is_rejected" {
  command = plan

  variables {
    nodes = {
      src = {
        role              = "source"
        instance_type     = "m7g.16xlarge"
        volume_size       = 200
        volume_iops       = 3000
        volume_throughput = 125
      }
    }
  }

  expect_failures = [var.nodes]
}

run "proxy_of_the_other_architecture_is_rejected" {
  command = plan

  variables {
    enable_proxy        = true
    proxy_instance_type = "m7g.xlarge"
  }

  expect_failures = [var.proxy_instance_type]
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

run "volume_override_throughput_above_a_quarter_of_iops_is_rejected" {
  command = plan

  variables {
    volume_overrides = { rep = { volume_iops = 3000, volume_throughput = 1000 } }
  }

  expect_failures = [var.volume_overrides]
}

run "volume_override_outside_the_gp3_range_is_rejected" {
  command = plan

  variables {
    volume_overrides = { rep = { volume_iops = 20000, volume_throughput = 1000 } }
  }

  expect_failures = [var.volume_overrides]
}

run "volume_override_iops_above_500_per_gib_are_rejected" {
  command = plan

  variables {
    nodes = {
      src = {
        role              = "source"
        instance_type     = "m7i.8xlarge"
        volume_size       = 10
        volume_iops       = 3000
        volume_throughput = 125
      }
    }
    volume_overrides = { src = { volume_iops = 6000, volume_throughput = 125 } }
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

run "override_of_unknown_node_is_rejected" {
  command = plan

  variables {
    instance_type_overrides = { nope = "m7i.24xlarge" }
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
