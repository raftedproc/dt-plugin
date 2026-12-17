#!/usr/bin/env python3
import argparse
import sys

CHUNK = 64 * 1024 * 1024


class CountingReader:
    def __init__(self, raw):
        self.raw = raw
        self.count = 0

    def read(self, size=-1):
        data = self.raw.read(size)
        self.count += len(data)
        return data


def parse():
    parser = argparse.ArgumentParser(description="Stream demo dataset parts to and from S3.")
    parser.add_argument("--bucket", required=True)
    parser.add_argument("--region", required=True)
    parser.add_argument("--prefix", required=True)
    parser.add_argument("command", choices=["put", "get", "exists", "prune", "du"])
    parser.add_argument("key")
    parser.add_argument("keep", nargs="*")
    args = parser.parse_args()
    if "/" in args.prefix or not args.prefix:
        parser.error("prefix must be one plain path segment")
    if not args.key.startswith(args.prefix + "/") or ".." in args.key.split("/"):
        parser.error("key %s is outside the prefix %s/" % (args.key, args.prefix))
    if args.command == "prune" and not args.keep:
        parser.error("prune needs the stamps to keep")
    return args


def main():
    args = parse()
    import boto3
    from boto3.s3.transfer import TransferConfig

    s3 = boto3.client("s3", region_name=args.region)
    config = TransferConfig(multipart_threshold=CHUNK, multipart_chunksize=CHUNK, max_concurrency=8)
    if args.command == "put":
        reader = CountingReader(sys.stdin.buffer)
        s3.upload_fileobj(reader, args.bucket, args.key, Config=config)
        print(reader.count)
    elif args.command == "get":
        s3.download_fileobj(args.bucket, args.key, sys.stdout.buffer, Config=config)
        sys.stdout.buffer.flush()
    elif args.command == "exists":
        try:
            listing = s3.list_objects_v2(Bucket=args.bucket, Prefix=args.key, MaxKeys=1)
        except s3.exceptions.ClientError as error:
            sys.stderr.write("cannot check %s: %s\n" % (args.key, error))
            sys.exit(2)
        if not any(item["Key"] == args.key for item in listing.get("Contents", [])):
            sys.exit(1)
    else:
        base = args.key.rstrip("/") + "/"
        total = 0
        doomed = []
        for page in s3.get_paginator("list_objects_v2").paginate(Bucket=args.bucket, Prefix=base):
            for item in page.get("Contents", []):
                rest = item["Key"][len(base):]
                stamp = rest.split("/", 1)[0]
                if args.command == "du":
                    total += item["Size"]
                elif "/" in rest and stamp not in args.keep:
                    doomed.append(item["Key"])
        if args.command == "du":
            print(total)
            return
        for start in range(0, len(doomed), 1000):
            batch = [{"Key": key} for key in doomed[start:start + 1000]]
            result = s3.delete_objects(Bucket=args.bucket, Delete={"Objects": batch, "Quiet": True})
            errors = result.get("Errors", [])
            if errors:
                for error in errors:
                    sys.stderr.write("cannot delete %s: %s %s\n" % (error.get("Key"), error.get("Code"), error.get("Message")))
                sys.exit(1)
        print(len(doomed))


if __name__ == "__main__":
    main()
