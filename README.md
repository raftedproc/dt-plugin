# cdc-bench-infra

Infrastructure and measurement scripts for the DuckDB CDC replication work (`fancy-duckdb-engine`, branch `cdc-apply-speed`).

- `terraform/`: AWS clusters (source, replica, client) from `main.tf` and the `cdc-*.tfvars` shapes. Always set `TF_WORKSPACE`; `.terraform/environment` is not reliable.
- `deploy/`: bash scripts that install MariaDB, the CDC plugin and ProxySQL, load data and switch CDC on.
- `measure/`: load runners, samplers (threads, disk, gdb), lag and analysis scripts from the HTAP and `duckdb_max_threads` runs.
- `docs/`: the AWS measurement plan.

Not included: Terraform state, plans, logs, `secrets.env`, `*.cnf` (the CDC source password), host lists. Scripts were copied as they were used; they are not re-tested as a set.
