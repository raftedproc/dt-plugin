# Ideas that were measured and not adopted

Ideas for the DT apply speed that were tried, measured or priced and then left out. Each entry keeps the measurement, the reason and what would bring it back. What the branch does adopt, and the list of measured bottlenecks, is in `docs/dt-apply-speed-changes.md` (section Bottlenecks and leads).

## Delete replaced rows by DuckDB row id instead of scanning the table

### Summary

Each flush first deletes the old version of every changed key, then inserts the new version. The delete is a SQL semi-join that scans the whole table. The idea: keep a map from key to DuckDB row id inside the plugin and delete those rows through DuckDB's storage API, so no scan happens.

- Not merged.
- The measured gain is small. In one paced-replay run (a stored backlog released at a fixed rate with `duckdb_cdc_reader_max_tps`; r7a.2xlarge replica, 8 cores, 8 tables of 10M rows) the sustained apply rate was about 58.0k transactions per second with the SQL delete and about 56.9k with the row id delete, inside one-run noise.
- The reason is measured: on these tables the delete is only about a third of the DuckDB part of a flush, and the commit is the largest part.

### The problem

The replicated tables have no index. Each flush runs, per table, `DELETE FROM t WHERE pk IN (SELECT pk FROM stage)`. DuckDB answers it with a scan of the whole table, deleted rows included. Deleted rows are removed only by a full checkpoint (one that runs with no older snapshot and no other open write transaction) or by compaction (a copy of the table without them, swapped in), so between those the tables grow beyond their live size.

- Row counts including deleted rows were 10.4M to 14.2M per table for 10M live rows (8 tables, no queries).
- Without queries, at the ceiling (r7a.2xlarge replica, fast disk, a paced step that offered 90k tx/s, 62.9k applied) the server used about 362 % of 800 % CPU (mean of one-second samples over 60 s), no thread at 100 %, disk utilisation 18-19 %. So the limit is the ordered apply path, not total CPU.
- In the applier, flushing took about 40-50 % of the time and committing about 25-40 % (replay steps of 60k to 90k tx/s).
- CPU per applied transaction was about 58 µs at the ceiling against about 31 µs in a drain onto fresh tables (same r7a.2xlarge replica, 8 tables of 10M rows).

### Options and measurements

(a) Key to row id map in the plugin, delete through the table delete call. Chosen for the prototype: the only option that removes the scan. Memory about 2 to 2.7 GB for 80M keys (estimate from the design).

(b) A DuckDB ART index (a real PRIMARY KEY). In a standalone test (10M-row table, 18k keys per flush) the delete took 15 ms with the key and 13 ms without; insert became 4-5 times slower (29 against 6 ms). The delete still walks the table.

(c) SQL `DELETE ... WHERE rowid IN (SELECT ...)`. The delete step went from 109 ms to 87 ms, about 20 % less, and it still needs the row ids.

Component benchmark, standalone DuckDB 2.0.1, 8 tables of 10M rows with about 2.6M deleted rows each, a flush of about 22.9k keys per table, 8 threads, mean of 4 flushes:

| variant | DELETE (8 tables) | INSERT | COMMIT | process CPU |
|---|---|---|---|---|
| SQL semi-join DELETE | 109 ms | 66 ms | 149 ms | 834 ms |
| SQL `DELETE WHERE rowid IN (SELECT ...)` | 87 ms | 62 ms | 151 ms | 687 ms |

In a direct C++ test with the same tables and flush size, DuckDB's own delete of 183k rows took about 20 ms, but the steps around it (the lock step, the key list, the map lookups) cost about 95 ms, so the delete step ended equal to the semi-join (about 120 against 116 ms), and reading back the new row ids after the commit added about 55 ms. The semi-join scanned 12.6M rows per table in about 14 ms with 8 threads.

Replica test on the r7a.2xlarge replica, paced replay of a backlog, one run, 180 s confirmation at the edge found by 30 s steps:

| delete | applied mean | data age mean / max | longest stop |
|---|---|---|---|
| SQL | 58.0k tx/s | 4.8 / 10.2 s | 4.2 s |
| row id | 56.9k tx/s | 14.2 / 27.0 s | 3.1 s |

Both fell behind at the confirmation rate. With the row id delete: 181.9M rows deleted by row id, 0 fallbacks, 53 map rebuilds (about 1 s each, on the applier), 80.0M keys at the end; table hashes matched the source after the run.

### Why the gain is bounded

- The commit is the largest part of the flush (149-151 ms against 109 ms for the delete), and the row id path does not change it.
- The delete is about a third of the DuckDB part; removing all of it would shorten that part by at most a third.
- Random keys touch almost every vector of the table, so the per-vector delete work stays even without a scan.
- The work around the delete costs about as much as the scan it replaces at 10M rows per table.

