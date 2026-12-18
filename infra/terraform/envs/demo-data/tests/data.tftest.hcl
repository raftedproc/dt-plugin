mock_provider "aws" {
  mock_data "aws_caller_identity" {
    defaults = {
      account_id = "123456789012"
    }
  }

  mock_data "aws_partition" {
    defaults = {
      partition = "aws"
    }
  }

  mock_data "aws_iam_policy_document" {
    defaults = {
      json = "{}"
    }
  }
}

run "store_has_a_private_bucket_and_a_node_profile" {
  command = apply

  assert {
    condition     = output.bucket == "htap-demo-data-123456789012"
    error_message = "the bucket name must be the store name plus the account id"
  }

  assert {
    condition     = output.instance_profile == "htap-demo-data-node"
    error_message = "the instance profile name must match iam_instance_profile of envs/demo"
  }

  assert {
    condition = (
      aws_s3_bucket_public_access_block.data.block_public_acls &&
      aws_s3_bucket_public_access_block.data.block_public_policy &&
      aws_s3_bucket_public_access_block.data.ignore_public_acls &&
      aws_s3_bucket_public_access_block.data.restrict_public_buckets
    )
    error_message = "the dataset bucket must block every kind of public access"
  }

  assert {
    condition     = aws_s3_bucket.data.force_destroy == false
    error_message = "terraform destroy must not silently delete a stored dataset"
  }
}

run "overwritten_and_deleted_datasets_stay_recoverable_for_14_days" {
  command = apply

  assert {
    condition     = aws_s3_bucket_versioning.data.versioning_configuration[0].status == "Enabled"
    error_message = "the dataset bucket must keep the previous version of an overwritten or deleted dataset"
  }

  assert {
    condition     = one([for rule in aws_s3_bucket_lifecycle_configuration.data.rule : rule.noncurrent_version_expiration[0].noncurrent_days if rule.id == "expire-noncurrent-versions" && rule.status == "Enabled"]) == 14
    error_message = "previous versions must expire after 14 days"
  }

  assert {
    condition     = one([for rule in aws_s3_bucket_lifecycle_configuration.data.rule : rule.abort_incomplete_multipart_upload[0].days_after_initiation if rule.id == "abort-unfinished-uploads" && rule.status == "Enabled"]) == 2
    error_message = "unfinished multipart uploads must be aborted after 2 days"
  }

  assert {
    condition     = !contains(flatten([for s in data.aws_iam_policy_document.dataset.statement : s.actions]), "s3:DeleteObjectVersion")
    error_message = "the node role must not be able to delete a stored version"
  }
}

run "node_policy_is_limited_to_the_dataset_prefix" {
  command = plan

  assert {
    condition     = one([for s in data.aws_iam_policy_document.dataset.statement : s.resources if s.sid == "ReadWriteDatasets"]) == toset(["arn:aws:s3:::htap-demo-data-123456789012/datasets/*"])
    error_message = "the node role may only touch keys under the dataset prefix"
  }
}

run "foreign_cluster_names_are_rejected" {
  command = plan

  variables {
    cluster = "twin-y-data"
  }

  expect_failures = [var.cluster]
}
