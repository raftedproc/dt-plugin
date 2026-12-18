mock_provider "aws" {
  mock_data "aws_vpc" {
    defaults = {
      id = "vpc-0123456789abcdef0"
    }
  }

  mock_data "aws_subnet" {
    defaults = {
      id = "subnet-0123456789abcdef0"
    }
  }
}

variables {
  cluster   = "htap-test"
  az        = "us-east-1c"
  ami_id    = "ami-0123456789abcdef0"
  key_name  = "test-key"
  ssh_cidrs = ["203.0.113.10/32"]

  nodes = {
    src = {
      role              = "source"
      instance_type     = "m7g.2xlarge"
      volume_size       = 200
      volume_iops       = 3000
      volume_throughput = 500
    }
    cli = {
      role              = "client"
      instance_type     = "m7g.xlarge"
      volume_size       = 40
      volume_iops       = 3000
      volume_throughput = 125
    }
  }
}

run "nodes_start_in_the_default_subnet_of_the_zone" {
  command = apply

  assert {
    condition     = data.aws_subnet.default_for_az[0].default_for_az == true
    error_message = "the subnet must be picked by default-for-az, not by its position in a list of every subnet of the zone"
  }

  assert {
    condition     = data.aws_subnet.default_for_az[0].availability_zone == "us-east-1c" && data.aws_subnet.default_for_az[0].vpc_id == "vpc-0123456789abcdef0"
    error_message = "the default subnet must be looked up in var.az of the selected VPC"
  }

  assert {
    condition     = alltrue([for node in aws_instance.node : node.subnet_id == "subnet-0123456789abcdef0"])
    error_message = "every node must start in the default subnet of the zone"
  }

  assert {
    condition     = alltrue([for node in aws_instance.node : node.tags["cluster"] == "htap-test"])
    error_message = "every node must carry the cluster tag"
  }

  assert {
    condition     = alltrue([for ids in values(output.security_group_ids) : ids == toset([output.security_group_id])])
    error_message = "without extra_security_group_ids every node is in the shared group only"
  }
}

run "another_subnet_in_a_later_plan_does_not_move_existing_nodes" {
  command = apply

  variables {
    subnet_id = "subnet-0fedcba9876543210"
  }

  assert {
    condition     = alltrue([for node in aws_instance.node : node.subnet_id == "subnet-0123456789abcdef0"])
    error_message = "a node keeps the subnet it was created in: a new subnet id must never replace it"
  }
}

run "extra_tags_are_merged_and_cannot_displace_the_cluster_tag" {
  command = apply

  variables {
    tags = { purpose = "demo", Name = "other", role = "other" }
  }

  assert {
    condition     = alltrue([for node in aws_instance.node : node.tags["cluster"] == "htap-test" && node.tags["purpose"] == "demo"])
    error_message = "extra tags are added next to the cluster tag"
  }

  assert {
    condition     = aws_instance.node["src"].tags["Name"] == "htap-test-src" && aws_instance.node["src"].tags["role"] == "source"
    error_message = "extra tags must not replace the Name and role tags of a node"
  }

  assert {
    condition     = aws_security_group.cluster.tags["cluster"] == "htap-test"
    error_message = "the security group must carry the cluster tag"
  }
}

run "cluster_tag_in_extra_tags_is_rejected" {
  command = plan

  variables {
    tags = { cluster = "another-stand" }
  }

  expect_failures = [var.tags]
}

run "extra_security_group_goes_to_the_named_node_only" {
  command = apply

  variables {
    extra_security_group_ids = { cli = ["sg-0aaaaaaaaaaaaaaaa"] }
  }

  assert {
    condition     = output.security_group_ids["cli"] == toset([output.security_group_id, "sg-0aaaaaaaaaaaaaaaa"])
    error_message = "the named node must be in the shared group and in its extra group"
  }

  assert {
    condition     = output.security_group_ids["src"] == toset([output.security_group_id])
    error_message = "the other nodes must stay in the shared group only"
  }
}

run "extra_security_group_of_unknown_node_is_rejected" {
  command = plan

  variables {
    extra_security_group_ids = { nope = ["sg-0aaaaaaaaaaaaaaaa"] }
  }

  expect_failures = [var.extra_security_group_ids]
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

run "ssh_block_of_16_is_accepted" {
  command = plan

  variables {
    ssh_cidrs = ["10.20.0.0/16"]
  }

  assert {
    condition     = length(aws_vpc_security_group_ingress_rule.ssh) == 1
    error_message = "a /16 block must get its SSH rule"
  }
}

run "root_throughput_above_a_quarter_of_iops_is_rejected" {
  command = plan

  variables {
    nodes = {
      src = {
        role              = "source"
        instance_type     = "m7g.2xlarge"
        volume_size       = 200
        volume_iops       = 3000
        volume_throughput = 1000
      }
    }
  }

  expect_failures = [var.nodes]
}

run "root_throughput_of_1000_at_4000_iops_is_accepted" {
  command = plan

  variables {
    nodes = {
      src = {
        role              = "source"
        instance_type     = "m7g.2xlarge"
        volume_size       = 200
        volume_iops       = 4000
        volume_throughput = 1000
      }
    }
  }

  assert {
    condition     = aws_instance.node["src"].root_block_device[0].throughput == 1000
    error_message = "1000 MB/s is valid from 4000 IOPS"
  }
}

run "root_iops_above_500_per_gib_are_rejected" {
  command = plan

  variables {
    nodes = {
      src = {
        role              = "source"
        instance_type     = "m7g.2xlarge"
        volume_size       = 10
        volume_iops       = 6000
        volume_throughput = 125
      }
    }
  }

  expect_failures = [var.nodes]
}

run "baseline_iops_fit_a_small_root_volume" {
  command = plan

  variables {
    nodes = {
      src = {
        role              = "source"
        instance_type     = "m7g.2xlarge"
        volume_size       = 4
        volume_iops       = 3000
        volume_throughput = 125
      }
    }
  }

  assert {
    condition     = aws_instance.node["src"].root_block_device[0].iops == 3000
    error_message = "3000 IOPS are the gp3 baseline at any size"
  }
}

run "extra_volume_throughput_above_a_quarter_of_iops_is_rejected" {
  command = plan

  variables {
    extra_volumes = { src = { size = 500, iops = 3000, throughput = 1000 } }
  }

  expect_failures = [var.extra_volumes]
}

run "extra_volume_iops_above_500_per_gib_are_rejected" {
  command = plan

  variables {
    extra_volumes = { src = { size = 10, iops = 16000, throughput = 125 } }
  }

  expect_failures = [var.extra_volumes]
}

run "extra_volume_within_the_gp3_rules_is_accepted" {
  command = apply

  variables {
    extra_volumes = { src = { size = 500, iops = 16000, throughput = 1000 } }
  }

  assert {
    condition     = aws_ebs_volume.extra["src"].iops == 16000 && aws_ebs_volume.extra["src"].throughput == 1000
    error_message = "an extra volume inside the gp3 rules must be created as given"
  }
}