### What would make it worth trying again

- The delete share of the flush well above a third: larger tables, more deleted rows, or a flush where the commit is small.
- Fewer vectors touched per delete: keys close together in row id order, or far fewer keys per flush relative to table size.
- The flush still being what limits the replica.
- A standalone check on a table of hundreds of millions of rows that the map-based delete stays flat while the SQL delete grows.
- A clear gain in sustained applied rate in repeated runs, not inside one-run noise.

### Risks

- A wrong row id is a silent wrong delete. Stale maps are the main risk, and no single check catches every case.
- It uses DuckDB internal C++ interfaces (table delete, fetch, next row id, row group layout) that change between versions. The argument that row ids cannot move during a flush rests on reading one DuckDB version.
- 2 to 2.7 GB for 80M keys competes with DuckDB's memory limit.
- Another writer, or any outside change to the tables, silently invalidates the map unless a check catches it.
- Compaction swaps and restarts force rebuilds on the applier, which stop it.

## Combine DuckDB write-ahead log delete records

Measured on a prototype, not adopted. The patch and its programs are kept in `mysql-test/duckdb/speed-bench/` (`wal-combine-delete-records.patch`, `walbench.cc`, `walreplay.cc`).

DuckDB 2.0.1 writes one log record for every 2,048-row vector that holds a deleted row, each with its own serializer, memory stream and checksum. The patch collects the row ids of consecutive delete entries of the same table into one record of up to 2,048 ids and writes it when it is full, when the table or the record kind changes, and at the end of the commit (three files, about 30 lines). The log format does not change: replay already deletes every row id of a chunk, so patched and unpatched DuckDB read each other's logs.

Standalone DuckDB 2.0.1 (`walbench.cc`): one 10M-row table, eight transactions that each delete 23,000 scattered keys and insert nothing, the commit of each timed alone, three runs of each build.

| | Commit | Log bytes of one commit |
|---|---|---|
| Unpatched | 34.3 to 35.9 ms | 408.8 KB |
| Patched | 22.0 to 22.9 ms | 181.6 KB |

`walreplay.cc` kills the process before a checkpoint and reopens the database: row counts and sums were equal for all four combinations of patched and unpatched writer and reader. On the replica the backlog drain onto fresh 200,000-row tables did not change (214,103 against 215,106 tx/s, median of five), because those tables have only about a hundred vectors each.

Why not adopted: it is a local patch to a pinned third-party tree, and the gain appears only on large tables with scattered deletes; it was not shown on the replica itself.

How to bring it back: send it to DuckDB as a pull request and take it with a version bump, or apply it at build time with an idempotent `patch --forward` step behind an option. Before either, measure it on a replica with tables of 10M rows or more under a live load.

## Smaller ideas that were dropped

