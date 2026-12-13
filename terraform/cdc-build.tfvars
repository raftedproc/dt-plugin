cluster = "htap-cdcbuild"

region = "us-east-1"
az     = "us-east-1c"

ami_id = "ami-0b9493369813fed42"

nodes = {
  build = {
    role              = "build"
    instance_type     = "c7i.8xlarge"
    volume_size       = 300
    volume_iops       = 6000
    volume_throughput = 500
  }
}
