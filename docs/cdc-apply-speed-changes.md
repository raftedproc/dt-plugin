# CDC replica speed-up: what the branch `cdc-apply-speed` changes

The CDC replica is a MariaDB server with the DuckDB engine that copies a MariaDB source through its binlog. This branch makes it apply changes faster, removes long pauses and stops memory growth. Table contents and durability are unchanged: after a crash each batch is still applied exactly once.

This page is a short overview for people. Details are in the commit messages, the code and the tests (`mysql-test/duckdb/cdc_staged_apply_integration.py`).

## Result

Terms used on this page:

- **Spool**: the replica's local, fsynced copy of the binlog events it received. The applier reads from it.
- **Batch**: a group of source transactions read from the spool together (`duckdb_cdc_batch_bytes`, `duckdb_cdc_batch_timeout_ms`). A **flush** is the one DuckDB transaction that writes one or more batches into the tables together with the **position** (the source binlog position applied so far, one row per stream).
- **Applier**: the CDC apply loop that takes batches in source order and commits each flush (with the pipeline on, the commit runs on its own connection while the next batch is staged). It is the only writer of the replicated tables.
- **Stored backlog, drain**: changes received into the spool while applying is held (`duckdb_cdc_apply_hold`), then released; the time to apply them all gives the drain rate. **Paced replay**: a stored backlog released at a fixed rate with `duckdb_cdc_reader_max_tps`.
- **Data age**: how far the replica trails the source, in whole seconds: the age of the oldest change received but not applied yet, from its binlog timestamp (status `Duckdb_cdc_apply_lag_seconds`).
- **Native path, BINLOG path**: on the native path the plugin decodes row events itself; on the BINLOG path it hands them to the server as Base64 `BINLOG` statements, as the upstream plugin did.
- **Compaction**: a copy of one table without its deleted rows, swapped in for the table. **Online compaction** makes the copy in a background thread, so the applier stops only for the swap.
- **Stream name**: `duckdb_cdc_stream`, the name under which the replica stores its position for one source.
- **4-row-change mix**: sysbench `oltp_read_write` with selects off: per transaction one index update, one non-index update, one delete and one insert.

Measured on AWS in us-east-1 with the 4-row-change mix on 8 tables of 10M rows. Source m7i.8xlarge (m7i.24xlarge, 96 vCPU, for the highest rates), replica r7a.2xlarge (8 cores, 64 GiB) on gp3 with 16000 IOPS and 1000 MB/s; the slow-disk numbers use m7g.2xlarge machines on gp3 with 3000 IOPS and 125 MB/s. The source ran with `sync_binlog=0` and `innodb_flush_log_at_trx_commit=2`; replica durability was not weakened. Most numbers are single runs.

"Before" is the upstream package plugin (built from upstream commit `683be04`, before the engine and CDC plugin were split) with its documented settings (batch 4 MiB, batch timeout 100 ms, spool group 4 MiB, spool 1 GiB, DuckDB checkpoint threshold 256 MiB) or tuned (32 MiB batch and spool group, 8 GiB spool, 2 GiB threshold).

| | before (upstream plugin) | after (this branch) |
|---|---|---|
| Live load the replica keeps up with | ~5.6k tx/s with documented settings, ~10k tuned | ~80k tx/s, the most the 96 vCPU source could deliver (applied 79.7k while the source delivered 80.1k, no queries, 150 s) |
| Data age under live load | grows without bound above those rates | mean 0.4-1.3 s, max 2-4 s without queries; with 4 heavy query streams on an 8 vCPU replica from seconds to minutes (Bottlenecks and leads, item 4) |
| Memory | grows ~6-8 KB per transaction until the server is killed | no leak; DuckDB's block cache grows up to `duckdb_memory_limit`, plus the rows of the flush in progress (see Known limits) |
| Apply capacity on a stored backlog (8-core replica, fast disk) | ~6.1k tx/s with documented settings, ~10.6k tuned | ~120k tx/s (r7a.2xlarge replica, the 4-row-change mix, 3M-transaction backlog, fresh tables, no queries, before the switches of `cdc-experiments.md`); ~52-63k in paced replay on tables full of deleted rows. The switches were measured on another stand (m7g.2xlarge, `oltp_write_only`), see the section on them below |

On the slow disk (125 MB/s) a compaction by plain copy and swap (item 6) stops the applier for 15-30 s per 10M-row table. Online compaction (item 8) cuts the longest pause to ~3 s; one 15 s pause was seen in the first 24 online compactions and none in the 97 after them (see Known limits).

Where the limit is now: the source (~80k tx/s of the 4-row-change mix on 96 vCPU, ~130k of single-update transactions). On the replica, without queries, it is the applier's single ordered flush; with heavy queries it can be the queries' temporary files: when they get large the applier stops for minutes (likely cause; a cap on them helped in one series of 6 runs), see the section Bottlenecks and leads.

### Reading tx/s numbers

A transaction is not a fixed amount of work. A tx/s rate depends on how many rows each transaction changes and on the source machine, so rates from different workloads can't be compared. Only writes reach the replica: a sysbench `oltp_read_write` transaction with selects on has ~18 statements but only 4 row changes in the binlog.

| Workload | Machine | Rate |
|---|---|---|
| 1 UPDATE per transaction | 96 vCPU source | ~130k tx/s, source limit |
| 4-row-change mix (selects off) | same 96 vCPU source | ~80k tx/s, source limit |
| `oltp_read_write` with selects on (the DBTrail mix) | same 96 vCPU source | ~34k tx/s, source limit |
| UPDATE of 10 rows per transaction | 96 vCPU source, 16 vCPU replica, 4 query streams | ~29k tx/s = ~290k row changes/s, the replica fell behind |
| `oltp_read_write` with selects on | 8 vCPU arm source, 3000 IOPS disk | ~1.6k tx/s, source limit |

