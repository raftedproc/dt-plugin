cluster = "htap-cdc-pr17"

region = "us-east-1"
az     = "us-east-1c"

ami_id = "ami-0b9493369813fed42"

nodes = {
  src = {
    role              = "source"
    instance_type     = "m7i.2xlarge"
    volume_size       = 200
    volume_iops       = 3000
    volume_throughput = 125
  }
  rep = {
    role              = "replica"
    instance_type     = "m7i.2xlarge"
    volume_size       = 200
    volume_iops       = 3000
    volume_throughput = 125
  }
  cli = {
    role              = "client"
    instance_type     = "m7i.xlarge"
    volume_size       = 40
    volume_iops       = 3000
    volume_throughput = 125
  }
}
