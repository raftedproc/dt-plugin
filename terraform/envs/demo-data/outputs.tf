output "cluster" {
  description = "Value of the cluster tag on every resource of the dataset store."
  value       = var.cluster
}

output "bucket" {
  description = "Bucket that holds the saved demo datasets."
  value       = aws_s3_bucket.data.bucket
}

output "prefix" {
  description = "Key prefix of the datasets inside the bucket."
  value       = var.prefix
}

output "region" {
  description = "Region of the bucket."
  value       = var.region
}

output "instance_profile" {
  description = "Instance profile for the demo nodes (iam_instance_profile of envs/demo)."
  value       = aws_iam_instance_profile.node.name
}