In the live runs with 1 to 4 row changes per transaction the source was the limit and the replica applied everything. To see the replica's own speed, let a backlog build up and time how fast it drains:
- 8 vCPU arm replica (m7g.2xlarge): ~38-39k tx/s of `oltp_read_write` with selects on. This is a lower bound, since applying waited on the binlog download.
- 8 vCPU x86 replica (r7a.2xlarge), apply held until the backlog was downloaded: ~370k single-update tx/s with 4 query streams running (~544k without queries), and ~108k tx/s of the 4-row-change mix with 4 query streams running (~430k row changes/s).

For the replica, row changes per second is the better measure.

### The DBTrail HTAP benchmark, repeated on the same hardware

The public [DBTrail benchmark](https://github.com/dbtrail/dbtrail/blob/main/docs/benchmarks/htap-mariadb-proxysql.md#5-the-duckdb-engine-replica) puts a DuckDB replica behind ProxySQL 3.1.12: the application writes to the source, three reporting queries (R1, R2, R3) go to the replica. Its replica is MariaDB 11.4 with the DuckDB engine fed by ordinary MariaDB replication, not by a CDC plugin, and it applied only 29-30 tx/s while the reports ran. We repeated it with this branch on the same machines: source and replica m7g.2xlarge (8 vCPU arm), client m7g.xlarge, gp3 3000 IOPS / 125 MB/s, MariaDB 13.2.1 on both, sysbench `oltp_read_write` with selects on, 8 tables of 10M rows, 16 threads, ProxySQL 3.1.12. Each row is one run of 300 s unless stated.

| Setup | Writes, tx/s | App p95 | Replica applied, tx/s | Replica data age, mean / max | Reports R1 / R2 / R3, mean |
|---|---|---|---|---|---|
| Reports on the source InnoDB, no replica (the problem the replica solves) | 398 | 21.3 s | - | - | 147 s / 194 s / did not finish |
| Article: reports on its DuckDB replica (MariaDB 11.4, ordinary replication) | 400 | 12.5 ms | 29-30 | grows without bound | 0.2 / 0.1 / 0.3 s |
| This branch: reports on the replica | 401 | 8.3 ms | 401 | 0.4 / 2 s | 0.1 / 0.1 / 0.3 s |
| This branch: no rate limit, 64 threads, reports on the replica, 1 hour | 1,590 (source CPU 85 %, its limit) | 98 ms (64 threads on a saturated source, not the replica) | 1,590 | 0.4 / 2 s | 0.1 / 0.03 / 0.3 s, 17,343 runs each, 0 errors |

The first row does not use the DuckDB plugin at all. It is slower than the article's same row (p95 16.8 s, reports 72 / 79 / 148 s); the source here runs MariaDB 13.2.1, the article's 10.11. The replica's memory grew from 3.8 to 10.2 GB over the hour: `duckdb_memory()` shows it is DuckDB's cache of table blocks, capped by `duckdb_memory_limit` (16 GiB on this replica).

CH-benCHmark on the same machines (go-tpc, 100 warehouses; TPC-C on the source, the 22 analytical queries sent by ProxySQL to the replica; 300 s, one run each):

| Setup | tpmC | Replica applied, tx/s | Data age, mean / max | Replica CPU | Analytical queries |
|---|---|---|---|---|---|
| 16 TPC-C threads, 2 query streams on the replica | 45,671 | ~1,100 | n/a | ~70 % | all 22 ran; Q15 and Q18 failed, most took 0.1-2 s |
| 16 TPC-C threads, 2 query streams on the source, no replica | 31,704 | - | - | - | only Q1-Q3 finished, 2-5 min each |
| 64 TPC-C threads, 4 query streams on the replica | 57,198 | ~1,700 | 4.9 / 25 s with the default `duckdb_max_threads`, caught up 13 s after the load; the repeat on another cluster fell far behind, see Bottlenecks and leads, item 4 | ~85 % | all 22 ran; Q2, Q10, Q18, Q21 failed |
| 64 TPC-C threads, no queries | 61,111 | ~2,000 | 0.8 / 3 s | ~16 % | - |

With 4 query streams the 8 vCPU replica kept up here at ~85 % CPU. The same load was repeated on two more clusters of the same size with the default thread setting: on the first the replica was 19-102 s behind on average in 5 runs, on the second 25-102 s behind in 4 of 8 runs and 4-9 s in the rest, because the applier stopped for a minute or more when the queries had spilled ~10 GiB or more of temporary files (Bottlenecks and leads, item 4). The CH-benCHmark Q15 runs `CREATE OR REPLACE VIEW`; when it ran on the source, the replica stopped (see Known limits).

On a 96 vCPU source (m7i.24xlarge) and a 16 vCPU replica (r7a.4xlarge) the same `oltp_read_write` with selects on reached ~34k tx/s at the source's limit; the replica applied all of it with and without the reports (data age 1.0-1.3 s mean).

After all runs the tables on the source and the replica had equal sha256 checksums (8 sysbench tables, 12 CH-benCHmark tables).

## What changed, by effect on speed

The order is approximate: some gains were measured live, others on a stored backlog, on different builds, mostly in single runs.

1. **Parallel staging and pipeline.** One thread did everything in sequence and was 91-94 % busy while the machine was mostly idle. Now several connections prepare parts of a batch at once, each into stage tables (in-memory DuckDB tables that hold a batch's rows until the flush) (`duckdb_cdc_inject_workers`). One transaction then writes them in order together with the position, so a batch is still applied whole. The next batch is prepared while the previous one commits (`duckdb_cdc_apply_pipeline`). Drain of a 3M-transaction backlog, one run per setting, on this branch before native decode and accumulate: 24.7k tx/s with one staging thread, 51.8-52.9k with 4 workers, 56.5k with 8 (that backlog was lighter than the others on this page, so only the ratio counts).

2. **`-O2` build.** Without an explicit build type the package compiled the plugin at `-O0`, while the bundled DuckDB was optimised. Live at 14k tx/s offered for 185 s, one run per build: the `-O2` build applied 14,065 tx/s with data age 3 s, the `-O0` build 10,781 tx/s with data age 36 s and falling behind (+30 % applied). The largest live gain.

3. **Native decode.** Row events went through the server as Base64 BINLOG statements, which cost about half of the applier's CPU. The plugin now decodes them straight into DuckDB data (`duckdb_cdc_native_decode`). Drain, two runs each: 45,662 against 37,879 tx/s (+20 %), and 95 against 144 µs of CPU per transaction (a third less). Tables with column types it does not know go through the BINLOG path, and so does any binlog row statement that also touches such a table (one statement can change several tables); the other tables of the batch stay native, so results are the same.

4. **Accumulate.** When the applier is free it commits every batch prepared meanwhile in one transaction (`duckdb_cdc_apply_accumulate`). Fewer commits, larger writes. Drain, means of two runs: 57,592 against 49,934 tx/s for fixed 32 MiB batches (+15 %). With native decode also on, the same comparison gave 105,112 against 47,418 tx/s (x2.2); that run was on a different build state, so it is not simply the two gains multiplied.

5. **Checkpoints no longer stop the applier.** DuckDB writes its log into the database file inside a commit, and nothing is applied until it ends. Live, one run each: pauses of 10.6 s at 8.4k tx/s and 16.8 s at 12k tx/s, and up to 47 s at 16k tx/s with a 2 GiB checkpoint threshold. Now a background thread starts the checkpoint when the log reaches a size (`duckdb_cdc_checkpoint_wal_bytes`). That thread keeps a small write transaction of its own open meanwhile, which makes DuckDB run a concurrent checkpoint that does not block the applier.

6. **Compaction of deleted rows.** Each update is a delete plus an insert, and deleted rows stay in the table. The concurrent checkpoint never removes them, and the flush's DELETE scans them too, so the flush gets slower and the file grows (in a live run without compaction the time per batch rose from 268 to 455 ms, +70 %). From time to time one table is copied without deleted rows and swapped in, in one transaction between batches (`duckdb_cdc_vacuum_swap`, `_every`). Each swap stops the applier: 3-17 s per 10M-row table on the fast disk, 15-30 s on the slow one (item 8 removes most of that). Use it whenever the background checkpoint is on: without it a long run gets slower and the file grows.

7. **Small fixes.** Faster spool reads (drain of a 3M-transaction backlog, means of 3 runs: 39,378 to 40,903 tx/s, +3.9 %); an update that keeps its key stages one row less; the per-connection temporary table of staged rows is created in one statement.

8. **Online compaction** (`duckdb_cdc_vacuum_online`, off by default). On a slow disk, copying a 10M-row table stopped the applier for 15-30 s. Now a separate thread copies the table from a fixed snapshot, then the applier replays only the keys changed meanwhile and swaps. The swap itself took 0.14 s. In a drain with one compaction on the slow disk (two runs per method) the longest pause was ~3 s instead of ~31 s, and the drain was 4-7 % slower than with the plain copy and swap. If the table definition changes, the table is truncated or the row counts differ, the attempt is dropped and retried later. The copy is committed one row group at a time; otherwise DuckDB could write the whole table into its log at once and stall for seconds.

9. **FSST compression can be turned off** (`duckdb_disabled_compression_methods`). Checkpoints spent ~75 % of their CPU in FSST, ~10 s per checkpoint. With it off a checkpoint burst is ~4 s of CPU, at the price of more bytes written.

10. **Faster CRC32 and Base64.** At `-O0` they took 25 % and 13 % of the applier's CPU (perf, 25 s at 10k tx/s live). With `-O2` no visible live gain, kept as cheap.

11. **Checkpoint timer** (`duckdb_cdc_checkpoint_max_interval_ms`, off by default). With N ms set, the background thread also starts a checkpoint when N ms have passed since the last one and the DuckDB log is not empty. Commits that bypass the log (large batches) can keep the log small for a long time, so checkpoints and compactions become rare and the file grows. Measured on AWS (source m7i.24xlarge, 96 vCPU; replica r7a.4xlarge, 16 vCPU) with 30,000 tx/s of 10-row updates offered and 4 query streams, 1200 s per run, one run per setting and two without the timer:

    | timer | applied tx/s | file after the run | compactions |
    |---|---|---|---|
    | off | 28.9k | 74-78 GB | 5-7 |
    | 15 s | 26.7k | 59 GB | 15 |
    | 5 s | 26.4k | 40 GB | 24 |

    The file stays smaller, but apply speed drops ~8 %. The first 5 minutes are equal; the loss builds up in the later minutes, as the extra compactions add up. The cost is the compactions, not the checkpoints (1.2-2.7 s each, in the background). Compaction follows the checkpoint count: without online compaction every `duckdb_cdc_vacuum_every`-th background checkpoint is a compaction; with online compaction a copy starts after `duckdb_cdc_vacuum_every` background checkpoints since the last compaction ended. So more checkpoints mean more compactions, and each one pauses the applier. Leave it off unless file size matters more than that; if it does, try 15 s or longer first, and only together with `duckdb_cdc_vacuum_swap` and `duckdb_cdc_vacuum_every`.

### Stability and tools (no speed effect)

12. **Memory leak fixed.** The applier runs its statements through a local server connection, and that path parses into a memory pool that is never freed. Memory grew until the server was killed. The pool is now freed after each statement. The fix touches server internals, so the plugin refuses to load on another server version or build flavour.

13. **A long query on the replica no longer blocks checkpoints.** The stream position was saved with UPDATE. In DuckDB an UPDATE keeps a lock while any older snapshot is open, so with one long reader every checkpoint failed and the log grew to gigabytes. The position is now saved as DELETE plus INSERT, which needs no such lock. The small position table collects one deleted row per commit, so it is compacted from time to time. The table the checkpointer needs is created at start-up, because creating it under an open reader blocked checkpoints the same way.

14. **Tools.** `duckdb_cdc_apply_hold` receives without applying, to time a stored backlog. `duckdb_cdc_reader_max_tps` releases a backlog at a fixed rate (paced replay). Status counters for the flush phase and for compaction.

### Spool, decode and merge changes, measured locally

A later round of work changed the spool, the event decoder and the merge:

- The applier no longer re-reads the pending batch on every wake-up; it asks the spool's in-memory index how many bytes are pending.
- The spool writes a group with one write and reads a range with one read, and its mutex is no longer held across fsync and file reads. CRC32 uses zlib for inputs of 256 bytes or more.
- Event decoding caches the format event and avoids per-event copies, and the next batch is decoded while the workers inject the current one.
- A table the native decoder cannot read sends only its own statements through BINLOG, not the whole batch.
- The native path no longer writes stage tables. Decoded rows stay in memory per table and worker; the merge picks the last row of every key in C++, deletes the old rows through one keys table per target, and appends the winners with DuckDB's public `Appender`. Text key columns with a collation are compared by their bytes. Rows from the BINLOG path still use stage tables.

Local drain numbers (200k-260k tx/s) are on 8 x 200,000-row tables on a desktop and are not comparable to the AWS numbers above.

Setup of the local measurements:

- AMD Ryzen 7 5800X3D desktop, 8 cores and 16 threads, 62 GB, ext4 on LVM (fsync is real). Other work shared the machine, so differences under about 10 % are noise.
- MariaDB 13.2.1 for source and target, DuckDB v2.0.1 unpatched, sysbench 1.0.20, RelWithDebInfo builds.
- Source: 8 GB buffer pool, `innodb_flush_log_at_trx_commit=0`, `sync_binlog=0`, ROW binlog with FULL images, TLS to the reader. Target: the recommended settings below with `duckdb_max_threads=0`.
- Drain: a stored backlog of 1.11M transactions (the 4-row-change mix, 32 threads for 60 s) applied onto fresh tables of 8 x 200,000 rows. DECIMAL fixture: the same with a `DECIMAL(10,2)` column on one table (1.21M transactions). Insert fixture: `oltp_insert` (3.91M transactions). Live: 15,000 tx/s for 60 s to a replica that has caught up.
- Every build was run in interleaved order, 4 to 5 runs each, medians. Target table hashes equalled the source after every drain run.

The first six rows and the "All of the above" row come from one session, each build on top of the previous one. The BINLOG-fallback and in-memory rows come from a second session with their own fixtures and baselines, so their numbers don't continue that chain.

| Change | Drain or live result |
|---|---|
| No re-read of the pending batch | live CPU per transaction 80.7 to 61.8 µs (-23 %); drain unchanged |
| zlib CRC32 | checksum 2.15 to 5.14 GB/s in the microbenchmark; no effect on drain or live |
| One write and one read per spool range | drain +11 % (131,917 to 146,155 tx/s) |
| Spool mutex out of fsync and reads | drain 146,155 to 151,350 tx/s, inside the noise; no effect on live |
| Decoding without per-event copies | drain +8 % (151,350 to 163,150 tx/s) |
| Decode the next batch while the workers inject | drain +39 % (163,150 to 226,160 tx/s); live unchanged |
| BINLOG fallback per table | DECIMAL fixture 94,652 to 211,705 tx/s, CPU 53.2 to 22.4 µs per transaction; no change when every table is native |
| Winners picked in memory | 4-row-change mix 227,110 to 257,482 tx/s, CPU 17.5 to 7.0 µs; insert-only 454,082 to 606,355 tx/s, CPU 6.1 to 3.0 µs |
| All of the above | drain 128,607 to 234,699 tx/s, CPU 22.6 to 7.6 µs; live CPU 80.7 to 28.9 µs, data age p50 1 s |

Other local checks:

- Memory of in-memory rows (`memory` scenario in `mysql-test/duckdb/cdc_staged_apply_integration.py`: 20 tables of 500 rows, `duckdb_cdc_accumulate_bytes` 64 KiB, three rounds): peak RSS 217-219 MB, no growth between rounds.
- The nine standalone unit targets pass in a Debug build under AddressSanitizer and UndefinedBehaviorSanitizer. The CDC module can also be built that way on its own and loaded into an ordinary engine with `LD_PRELOAD=/usr/lib/x86_64-linux-gnu/libasan.so.8`; with it, `cdc_batch_ready_integration.py`, `cdc_plugin_integration.py` and eleven staged-apply scenarios (`rows`, `bound`, `accumulate`, `nativekeys`, `snapshot`, `holder`, `workerfail`, `flip`, `mergefail`, `race`, `window`) pass without a sanitizer report. The engine is not instrumented in that run, so it covers the module only, and it is not the full default set of 64 scenarios. A ThreadSanitizer build of the module works the same way (`LD_PRELOAD=libtsan.so.2`, plus `--innodb-buffer-pool-size-max=1G` after `--no-defaults`, because TSan's shadow mapping leaves no room for InnoDB's default reservation), but every report it produced came from `mariadbd` itself, whose own synchronisation is invisible to TSan here: it can only show that no race was reported with a CDC frame, not that the module is race-free.

## Recommended settings

```
duckdb_cdc_inject_workers = 4
duckdb_cdc_apply_pipeline = ON                   # default
duckdb_cdc_apply_accumulate = ON                 # default
duckdb_cdc_native_decode = ON                    # default
duckdb_cdc_checkpoint_wal_bytes = 268435456      # 256 MiB
duckdb_cdc_checkpoint_max_interval_ms = 0        # off; see item 11
duckdb_checkpoint_threshold = 17179869184        # 16 GiB, so DuckDB does not checkpoint inside a commit
duckdb_cdc_vacuum_swap = ON
duckdb_cdc_vacuum_every = 4
duckdb_cdc_vacuum_min_dead_percent = 10          # default
duckdb_cdc_vacuum_max_table_rows = 20000000      # default
duckdb_cdc_vacuum_online = ON                    # slow disk: longest pause ~3 s instead of 15-30 s; compared only there
duckdb_cdc_vacuum_copy_rows_per_sec = 0          # default, no limit
duckdb_cdc_batch_bytes = 33554432                # 32 MiB
duckdb_cdc_batch_timeout_ms = 200
duckdb_disabled_compression_methods = dict_fsst,fsst
```

New variables on this branch, with their defaults:

| Variable | Default | What it does |
|---|---|---|
| `duckdb_cdc_inject_workers` | 1 | connections that stage a batch in parallel (1 disables) |
| `duckdb_cdc_apply_pipeline` | ON | stage the next batch while the previous one commits |
| `duckdb_cdc_apply_accumulate` | ON | commit every batch staged so far in one transaction; needs `duckdb_cdc_apply_pipeline` |
| `duckdb_cdc_accumulate_bytes` | 512 MiB | staged statement bytes at which staging waits for the running flush; at most 2 GiB |
| `duckdb_cdc_batch_bytes` | 4 MiB | spool bytes one batch reads; at most 256 MiB, and CDC refuses to start (state ERROR, reason in `Duckdb_cdc_error`) when four batches do not fit in `duckdb_cdc_spool_bytes` |
| `duckdb_cdc_batch_timeout_ms` | 100 | how long a partial batch waits for more records; at most 60000 |
| `duckdb_cdc_native_decode` | ON | decode row events in the plugin instead of BINLOG statements; row events of a table with a column type it does not support still go through BINLOG |
| `duckdb_cdc_checkpoint_wal_bytes` | 0 | log size at which the background checkpoint runs; 0 leaves checkpoints to DuckDB |
| `duckdb_cdc_checkpoint_max_interval_ms` | 0 | also checkpoint after this many ms if the log is not empty; 0 is off; needs `duckdb_cdc_checkpoint_wal_bytes` above 0 and is capped at 86400000 (a day) |
| `duckdb_cdc_vacuum_swap` | OFF | compact by copying one table and swapping it in; needs `duckdb_cdc_checkpoint_wal_bytes` and `duckdb_cdc_database`, so it cannot be combined with `include_tables` |
| `duckdb_cdc_vacuum_every` | 0 | compaction cadence in background checkpoints; 0 never, 1 counts as 2; needs `duckdb_cdc_checkpoint_wal_bytes` |
| `duckdb_cdc_vacuum_min_dead_percent` | 10 | compact only a table whose deleted rows are at least this share; highest share first |
| `duckdb_cdc_vacuum_max_table_rows` | 20000000 | never compact a table with more live rows (0 no limit); the copy still scans the deleted rows; also skipped while free disk is under twice its size |
| `duckdb_cdc_vacuum_online` | OFF | copy the table in a background thread, swap between batches; also needs `duckdb_cdc_vacuum_swap`, `duckdb_cdc_vacuum_every`, `duckdb_cdc_database` and staged apply (`duckdb_cdc_inject_workers` above 1 or `duckdb_cdc_apply_pipeline`), otherwise it logs a warning and compacts by copy-and-swap |
| `duckdb_cdc_vacuum_copy_rows_per_sec` | 0 | rate limit of the online copy; 0 no limit |
| `duckdb_cdc_apply_hold` | OFF | receive into the spool without applying |
| `duckdb_cdc_reader_max_tps` | 0 | release at most this many source transactions per second; 0 no limit |
| `duckdb_disabled_compression_methods` | empty | DuckDB compression methods to disable for new row groups |
| `duckdb_cdc_exp_key_arena` | ON | keep the staged keys of a stage table in one arena instead of a string per row |
| `duckdb_cdc_exp_dedup_batch` | ON | fold a staged row into the row staged just before it when both carry the same key |
| `duckdb_cdc_exp_chunk_rows` | 0 | initial row capacity of a stage chunk; 0 starts at 128 rows and doubles |
| `duckdb_cdc_exp_crc32_hw` | ON | spool and binlog CRC32 with the ARMv8 CRC32 instructions when the CPU has them, zlib otherwise |
| `duckdb_cdc_exp_count_single_pass` | ON | count the row images in the decode pass instead of a second walk over the payload |
| `duckdb_cdc_exp_known_once` | ON | check each table against the native decoder once until the next DDL instead of once per transaction |
| `duckdb_cdc_exp_read_ahead` | ON | read the next full batch from the spool on a second thread while the current one is applied |

Upgrading from a build before this branch: `duckdb_cdc_apply_pipeline`, `duckdb_cdc_apply_accumulate` and `duckdb_cdc_native_decode` used to default to OFF. A configuration that does not set them now stages the next batch while the previous one commits, commits every batch staged so far in one transaction and holds up to `duckdb_cdc_accumulate_bytes` (512 MiB) of staged statements in memory, and decodes row events in the plugin. A configuration that sets `duckdb_cdc_vacuum_online` now gets the online copy instead of the copy-and-swap fallback, because staged apply is on. With `duckdb_cdc_exp_read_ahead`, also ON by default, a second batch of up to `duckdb_cdc_batch_bytes` is held in memory while the current one is applied. To keep the previous behaviour, set the three apply variables and `duckdb_cdc_exp_read_ahead` to OFF explicitly.

`duckdb_max_threads`: with the default 0 DuckDB starts one thread per core; where other work shares the machine, set it to a number of threads below the core count, not a share of the cores. A local backlog drain showed no difference between 0 and 4 to 15 threads. On the 8-core AWS replica next to 4 aggregation streams, a backlog drained in 41 s instead of 56 s (27 % less time) with 4 threads instead of 0, and live at 80k tx/s of the 4-row-change mix 2 to 4 threads applied 73-77k tx/s against 59-64k with 0. Under the CH-benCHmark HTAP load the effect was large but not consistent; the runs, the mechanism and the open questions are in Bottlenecks and leads, item 4. No value is recommended for this case yet; 0 is the default (one thread per core).

`duckdb_max_temp_directory_size` (default 0, which means 90 % of the free disk space): a candidate remedy for heavy analytical queries next to the applier, not a recommended setting yet. On one 8 vCPU replica with 32 GiB memory and `duckdb_memory_limit` 16 GiB, 6 runs with a 6 GiB cap had no applier stop longer than 37 s, while 4 of 8 earlier runs without it stopped for 67-147 s. The runs were not interleaved and only 4 of the 6 reached the cap. Once the cap is reached any query that has to spill fails with "failed to offload data block" (9 queries in those 4 runs). It is not known whether the applier can fail the same way. See Bottlenecks and leads, item 4.

The source must send ROW events with `binlog_row_image=FULL`.

## Where the time goes

The replica's flush is one DuckDB transaction for one or more batches: a DELETE of the old rows of every changed key, an insert of the new rows, and the position write. How DuckDB 2.0.1 runs it:

- **Commit.** The commit holds the database's log lock to the end, so one writing transaction commits at a time per database file. Appended rows are copied from the transaction's private storage into the table, unless the transaction appended whole row groups and deleted none of its own new rows (then the row groups are moved and only block pointers are logged). There is no group commit.
- **Deletes in the log.** A delete writes one log record per touched 2,048-row vector, each with its own serializer and checksum, so scattered deletes in a large table cost thousands of small records per commit.
- **The DELETE.** With no index, the DELETE scans the key column of the whole table, deleted rows included. A vector's delete state is a constant, a bitmask or an array of 2,048 ids; a new delete in a masked vector expands it to the array.
- **Checkpoints.** While a checkpoint writes a table it holds that table's lock, so a DELETE or commit-time append on it waits (removed on DuckDB `main` by PR #25988). Deleted rows are removed only by a full checkpoint with no older snapshot and no open writing transaction, which the checkpoint thread's own open transaction prevents by design; hence the compaction. An in-place UPDATE holds the database-wide checkpoint lock while an older snapshot needs it, which is why the position is never updated in place.

## Bottlenecks and leads

This is the one place where measured bottlenecks and ideas for the next speed-up are tracked. Each item has the symptom, the evidence, how sure the cause is, and what could be tried. Ideas that were tried and dropped are in `docs/cdc-ideas-not-adopted.md`. Raw runs of item 4 are on the benchmark host in `bench-artifacts/cdc-limits/threads_rerun/` (`RESULTS.md` there lists every run).

1. **One ordered flush and commit.** Symptom: without queries the applier tops out at ~63k tx/s applied when 90k are offered, on a fast-disk 8-core replica, with 362 % of 800 % CPU used and no thread at 100 %. Cause: the commit holds the log lock to the end and the DELETE scans the whole key column (see Where the time goes). Status: open. Leads: row-id deletes, fewer log records per delete, group commit; see the ideas file for what was already priced.
2. **Deleted rows and compaction.** Symptom: ~52-63k tx/s in paced replay on tables full of deleted rows against ~120k on fresh ones; one 15 s apply pause in the first 24 online compactions. Cause: deleted rows stay stored until a full checkpoint; one pause is unexplained. Status: mitigated by online compaction (Known limits).
3. **Checkpoint interplay.** Symptom: background checkpoints fail with "other write transactions active" while queries run; the log grows meanwhile. Cause: a checkpoint cannot run beside an open writer or an old reader snapshot (Where the time goes, Known limits). Status: warnings seen in the 0-thread runs (none in the measured windows of the 4-thread runs); effect on speed not measured.
4. **Heavy queries on the replica.**
   - Symptom: under a mixed load (64 client threads writing TPC-C transactions to the source, 4 parallel streams of the 22 analytical CH-benCHmark queries on the replica: 8 vCPU, 32 GiB memory, disk limited to 125 MB/s) the applier sometimes stopped for up to ~2.5 minutes and the replica fell 1 to 3 minutes behind (maximum data age). Other runs of the same load kept up with seconds. "Stopped" here means the counter of applied transactions (`Duckdb_cdc_applied`) did not change for 60 s or more.
   - Terms: when a query needs more memory than DuckDB may use (`duckdb_memory_limit`, 16 GiB here, shared with the cache of table blocks), DuckDB makes room by writing blocks of memory to temporary files ("spilling", the blocks are "evicted"); by default they go to `duckdb_tmp` in the data directory. The applier is the CDC apply loop; it hands its statements to its own worker threads, which run them in DuckDB. `duckdb_max_threads` 0 is the default, one thread per core. Data age is the lag in seconds, mean / max over a 300 s measured window. All runs below used the default thread setting unless said otherwise.
   - Evidence from the second repeat cluster (14 runs, raw data in `bench-artifacts/cdc-limits/threads_rerun2/`):
     - 8 runs with the temporary files on the data disk (A) or on a second, separate 125 MB/s disk (B), in the order A B B A with 2 runs per block and a server restart between blocks. 4 runs stopped for 67-147 s (data age 25-102 s mean, 102-203 s max) and 4 did not (4-9 s mean, 14-40 s max). It made no difference which disk held the temporary files: 2 of 4 stopped on each.
     - What did separate the runs is how much was spilled (peak size of `duckdb_tmp` seen by a 5 s sampler, so a lower bound): the runs that stopped spilled 10.7, 10.8, 13.4 and 18.2 GiB, the others 0, 4.5, 6.4 and 6.4 GiB.
     - Stack snapshots (gdb, 14 frames deep) were taken automatically when the counter had been still for 20 s: 21 in the 14 runs, 9 of them inside a measured window. In the 4 snapshots that caught a stopped run (both disk setups) the DuckDB scheduler threads and nearly all query threads were inside the eviction path (`BufferPool::EvictBlocks`, `TemporaryFileManager::WriteTemporaryBuffer`, `pwrite`) and the applier was waiting for its own worker, which was itself writing evicted blocks in 2 of the 4 and waiting for DuckDB's buffer-manager lock or its checkpoint lock in the other 2. In the 2 snapshots of the two last data-disk runs the applier instead waited for the lock that publishes the applied position (`publication_lock` in `cdc/plugin.cc`), held while the receiver writes the spool, which is on the data disk too. The same eviction pattern also appears in a run that did not stop (a 20 s pause) and in one capped run.
     - 6 runs with `duckdb_max_temp_directory_size` capped at 6 GiB, temporary files on the data disk, run last, back to back, without a restart: none stopped. Longest still stretch 6-37 s, data age 6-16 s mean and 15-70 s max, temporary files at most 5.9 GiB, applied 1,793-1,861 tx/s, no CDC error. Only 4 of the 6 runs reached the cap (the other two spilled 0 and 0.35 GiB). In those 4 runs 9 analytical queries failed with "failed to offload data block ... max_temp_directory_size"; the 8 runs without the cap had none of these. The offered write load was probably 2-3 % lower in the capped runs (estimated from the catch-up).
   - Evidence from the first repeat cluster (13 runs, `bench-artifacts/cdc-limits/threads_rerun/`; spill was sampled in 6 of them): data age with the temporary files on the data disk: 48 / 164, 99 / 222, 102 / 244, 85 / 223 and 19 / 64 s, and 84 / 199 with `duckdb_memory_limit` 24 GiB (spilled 27.5, 19.4 and 8.2 GiB in three of them). With `duckdb_max_threads` 4: 2.9 / 13, 4.5 / 25, 3.6 / 13 and 25 / 105 s (the last spilled 12.7 GiB). A run with the temporary files on an 8 GiB RAM disk spilled 6.9 GiB and kept up for 249 s, then the applier stopped with error 1030 (probably because the RAM disk was full; not checked).
   - Cause: likely, not proven. The applier's statements and the analytical queries share DuckDB's memory limit and threads. Once the queries have spilled ~10 GiB or more, most DuckDB threads sit writing evicted blocks to the temporary files, and the applier waits behind them or behind the spool write. The cap result fits this (no stop in 6 runs against 4 of 8) but is not a controlled comparison: the capped runs came last without interleaving, only 4 reached the cap, and the cap also made queries fail, so less spill and less query load are mixed. On 4 of 8 against 0 of 6 a one-sided Fisher test gives p ≈ 0.07.
   - Not determined: why an earlier default-thread run on another cluster (data age 4.9 / 25 s) did not stop; why the spilled volume varies from run to run (which queries overlap is a guess); whether the applier itself can fail at the cap (it uses the same memory); the effect of `duckdb_max_threads` on this (4 threads was clean in 3 of 4 runs only); why source tpmC fell with run order (58.3k to 55.6k over the six capped runs), so no effect of any setting on tpmC is shown.
   - Leads, none proven: set `duckdb_max_temp_directory_size` (6 GiB here; not tuned, and any query that has to spill after the cap is reached fails, small ones too); give the applier memory or threads the queries cannot take; reduce the memory each query needs; fewer analytical threads. A second disk did not help. Status: open, the cap is the first measured remedy. The receiver no longer holds `publication_lock` while it fsyncs a spool group, so that wait, seen in 2 of these snapshots, cannot happen again; the run above predates the change and has not been repeated.
5. **Source capacity.** Not a replica limit: the source delivered ~80k tx/s of the 4-row-change mix on 96 vCPU and the replica applied it all.

## Known limits

- Rows of the native path are held in memory until their flush ends, outside DuckDB's memory limit and not counted by `duckdb_cdc_accumulate_bytes`, which counts statement bytes. The memory grows with the number of tables touched: every table, worker and batch starts a buffer of 128 rows that doubles up to 2,048 rows, about 8 KB for a sysbench row at first. A flush that touches many small tables, or many batches accumulated into one flush, can therefore use far more memory than the size of its binlog suggests. Before this change the rows were in DuckDB tables that could spill to disk.
- With `duckdb_cdc_apply_hold` on, a batch that was already handed to the workers stays staged and uncommitted until the hold ends; before, its commit had been started. It is replayed from the spool if the server stops.
- `duckdb_cdc_native_fallbacks` now counts batches in which at least one statement went through BINLOG, not only batches that went wholly through BINLOG.
- With a case- or accent-insensitive collation on a key column (for example `utf8mb4_spanish_ci`, which DuckDB maps to `NOCASE.NOACCENT`) two keys that MariaDB keeps apart can be equal for DuckDB. The in-memory merge compares text keys by bytes: it keeps both rows and changes only the row that was changed on the source. The BINLOG path, and the path taken when a table has both native and BINLOG rows in one flush, compare with the DuckDB collation and keep only the last of such rows.
- When source and target differ in table-name case (`lower_case_table_names`), the native plan does not match and the table goes through BINLOG. Not tested with two such servers.
- One 15 s apply pause was seen in the first 24 online compactions on the slow disk and not in the 97 after them. The row group commits remove the one mechanism that was found for such pauses; whether that was the cause is not proven.
- With a reader holding an old snapshot, the first compaction swap still makes later checkpoints fail until the reader ends. No data is lost; the DuckDB log grows meanwhile.
- Online compaction was compared with the older copy-and-swap only on the slow disk, on an earlier version. With the in-memory merge it was checked on a 5M-row table, twice under churn (data equal to the source, no leftover copy), not on 10M rows or more under a live sysbench load.
- Heavy analytical queries on the replica can stop the applier for 1 to 2.5 minutes once they have spilled ~10 GiB or more of temporary files (4 of 8 runs on one cluster). A 6 GiB cap on the temporary files had no such stop in 6 runs but makes queries fail at the cap; it is not a controlled comparison (Bottlenecks and leads, item 4).
- Live rates above ~80k tx/s of the 4-row-change mix (~130k single-update tx/s) could not be tested: the source could not deliver them.
- The spool, decode and merge changes were measured one by one only on the local desktop. The zlib CRC32 and the spool mutex change showed no effect there.
- Not measured: a compaction cadence that does not depend on the checkpoint count.
- DDL that is not about tables (for example `CREATE VIEW`) on a replicated database stops the replica with `unsupported CDC DDL`, and there is no setting to skip it. Recovery is a new snapshot with a new stream name and an empty spool. Run such DDL on the source with `SET sql_log_bin=0`, or keep views in a database that is not replicated.

## Things not to break

- The flush of all batches and the position write are one DuckDB transaction.
- The position is never written with UPDATE.
- A spool record is visible to the applier only after it is durable.
- Engine and CDC plugin check each other's API version and refuse a mismatch; build them together.
- Test hooks (`DUCKDB_CDC_TEST_HOOKS`) are off in product builds. Scenarios that wait for a paused compaction (`race`, `window`, `flip`, `mergefail`) only mean something when **both** modules are built with `-DDUCKDB_CDC_TEST_HOOKS=ON`: the pause lives in the engine's checkpointer and in the applier, so a hooks-enabled `duckdb_cdc.so` against a plain `ha_duckdb.so` fails them with 'position compaction did not start' rather than skipping the check.
- No compactions back to back: ordinary checkpoints must run between them.

## How to measure

`mysql-test/duckdb/speed-bench/drain.py` runs a source and a target server on this machine (`/usr/sbin/mariadbd`, sysbench, and the TLS files of the MariaDB test package are needed) and must run as root. The `new` variant uses the engine of a sibling duckdb-engine checkout, `../duckdb-engine/build/ha_duckdb.so`, and `build/duckdb_cdc.so` of this repository, unless `CDC_TEST_PLUGIN` and `CDC_TEST_CDC_PLUGIN` name others; any other variant is given as `name|engine.so|cdc.so`, built from its own commit. Results are written as JSON under `--root`.

Prepare the standard fixture (8 tables of 200,000 rows, 60 s of backlog from 32 threads):

```
sudo python3 mysql-test/duckdb/speed-bench/drain.py prepare --root /data/perf --tables 8 --rows 200000 --backlog-seconds 60 --load-threads 32
```

Add `--decimal-table` for the DECIMAL fixture or `--workload insert` for the insert fixture, each with its own `--root`; pass the same `--workload` to `drain`.

Drain the backlog, 5 interleaved runs per variant; table hashes are compared with the source after every run:

```
sudo python3 mysql-test/duckdb/speed-bench/drain.py drain --root /data/perf --runs 5 --variants 'base|/path/to/base/ha_duckdb.so|/path/to/base/duckdb_cdc.so,new'
```

A smaller fixture is enough to check that a change is not a regression, not to place it on the curve. On a 16-core box with a 32 GB tmpfs `/tmp`, 4 tables of 200,000 rows and a 20 s backlog drain in 1.4 to 2.5 s. Ten runs of `cdc-apply-speed` and twelve of this branch both reach 204,000 tx/s at best (204,952 and 204,370 against 204,244 and 204,360), and the slower runs of either variant reach 110,000 to 170,000. The slower runs are the ones where `mariadbd` shows kernel time in the per-process sample (0.3 to 0.5 s of system time against 0.0 s in the fast runs), which is page-cache writeback, not the plugin: read them as noise, not as a difference between the variants. This fixture can show that a change does not stall the drain; it cannot resolve a few percent, and it says nothing about 80 million rows or the 2,000 tx/s ceiling.

Live load of 15,000 tx/s for 60 s to a replica that has applied the backlog:

```
sudo python3 mysql-test/duckdb/speed-bench/drain.py live --root /data/perf --rows 200000 --rate 15000 --seconds 60 --runs 3 --variants 'base|/path/to/base/ha_duckdb.so|/path/to/base/duckdb_cdc.so,new'
```

`drain.py threads --threads-list 0,15,14 --load --rows 200000 --rate 15000` times an aggregation over a 10M-row table at each `duckdb_max_threads` value, next to live replication with `--load`.

The spool and event code has a microbenchmark that needs no server:

```
S=$PWD/cdc; g++ -O2 -std=c++17 -msse4.2 -I$S mysql-test/duckdb/speed-bench/front.cc $S/spool.cc $S/events.cc $S/table_filter.cc -lz -o front
mkdir -p /tmp/opencode/bench/front
./front 300000
```

It prints microseconds per transaction for `AppendBatch`, `ReadAfter` and `DecodeEffects`, and checksum speeds. It writes its spool under a fixed `/tmp` path that must exist (see the source); the `mkdir` above creates it.

### The experimental branch

The `cdc-apply-speed` branches carry the apply-speed mechanisms, each behind its own switch. Six
are on by default, five because the AWS drain measured a faster drain with them and the hardware
CRC32 because it took 5.5 % less process CPU at the same rate: the key arena and the fold of repeated
images within a batch in the engine (`duckdb_cdc_exp_key_arena`, `duckdb_cdc_exp_dedup_batch`), and
in the CDC plugin the hardware CRC32 (`duckdb_cdc_exp_crc32_hw`), the row counts taken in the decode
pass (`duckdb_cdc_exp_count_single_pass`), the table check once per table
(`duckdb_cdc_exp_known_once`) and the spool read-ahead (`duckdb_cdc_exp_read_ahead`). The initial
chunk capacity (`duckdb_cdc_exp_chunk_rows`) is still being measured and defaults to 0. With every
switch set off they behave like
the pair before the experiments (engine `b45c238`, plugin `4901890`) except for its always-on timers
and counters and the per-table merge
dispatch, which a product build no longer takes from the environment; the matrix measures that pair
first. The inventory, the counter
that proves each mechanism ran, what would confirm or refute it, and the commands that build and run
the matrix are in `docs/cdc-experiments.md`.

Two mechanics of that branch are worth knowing before reading any of its numbers. A switch is read
from the setting itself: MariaDB does not run a plugin variable's update callback for a value that
comes from the configuration file or the command line, so a copy kept in an atomic would stay at its
default while `SHOW VARIABLES` reports the given value. The CDC plugin's switches are the
exception that follows the plugin's other runtime options: their atomic copies are seeded at plugin
init, before any thread reads them, and the update callbacks keep them current. And a switch being on is not evidence that
its code ran: every mechanism publishes a counter that moves only when its code runs (for
`known_once`, a table check the cache answered; for `crc32_hw`, a batch read while the hardware path
is in use), and the matrix verifies that the counter moved for the variants that claim the switch.

The staged integration suite exercises pause and kill phases through test hooks; it needs the
`DUCKDB_CDC_TEST_HOOKS=ON` builds of both modules (`build-hooks` in each repository) and silently cannot reach those
phases in a product build.

Rejected ideas, with their measurements, are in `docs/cdc-ideas-not-adopted.md`.