- **Leaner scan in the plugin.** Scan only the key column through DuckDB's scan interface and test each value against a bitmap. Estimated DELETE CPU 64 to about 30 ms per 12.5M-row table, not measured. Rejected with the row id map: it deletes by row id through internal interfaces, and a wrong row id is a silent wrong delete.
- **Skip the DELETE for insert-only keys** (`duckdb_cdc_skip_insert_deletes`). On an insert-only stream CPU per transaction fell 6.0 to 5.5 µs, and 3.0 to 2.7 µs on the final code, with the rate inside the noise; no effect on the 4-row-change mix. It needs a switch for catch-up after an initial copy that overlaps the stream. Removed: no throughput gain for added risk. Worth another look for insert-heavy tables when the applier is no longer the limit.
- **Drop stage tables on another thread.** No measurable effect on the 4-row-change mix (sysbench `oltp_read_write` with selects off) or the insert stream. Obsolete now that the native path writes no stage tables.
- **Decode on the injection workers** (the second half of overlapping decode with injection). Drain 257,438 to 256,918 tx/s and 7.1 to 7.7 µs of CPU per transaction (medians of 5): the hand-off, a second pass for validation and the wait for the slowest worker cancel the saving. Could change with a source fast enough that the applier limits again, or with `Prepare` and the per-table checks moved into the workers too.
- **CRC32C for the spool checksum.** About twice the zlib CRC32 speed in the microbenchmark, but the checksum is not the limit (the zlib switch showed no effect on drain or live), and it changes the spool format, which needs a migration of existing spools.
- **Early spool group flush.** Sync and publish a group as soon as the previous sync finished, instead of waiting for `duckdb_cdc_spool_group_timeout_ms` (default 1000 ms). Lowers data age at low load only, and changes what the setting means. Not measured.
- **Tables of a flush in reverse alphabetical order.** Cut the time the applier lost to a checkpoint in two of three runs of a standalone test; the commit still waited. Evidence thin, not measured on a replica.
- **Spread the merge of a flush over several connections** (`DUCKDB_DT_MERGE_WORKERS`). The merge per flush went from 53.1 to 191.6 ms over three interleaved pairs: four connections, each with its own sixteen-thread pool, contend for writes to one database, while the microbenchmark that promised 3.2 times ran bare DELETEs with one thread per connection. It also splits the one transaction of a flush, so a failure between tables leaves a target that a restart cannot reconcile with the spool. Removed.
- **Keep the staged keys of a table in one buffer** instead of one string per row. Faster only in a local microtest with keys longer than 15 bytes (shorter keys need no allocation); on the AWS drain with integer keys +1.7 %, inside the noise. Removed.
- **Start the stage chunk larger** than 128 rows. 512 and 2048 rows were not faster; only the number of allocations changed. Removed.
- **Seed the pending counters from the spool index at startup** instead of reading the backlog. Reverted: `PendingBytes(checkpoint, 0)` returns zero for a zero budget, so the seeded bytes were always zero, and the seed was dropped only when the applied sequence reached its end, so applying all records but the last still published the whole backlog as pending. A follow-up that fixed the units and skipped service records stopped its head scan at the first non-zero timestamp, which is not the oldest one, and its 64-record tail window could miss the last commit. The startup scan is exact and stays until a decay that is exact too.
- **Publish the spool figures from mirrors, without waiting for an append.** Reverted: the premise did not hold, since `AppendBatch` holds the spool mutex only around the reads before the write and the splice after it, and the group fsync runs under the append mutex alone, so the status readers never waited for a sync. The mirrors were also never seeded at startup, so after a restart on a drained spool the spool status variables read zero.

## Ideas that cost something

Each would trade durability, freshness, read speed or consistency for speed. Measured in standalone DuckDB tests unless stated.

| Idea | Measured or expected effect | Price |
|---|---|---|
| `NO_WAL_WRITES` for the replicated tables: the spool is the log | Commit of one 10M-row table with 23,000 changed keys (delete plus insert, files on tmpfs) 16.7 to 2.9 ms; half the bytes written | After a crash the database is at the last checkpoint and replays from the spool. Spool discard must follow the checkpointed position, a replicated DDL must force a checkpoint first, and user tables in the same file lose durability. Whether a concurrent checkpoint always holds a matching position is unverified |
| Larger flushes | 7.7 to 0.74 µs per key from 3,000 to 92,000 keys per table | Data is staler |
| Bulk append path: flushes of at least one row group per table, or a smaller `ROW_GROUP_SIZE` | Log 18.8 MB to 1.78 MB; cost moves from the commit into the insert; lighter checkpoints | Needs large flushes, or more and smaller row groups for readers |
| Several DuckDB files, one applier each | Commits, syncs and checkpoints in parallel (expected) | No transaction across files: readers can see one table ahead of another |
| Do not sync the spool; refetch from the source after a crash | The reader never waits for a sync (expected) | The source must keep its binlog since the last synced point; start-up must treat the first bad record as the end of the spool |
| Compress spool groups (LZ4 or zstd) | Fewer spool bytes on a slow disk (expected) | CPU on the reader and the applier; a loss on a fast disk |
| Apply deletes only at compaction; readers see main plus a delta | Flush cost proportional to the batch (expected) | Every read pays an anti-join; SQL Server reports 4.7 s to 16.8 s on a 180M-row scan with 2M buffered keys ([Larson et al., VLDB 2015](https://www.vldb.org/pvldb/vol8/p1740-Larson.pdf)) |

## Related work

- AliSQL DuckDB replica (insert-only skip of the delete, alternating concurrent and full checkpoints): https://github.com/alibaba/AliSQL/blob/master/wiki/duckdb/duckdb-en.md
- Alibaba on AliSQL binlog replay into DuckDB (~300,000 rows/s, hardware not given): https://www.alibabacloud.com/blog/603217
- pg_duckpipe benchmark report (the commit is the largest flush phase): https://github.com/relytcloud/pg_duckpipe/blob/main/benchmark/suite/results/report.md
- DuckDB PR #25988, inserts and deletes while a checkpoint writes their table: https://github.com/duckdb/duckdb/pull/25988
- DuckDB PR #23631, log group commit: https://github.com/duckdb/duckdb/pull/23631
- DuckDB issue #28825, a commit that skips the log during an automatic checkpoint: https://github.com/duckdb/duckdb/issues/28825
