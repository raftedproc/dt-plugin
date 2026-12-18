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

run "shape_has_one_node" {
  command = apply

  assert {
    condition     = keys(output.private_ips_by_role) == ["build"]
    error_message = "the shape must have exactly one node with the role build"
  }

  assert {
    condition     = keys(output.ansible_inventory.all.children) == ["build"]
    error_message = "the inventory must carry the build group only"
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

run "node_of_the_other_architecture_is_rejected" {
  command = plan

  variables {
    nodes = {
      build = {
        role              = "build"
        instance_type     = "c7g.8xlarge"
        volume_size       = 200
        volume_iops       = 3000
        volume_throughput = 125
      }
    }
  }

  expect_failures = [var.nodes]
}

run "cluster_tag_in_extra_tags_is_rejected" {
  command = plan

  variables {
    tags = { cluster = "another-stand" }
  }

  expect_failures = [var.tags]
}
