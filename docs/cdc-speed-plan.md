# CDC apply speed: work plan

Retained historical work plan and measurement record for the local speed-up work. Current results, later AWS/DBTrail benchmarks, bottlenecks and tuning are in [CDC apply speed changes](cdc-apply-speed-changes.md); rejected ideas are in [Ideas not adopted](cdc-ideas-not-adopted.md). Current startup and snapshot procedures are in [replica setup](cdc-replica-setup.md). Historical results below are not fresh validation of the current ABI 9/STABLE pair, and old pending-work lists may be superseded by the later benchmark record.

The original plan referred to `docs/cdc-speed-research.md` (now consolidated into the pages above); idea names like P2 refer to that historical research's section 6. The branch, commit and execution rules below describe that work, not instructions to switch the current integration checkout or rerun completed steps.

If explicitly asked to resume an unfinished step, confirm its current status first; the original sequence was one commit per step, with stops at the points marked **STOP**.

## Rules for the whole plan

1. **Branch.** All code is on `origin/cdc-apply-speed`. Work there; do not work on `repl`.
2. **One step, one commit.** Finish a step (code, tests, measurement, progress line) before starting the next.
3. **Do not break these** (from `docs/cdc-apply-speed-changes.md`):
   - the flush of all batches and the position write are one DuckDB transaction;
   - the position is never written with UPDATE;
   - a spool record is visible to the applier only after it is durable;
   - test hooks (`DUCKDB_CDC_TEST_HOOKS`) stay off in product builds;
   - engine and CDC plugin check each other's API version.
4. **Code style.** Match the surrounding code. Add no comments. Do not refactor code a step does not need.
5. **Tests.** Never weaken or delete a test to make it pass. If a step changes behaviour a test asserts, say so in the commit message.
6. **Commits.** Author and committer: Aleksei Bukhalov <33004359+liqlos@users.noreply.github.com>. No co-author or generated-by lines. Do not push unless asked.
7. **Numbers.** Report every measurement as a ratio to the baseline of the same session, next to the raw value. The machine is shared and noisy: run each measurement at least 5 times and report the median. Do not compare with numbers from another day.
8. **When to stop and ask.** Stop if a step needs a spool format change, a DuckDB patch, a change of what a setting means, or if a test fails for a reason you cannot explain within the step.
9. **Progress.** After each step, add one line to the table at the end of this file: step, commit, measurement before and after, tests run.

## Step 0. Set up and record the baseline

1. Build the CDC plugin and its unit tests the way `CLAUDE.md` describes (`cmake -S cdc -B build-cdc && cmake --build build-cdc -j 4`; unit targets are excluded from the default build and must be built by name).
2. Run the unit tests that cover the code this plan touches and record that they pass: `duckdb_cdc_spool_test`, `duckdb_cdc_spool_group_test`, `duckdb_cdc_events_test`, `duckdb_cdc_filter_events_test`, `duckdb_cdc_table_filter_test`.
3. Build the front benchmark and record its output as the baseline:

       mkdir -p /tmp/opencode/bench/front && cd /tmp/opencode/bench/front
       cp <repo>/mysql-test/duckdb/speed-bench/front.cc .
       S=<repo>/cdc; g++ -O2 -std=c++17 -msse4.2 -I$S front.cc $S/spool.cc $S/events.cc $S/table_filter.cc -lz -o front
       ./front 300000

   It prints microseconds per transaction for `AppendBatch`, `ReadAfter` and `DecodeEffects`, and checksum speeds. Reference values from the research session: 3.54, 3.25, 3.13 (filtered), 0.56 (legacy).
4. If the build or a test fails before any change, **STOP** and report.

Steps 1 to 6 are measured with this benchmark. Steps that it cannot measure say how to check them.

## Step 1. Stop re-reading the pending batch (P2)

- **Files:** `cdc/plugin.cc` (`Run()`, `Pause()`, the reader's `append` lambda), `cdc/spool.cc`, `cdc/spool.h`.
- **Change:**
  1. Add to `Spool` a method that returns, from the in-memory index only, the number of bytes of records after a given sequence, capped at a limit, and whether the cap was reached. No file reads.
  2. In `Run()`, call it before `ReadAfter`. If the pending bytes are below `batch_bytes` and `batch_timeout_ms` has not passed and the reader is running, do what the `BATCH_WAIT` branch does now, without reading records. Call `ReadAfter` only when the batch will be applied.
  3. In the reader, remove the `wake.notify_all()` that runs after every finished transaction. Keep the one in `flush_group()`.
- **Keep:** the timeout rule (a partial batch is applied after `batch_timeout_ms`), the full-batch rule, and the empty case (`Settle`, `reclaim`).
- **Tests:** `duckdb_cdc_spool_test` (add a case for the new method: empty, partial, capped), then `python3 -B mysql-test/duckdb/cdc_batch_ready_integration.py` and `cdc_spool_group_integration.py` if a server is available as `CLAUDE.md` describes. If no server is available, say so in the progress line.
- **Done when:** in `Run()` there is no path that reads records and then drops them.

## Step 2. Faster checksum without a format change (P3 item 2, first half)

- **Files:** `cdc/crc32.h`, `cdc/CMakeLists.txt` only if zlib is not already linked into every target that includes the header.
- **Change:** make `Crc32()` call zlib `crc32()`. The research session checked that both give the same value.
- **Tests:** all unit tests of step 0. They contain golden checksums; they must pass unchanged.
- **Measure:** `front` prints both speeds; after the change `Crc32 (cdc/crc32.h)` should be near the zlib line (reference: 2.36 to 5.38 GB/s).
- **Do not** change the spool's checksum algorithm here. That is a format change.

## Step 3. One write per group, one read per range (P3 items 1 and 3, spool part)

- **Files:** `cdc/spool.cc`.
- **Change:**
  1. `AppendBatch`: build all records of the call that go into one segment in one buffer and write it with one `write` loop. Keep the segment rotation rule, the per-record header and checksums, and the single `fsync` at the end.
  2. `ReadAfter`: for consecutive entries in the same segment, read the whole byte range with one `pread` loop and decode records from memory. Verify header and body checksums as now.
  3. Remove the `substr` copies that are not needed (for example, compute the header checksum over a view).
- **Keep:** the on-disk format byte for byte. A spool written before this step must be readable after it and the reverse.
- **Tests:** `duckdb_cdc_spool_test`, `duckdb_cdc_spool_group_test`. Add a test that writes with the old layout expectations (record by record through `Append`) and reads in a batch, and the reverse.
- **Measure:** `front`, lines `AppendBatch` and `ReadAfter`. Expect a clear drop (a third or more). If there is none, report it and continue.

## Step 4. Do not hold the spool mutex across fsync and reads (P3 item 6)

- **Files:** `cdc/spool.cc`.
- **Change:**
  1. `AppendBatch`: do the writes and the `fsync` without the mutex; take it only to publish the new entries, segment list, byte count and last sequence after the `fsync` succeeded. Only one thread appends, so a second small mutex or an assertion for the appender is enough.
  2. `ReadAfter`: under the mutex copy the entries to read; read the files after releasing it.
  3. `DiscardThrough` must not remove a segment that a concurrent `ReadAfter` has copied entries for. The applier calls both from one thread today; keep it that way and state it in the commit message.
- **Keep:** rule 3 of the plan (visible only after durable) and the `failed` flag behaviour.
- **Tests:** `duckdb_cdc_spool_test`, `duckdb_cdc_spool_group_test` (it wraps `fsync` and checks publication boundaries; it must pass unchanged).
- **Measure:** not visible in `front`. Check by review: no `fsync`, `write` or `pread` inside the main mutex.

## Step 5. Cheaper event decoding with filtering (P3 items 4 and 5, no format change)

- **Files:** `cdc/events.cc`.
- **Change:**
  1. In `DecodeSelected`, cache the result of `SelectedFormat()` for the last format event seen (compare bytes; on a match reuse the result). The cache is per call site thread; a `thread_local` is acceptable.
  2. Replace the per-transaction `std::map` of table maps and `std::set` of tables by small vectors (a transaction has a handful of tables).
  3. In `Events()` callers inside `events.cc`, iterate with `std::string_view` instead of building a `std::vector<std::string>`. Keep the public `Events()` function for other callers.
- **Keep:** every `Require` check and every error message. The event checksum verification stays in this step.
- **Tests:** `duckdb_cdc_events_test`, `duckdb_cdc_filter_events_test`, `duckdb_cdc_ddl_test`.
- **Measure:** `front`, line `DecodeEffects filtered` (reference 3.13 microseconds; the legacy path at 0.56 shows what is possible).

## Step 6. Read and split the next batch while the workers decode (P9 step 1)

- **Files:** `cdc/applier.cc` (`ApplyStaged`, `Apply`), `cdc/applier.h`, `cdc/plugin.cc` (`Run()`).
- **Today:** `ApplyStaged` submits slices to the workers and waits for all of them before it returns, so the apply thread and the workers never run at the same time.
- **Change:** split `ApplyStaged` into "submit" and "collect". After submitting batch N, return to `Run()`, which reads and runs `DecodeEffects` for batch N+1; before submitting N+1, collect N (wait for the workers, take errors) and hand it to the committer as now. One batch of look-ahead only.
- **Keep:**
  - order: batch N is collected and launched before N+1 is submitted;
  - a DDL record still ends a batch and still runs `Settle()` first, which now must also collect a submitted batch;
  - the `effects` vector of batch N must stay alive until its workers finish (they hold pointers into it);
  - on any error, behaviour is as now: the applier is marked failed and the stage is cleared on reopen.
- **Tests:** `python3 -B mysql-test/duckdb/cdc_staged_apply_integration.py` and `cdc_plugin_integration.py` (see `docs/cdc-python-tests.md` for the environment variables). These need a server. If none is available, **STOP** after writing the code and report that the step is untested.
- **Measure:** on a replica, apply rate on a stored backlog onto fresh tables, before and after, with `duckdb_cdc_apply_hold`. This cannot be measured with `front`.

## Step 7. Document the thread limit

- **File:** `docs/cdc-apply-speed-changes.md`, section "Recommended settings".
- **Change:** add `duckdb_max_threads` with the rule from section 10 of the research file: leave 1 core below about 50k tx/s and 2 cores near 100k tx/s, as a number of threads, not a share of cores. Mark it as an estimate that experiment 11 of the research file must confirm.

**STOP here and report.** Steps 8 to 11 need decisions by the owner.

## Step 8. Fall back per table (P8)

- **Files:** `runtime/cdc_native_stage.cc` (`NativeBatch::Prepare`, `Inject`), `cdc/applier.cc` (`ApplyStaged`).
- **Change:** `Prepare` returns which tables it cannot decode instead of failing the batch. Workers decode supported tables natively and send only statements of the other tables through `BINLOG`.
- **Risk to check first:** a row statement in the binlog can cover several tables (several table maps before one statement end). Such a statement must go one way as a whole.

## Step 9. Skip the delete for insert-only keys (P7) — needs a go-ahead

- Needs a switch for the catch-up after an initial copy, a new stage column or the reuse of `#mdb_trx_no`, and a decision on the default.

## Step 10. Choose winners in the decoder and drop stage tables (P4)

- Replaces `CdcStage::Merge`, the stage tables and `RetainStageKeys`. Uses DuckDB internal interfaces. Plan it separately before coding.

**Status of step 10.** Done. The native path no longer uses stage tables:

1. `NativeBatch::Inject` keeps, per table and worker, the decoded rows in memory as `DataChunk`s (`StageRows`, `runtime/cdc_stage_rows.h`) together with one key string per row, built from the raw primary key bytes (floats canonicalised). Rows of one table go to one `StageRows` whatever the table ids were, so the event order is kept. The buffers start at 128 rows and double up to 2,048.
2. `CdcStage::Merge` takes the winner of every key (the last row by generation, worker and position), builds the DELETE keys and the winning rows from those chunks, and needs no window query. The keys go into one table in `cdc_stage` that is created and filled on a second connection before the committer's statements, because a transaction cannot write two attached databases and cannot see a table created after it first touched `cdc_stage`; the DELETE reads that table, then the winners are appended to the target with a public `Appender` on the committer's connection. Text key columns that carry a collation are compared by their bytes in that DELETE (`encode`), because winners are picked by bytes too: two keys that MariaDB tells apart but DuckDB's collation treats as equal must not delete each other.
3. Rows that arrive through the BINLOG fallback still use stage tables. A table that has both kinds of source in one flush gets its rows materialised into stage tables and goes through the old SQL path. A table the online compaction follows is merged in memory like the others; after the commit its rows are materialised into stage tables only so that `RetainStageKeys` sees the keys as before. If that materialisation fails, the compaction is abandoned and replication continues.
4. A failed merge is written to the error log with its cause, and the keys tables of the flush are dropped.

The first design asked for DuckDB's internal append; the public `Appender` is enough and avoids internal interfaces.

## Step 11. DuckDB patch for delete log records (P1), then the locator (P5 or P5b) — needs a go-ahead

- P1 is a change in `third_parties/duckdb` (`WALWriteState::WriteDelete`). The project builds DuckDB without local patches today; the owner decides between a local patch and an upstream pull request.
- Check P1 with `mysql-test/duckdb/speed-bench/delwal.py` on the patched build.

## Progress

| Step | Commit | Before | After | Ratio | Tests run |
| 0 | d94a01a | front: AppendBatch 3.64, ReadAfter 3.36, DecodeEffects filtered 2.83 us/tx; Crc32 2.36 GB/s | same (baseline) | 1.00 | spool, spool_group, events, filter_events, table_filter, ddl unit tests pass (built with g++ directly, no MariaDB SDK on this host) |
| 1 | d6ecb22 | one pending-batch check in live mode: ReadAfter 20.60 ms (11 MiB, 6000 records) per loop wake | PendingBytes 3.9 us (index only, no file reads) | 0.0002 | spool unit test incl. new PendingBytes case (empty, partial, capped, equals ReadAfter) pass; `plugin.cc` change not compiled and python integration tests not run: no MariaDB SDK or server on this host |
| 2 | 10edacc | Crc32 2.15 GB/s; ReadAfter 4.31, DecodeEffects filtered 3.83 us/tx (noisy session) | Crc32 5.14 GB/s; ReadAfter 3.49, filtered 3.68 | Crc32 2.39x; ReadAfter 0.81; filtered 0.96 | all six step-0 unit tests pass unchanged. Pure zlib made small-event CRC (filtered decode) 1.25x slower, so inputs under 256 bytes keep the table code; same values |
| 3 | 16c58d9 | AppendBatch 3.62, ReadAfter 3.48 us/tx | AppendBatch 1.60, ReadAfter 1.64 (includes step 2 CRC gain) | 0.44 / 0.47 | six step-0 unit tests pass; spool_test gained `Layouts` (record-by-record Append and AppendBatch give byte-identical segments across rotation; batch and one-by-one reads of both) |
| 4 | 5322e30 | AppendBatch held the spool mutex across write and fsync; ReadAfter and Last across pread | no write, fsync, pread or unlink under the main mutex (review); a second mutex serialises appenders | n/a (not visible in front) | spool, spool_group, events, filter_events, table_filter, ddl and crc32 unit tests pass; `spool_group_test` `Visibility` asserts that readers do not block and see only the old durable state during fsync (see the commit); `spool_test` `ConcurrentDiscard` writes through two appenders while a reader reads and discards, and passes under ThreadSanitizer |
| 5 | 8ec498b | DecodeEffects filtered 2.79, legacy 0.55 us/tx | filtered 2.27, legacy 0.37 (cumulative with steps 2 to 4) | 0.81 / 0.67 | spool, spool_group, events, filter_events, table_filter, ddl and crc32 unit tests pass; `filter_events_test` covers the format cache and the error parity of the range walker with `Events()` |
| 6 | a1eace3 | stored backlog of 1.11M tx onto fresh tables (8 x 200k rows, apply hold, 5 runs each, interleaved), base `origin/cdc-apply-speed`: median 124,436 tx/s (range 104,034 to 128,581), 23.2 cpu-us/tx | steps 1 to 6 together: median 226,048 tx/s (range 185,698 to 227,013), 17.9 cpu-us/tx | 1.82x (cumulative, step 6 alone not isolated) | spool, spool_group, events, filter_events, table_filter, ddl and crc32 unit tests pass; the staged-apply test gains an `accumulate` scenario (live reader, small batches, accumulation on) |
| 7 | this commit | no thread setting in the recommended settings | `duckdb_max_threads` rule added, worded as a precaution (experiment 11 showed no effect on a backlog drain) | n/a | documentation only |
| 8 | 0bd4e3d | one table the native decoder cannot read sent the whole batch through BINLOG | only the statements of such tables (and statements that share a row statement with them) go through BINLOG; the rest stays native | n/a (sysbench tables are all native; drain on the final code 214,784 to 227,231 tx/s, table hashes equal) | staged-apply scenarios `mixed` (unsupported types next to native tables, a statement that spans both), `flip`, `workerfail` and `rowsnopipeline`; unit tests as before |
| 10 | 4dd0ee7 | native rows staged in one DuckDB table per worker, table and batch, then a window query picks the winners | rows kept in memory, winners picked in C++, one keys table per target per flush, text keys compared by bytes | CPU per transaction in the backlog drain 18.8 -> 7.9 us (median of 5, same fixture); rate 214,004 tx/s median (range 186,492 to 241,057, the apply thread is the limit) | staged-apply scenarios `nativekeys` (text, composite, floating point, case-insensitive and accent-insensitive keys, including an update of one of two keys that are equal for DuckDB), `mergefail` (a merge that fails on the second table after the first was written: nothing of the flush is kept and the checkpoint does not move) and `accumulatenative`; unit tests as before. Reviewed by Sonnet and Opus |
| 11a (P1) | this commit | one WAL record per touched vector of every delete: 10M-row table, 23,000 scattered deletes, commit 34.3 to 35.9 ms, 408.8 KB of WAL | a DuckDB patch that combines the records: 22.0 to 22.9 ms, 181.6 KB | 0.64 commit time, 0.44 WAL bytes (3 runs, standalone DuckDB) | NOT ADOPTED, see "Decisions taken"; the patch and its programs are kept in `mysql-test/duckdb/speed-bench/` |
| final | this commit | | | | all staged-apply scenarios, `cdc_plugin_integration.py`, `cdc_batch_ready_integration.py`, `cdc_spool_group_integration.py` and the seven unit targets pass on the final tree, with the engine and the CDC module built with test hooks; the MTR suite and the sanitizer builds are recorded in "Final verification" |

## Separate measurements of steps 8 to 10

Method: `mysql-test/duckdb/speed-bench/drain.py` drains a stored backlog onto fresh 200,000-row tables, 4 injection workers, pipeline and accumulate on, native decode on, `duckdb_max_threads` 0. Each commit was built with its own CDC module and run in interleaved order, 5 runs each; the table shows the median tx/s and CPU microseconds per transaction of the whole server. Target table hashes equalled the source on all 65 runs. The machine is shared, so differences under about 10 % are noise (the same code, s8 and s9 with the setting off, differed by 10 % on the insert fixture).

| Workload | s7 (before step 8) | s8 | s9 (setting off) | s9 (setting on) | s10a | s10b (setting off) | s10b (setting on) |
|---|---|---|---|---|---|---|---|
| Standard write mix, 1.11M tx, all tables native | 227,161 / 17.6 | 227,500 / 17.7 | 227,287 / 17.8 | not run | 227,110 / 17.5 | 257,482 / 7.0 | not run |
| One of 8 tables has a DECIMAL column, 1.21M tx | 94,652 / 53.2 | 211,705 / 22.4 | not run | not run | not run | 234,850 / 12.6 | not run |
| Insert-only, 3.91M tx | not run | 454,082 / 6.1 | 500,322 / 6.0 | 501,298 / 5.5 | not run | 606,355 / 3.0 | 538,079 / 2.7 |

What each change did, by itself:

- **Step 8 (per-table BINLOG fallback):** 94,652 to 211,705 tx/s (2.2 times) and 53.2 to 22.4 microseconds of CPU per transaction when one table out of eight cannot be decoded natively. No change when every table is native.
- **Step 9 (skip the DELETE for insert-only keys):** CPU per transaction 6.0 to 5.5 microseconds (8 %) on an insert-only stream; the rate difference is inside the noise because the apply thread is the limit there. No effect on the write mix.
- **Step 10a (stage tables dropped on a thread):** no measurable effect on either workload.
- **Step 10b (winners in memory):** CPU per transaction 17.5 to 7.0 on the write mix (2.5 times less, s10a to s10b) and 6.1 to 3.0 on the insert stream (s8 to s10b); rate 227,110 to 257,482 on the write mix and 454,082 to 606,355 on the insert stream (about 1.2 times). On the insert stream the setting from step 9 lowered CPU by 10 % again (3.0 to 2.7) and its rate (538,079) is inside the noise of the setting off (range 521,068 to 633,959).
- The step 7 to step 10b total on the write mix is 227,161 to 257,482 tx/s, 1.13 times; the 1.8 times of row 6 of the table above came from steps 1 to 6.

## Experiment 11: DuckDB thread limit

Same drain on the standard fixture with the build of step 10b, 5 runs per setting, median tx/s and CPU microseconds per transaction. Table hashes were equal on every run.

| Cores | `duckdb_max_threads` | tx/s | CPU us per tx |
|---|---|---|---|
| 16 | 0 | 228,606 | 7.3 |
| 16 | 15 | 228,661 | 7.3 |
| 16 | 14 | 240,778 | 7.4 |
| 16 | 12 | 242,297 | 7.1 |
| 16 | 8 | 242,674 | 7.0 |
| 8 (server pinned) | 0 | 256,799 | 6.9 |
| 8 | 8 | 229,391 | 6.9 |
| 8 | 7 | 229,473 | 6.6 |
| 8 | 6 | 257,830 | 6.6 |
| 8 | 4 | 257,660 | 6.6 |

The runs inside one setting vary from 138k to 258k tx/s, so no setting differs from another.

### Threads and analytics, local (relative numbers)

An analytical query was run next to replication and on its own, with DuckDB's thread count varied relative to the 16 hardware threads of this machine. All numbers are ratios to `duckdb_max_threads = 0` (one thread per hardware thread) in the same session and the same order; the machine was shared, load average 2 to 22.

The query: `GROUP BY` over a 10 million row table crossed with `range(40)` (400 million rows), 2 to 6 executions per run, 3 runs per setting, medians.

| Threads | Analytics alone, ratio | Analytics next to live replication, ratio | Age p50 / p99 of replication |
|---|---|---|---|
| 0 (all 16) | 1.00 (0.70 s) | 1.00 (1.31 s) | 1 s / 3 s |
| 15 (cores - 1) | 1.01 | 1.06 | 1 s / 7 s |
| 14 (cores - 2) | 1.02 | 1.02 | 1 s / 3 s |
| 8 (cores / 2) | 1.07 | not run | not run |
| 4 (cores / 4) | 1.91 | not run | not run |
| 2 (cores / 8) | 3.69 | not run | not run |

Reading: leaving one or two hardware threads free costs analytics 1 to 6 % and does not move the age of replication (p99 3 to 7 s on a machine whose load average reached 22). Halving the thread count costs analytics 7 %; a quarter costs it 1.9 times. The rule therefore stays a number of threads, not a share of the cores: `duckdb_max_threads = cores - 1` below about 50k tx/s and `cores - 2` near 100k, never below half the cores. What this cannot show: the drop from 100k to 50k tx/s seen on a saturated host, because the source here delivers about 15 to 20k tx/s; that needs AWS.

The drain table above measures backlog replay alone, including a pinned-target series; it does not by itself establish behavior under an analytical query. The separate "Threads and analytics" table records the subsequent analytics-only and live-replication experiments, also marked done in "Rule 7" below. Those local runs did not reproduce the colleague's 100k-to-50k saturation case: the source delivered only about 15 to 20k tx/s. The high-rate overloaded AWS scenario remains untested here; the 50k/100k thread-reservation thresholds remain precautionary estimates.

## Environment of all measurements

- Machine: AMD Ryzen 7 5800X3D, 8 cores and 16 threads (SMT), governor `performance`, 62 GB of memory, Ubuntu 26.10, kernel 7.3.0-10-generic. It is a desktop that other work shares (a `llama-server` on the GPUs, a browser, builds, an LLM broker), so the load average was 3 to 12 when idle and above 30 during the live runs. Differences under about 10 % are noise.
- Software: MariaDB 13.2.1 (`/usr/sbin/mariadbd`, Ubuntu build) for source and target, DuckDB v2.0.1 (`8d78114e`, unpatched), gcc 15.3, cmake 4.3.4, sysbench 1.0.20, RelWithDebInfo builds; the DuckDB library was built once and reused for every commit.
- Storage: fixtures, spool and target data directories on ext4 over LVM (`/`), not on tmpfs, so fsync is real; `/tmp` is tmpfs and holds only test artifacts.
- Source server: 8 GB InnoDB buffer pool, 2 GB redo log, `innodb_flush_log_at_trx_commit=0`, `sync_binlog=0`, ROW binlog with FULL images, TLS to the reader.
- Target server and CDC settings: `duckdb_cdc_inject_workers=4`, `duckdb_cdc_apply_pipeline=ON`, `duckdb_cdc_apply_accumulate=ON`, `duckdb_cdc_native_decode=ON`, `duckdb_cdc_checkpoint_wal_bytes=268435456`, `duckdb_cdc_vacuum_swap=ON`, `duckdb_cdc_vacuum_every=4`, `duckdb_cdc_batch_bytes=33554432`, `duckdb_cdc_batch_timeout_ms=200`, `duckdb_memory_limit=16 GB`, `duckdb_checkpoint_threshold=16 GiB`, `duckdb_disabled_compression_methods=dict_fsst,fsst`, `duckdb_max_threads=0` unless a table says otherwise, 256 MB InnoDB buffer pool.
- Workload: sysbench `oltp_read_write` with selects off (index update, non-index update, delete plus insert), 8 tables of 200,000 rows, 32 threads for 60 s to create the backlog (1.11 million transactions); the DECIMAL fixture adds a `DECIMAL(10,2)` column to `sbtest1` on the source only; the insert fixture uses `oltp_insert` (3.91 million transactions). Drain runs apply the stored backlog with `duckdb_cdc_apply_hold` released, 4 to 5 interleaved runs per variant. Live runs offer 15,000 transactions per second for 60 s to a replica that has caught up.
- Tool: `mysql-test/duckdb/speed-bench/drain.py` (`prepare`, `drain`, `live`); table hashes of the target are compared with the source after every drain run and were equal on every run reported here. Until 2026-12-06 the hash covered `id`, `k`, `c` and `pad` only; the DECIMAL fixture was then drained again with a hash over all columns and the `amount` column of `sbtest1` was equal on all five runs (median 249,520 tx/s with a quiet machine).

## Results of steps 1 to 7, one by one

Each commit was built with its own CDC module (the engine is the same code) and run in interleaved order. With four drain runs the median is the mean of the two middle values.

| Build | Drain, tx/s (median of 4) | Drain, CPU us per tx | Live at 15k tx/s, CPU us per tx (median of 3) | Live, data age p50 |
|---|---|---|---|---|
| s0, the branch before this plan | 128,607 | 22.6 | 80.7 | 1 s |
| s1, no re-read of the pending batch | 130,482 | 22.8 | 61.8 | 1 s |
| s2, zlib CRC32 | 131,917 | 23.1 | 65.8 | 1 s |
| s3, one write and one read per spool range | 146,155 | 20.9 | 56.6 | 1 s |
| s4, spool mutex out of fsync and reads | 151,350 | 21.1 | 57.9 | 1 s |
| s5, decoding without copies | 163,150 | 19.6 | 59.6 | 1 s |
| s6, decode the next batch while workers inject | 226,160 | 17.8 | 56.9 | 1 s |
| final code (steps 8 and 10 added) | 234,699 | 7.6 | 28.9 | 1 s |

Reading: step 1 lowers the live CPU by 23 % and has no effect on a drain; steps 3, 5 and 6 raise the drain rate by 11 %, 8 % and 39 %, and steps 8 and 10 together by 4 % more; step 2 and step 4 show no effect on this machine (within noise in both modes); step 10b halves the CPU again.

## Decisions taken

- A local DuckDB patch is not wanted. The patch that combines write-ahead log delete records is recorded as an idea with its measurements (`docs/cdc-ideas-not-adopted.md`) and kept under `mysql-test/duckdb/speed-bench/`; the build is unpatched.
- The key-to-row-id locator (P5) and the leaner scan (P5b) are rejected: a wrong row id is a silent wrong delete and the owner does not accept that risk.
- Changes without a measurable effect and with a risk are not in the branch: `duckdb_cdc_skip_insert_deletes` (step 9) and the asynchronous stage drop (the first part of step 10) were implemented, measured and dropped before the branch was finished.
- Step 2 (zlib CRC32) and step 4 (spool mutex out of fsync and reads) show no effect here but stay for now: the effect may depend on the machine (a slower disk, more cores). They must be measured on AWS, and if there is no effect there either they are removed, without a further decision: same code, no gain, only risk. How to measure: build the commit before and after each step ("perf(cdc): compute CRC32 with zlib for inputs of 256 bytes or more" and the commit before it; "perf(cdc): keep the spool mutex out of fsync and file reads" and the commit before it), run `drain.py drain` on the standard fixture and `drain.py live` at 15,000 tx/s, at least 5 runs each in interleaved order, and compare drain tx/s and CPU microseconds per transaction; the step is kept only if it beats the noise of the same code (about 10 % here).
- Winners are chosen in memory with the public DuckDB Appender; no DuckDB internal interface is used.
- Test hooks stay off in product builds; the engine and the CDC module check each other's API version (currently 9, including checkpoint timer integration; see `duckdb_plugin_api.h`).

## Waiting for a decision

| Item | What it needs | Notes |
|---|---|---|
| Step 2 and step 4 | Measure on AWS; remove both if neither shows an effect | Kept only until that measurement; step 4 changed one test assertion (readers no longer block during fsync) |
| P9 part 2 (split and decode in the workers in one pass) | Go-ahead | The apply thread is the limit of a drain (about 257k tx/s on the write mix); gain only in backlog mode |
| P3, spool checksum change (CRC32C) | Go-ahead for a spool format change | A format change needs a migration of existing spools |
| Early spool group flush | Go-ahead to change what `duckdb_cdc_spool_group_timeout_ms` means | Lowers latency at low load only |
| P6.1, tables of a flush in reverse alphabetical order | Decision to drop | Cannot be measured here; evidence thin |
| Memory of in-memory rows | Decide whether to count it in `duckdb_cdc_accumulate_bytes` or `duckdb_memory_limit` | The rows are outside DuckDB's buffer manager; needs an API extension |
| Collation of key columns | Decide how to treat `NOCASE.NOACCENT` style mappings | Old behaviour already differs from MariaDB; the in-memory merge keeps both keys, the BINLOG path only the last |
| Table-name case when source and target differ (`lower_case_table_names`) | Decide | Existed before; the BINLOG path and the native path register different names |
| Live mode above 20k tx/s | A source that can deliver it, or a working paced replay | The source cannot deliver more than about 20k tx/s here; `duckdb_cdc_reader_max_tps` did not pace a replay in a test (the received counter jumped to the whole backlog) |
| `duckdb_max_threads` under overload (the colleague's 100k to 50k) | A live test on AWS with a busy machine at 100k tx/s | Locally: 0, 4 to 15 threads on a drain changed nothing; analytics next to live replication costs 1 to 6 % of its time at cores-1 and cores-2 and does not move the age; the saturation case still needs AWS |
| Online compaction with the new merge on a large table | Run | Covered by staged-apply scenarios only |

## Final verification

Run on the final code of this branch, on the machine described above. Everything below was repeated after the fixes of the second review (byte comparison of text keys, the flush rule for batches joined by `Poll()`, reused table ids, the drain script), and again after the local work of the last section (the `onlinebig` and `memory` scenarios and the merge test hook); the numbers are from the last repetition.

- Unit targets, built with `g++ -O2` from the sources of every commit: `duckdb_cdc_spool_test`, `duckdb_cdc_spool_group_test`, `duckdb_cdc_events_test`, `duckdb_cdc_filter_events_test`, `duckdb_cdc_table_filter_test`, `duckdb_cdc_ddl_test` and, from step 2 on, `duckdb_cdc_crc32_test` pass at each of the nine commits that change code. `duckdb_cdc_spool_test` and the event tests also pass under ThreadSanitizer.
- Integration tests, engine and CDC module built with `DUCKDB_CDC_TEST_HOOKS=ON`, run as root against `/usr/sbin/mariadbd`: `cdc_staged_apply_integration.py` 64 of 64 scenarios, `cdc_plugin_integration.py` 72 checks, `cdc_batch_ready_integration.py` 39 checks, `cdc_spool_group_integration.py` 33 checks.
- AddressSanitizer and UndefinedBehaviorSanitizer: the engine (with the bundled DuckDB) and the CDC module were built with `-fsanitize=address,undefined`. The seven unit targets pass without a report. Fifteen staged-apply scenarios (`rows`, `ddl`, `mixed`, `flip`, `workerfail`, `mergefail`, `nativekeys`, `accumulatenative`, `accumulate`, `plans`, `compact`, `online`, `holder`, `race`) and `cdc_plugin_integration.py` (72 checks) pass with no sanitizer report in the server log. The server itself is not built with sanitizers; it poisons its own memory root, which makes AddressSanitizer report a false use-after-poison in the handler constructor, so the runs used `allow_user_poisoning=0` and `detect_leaks=0`.
- MTR suite `mysql-test/duckdb`, run with the `mtr` of the SDK against the SDK server and the built plugin: 77 tests pass, 24 are disabled by the suite, 3 need a debug build. `duckdb_monitor` first failed because its expected result said `Duckdb_version v2.0.1` while the plugin version of this branch is `v2.0.2`; the expected result now says `v2.0.2`. In one parallel run `unix_timestamp_time_zone` failed its check that `UNIX_TIMESTAMP()` of DuckDB and of MariaDB differ by less than 5 seconds; it passed in the other runs and three times alone, so it is sensitive to a loaded machine and was not changed.

## What can still be done locally

Everything below runs on the development machine; none of it needs AWS. The cost is the working time of one person, not machine time.

| # | Work | What it gives | Cost |
|---|---|---|---|
| 1 | Online compaction with the new in-memory merge on a 10 million row table: swap under a live load, a held reader snapshot, retries, table shape changes | The only large-scale check of the merge path: the staged-apply scenarios use small tables | 1-2 h, mostly machine time |
| 2 | Table-name case: the native path registers a table under the binlog name, the BINLOG path under the target name; with `lower_case_table_names` one flush can hold both and the older one can win | Fixes a real ordering bug between the two paths | 2-4 h with a test |
| 3 | Rule 7, offline: time a 10 million row aggregation with `duckdb_max_threads` 0, 8, 4 and 2 | Says how many threads analytics needs, so the rule can be a number of threads, not a guess | 30 min |
| 4 | Rule 7, under load: live replication at 15,000 tx/s next to two to four aggregations, threads 0, cores-1 and cores-2, with age p50/p99, query time and per-thread wait for a core | The scenario the colleague described, as far as a 15,000 tx/s source can show it | 1 h |
| 5 | Pace a stored backlog with `duckdb_cdc_reader_max_tps` and find out why `received` jumped to the whole backlog in the test | A way to measure live behaviour at 50-100k tx/s from a backlog, without AWS | 1-2 h |
| 6 | Measure the memory of in-memory rows (many tables, many accumulated batches) and compare it with `duckdb_cdc_accumulate_bytes`; add a counter or a warning | Makes the known limit visible instead of surprising | 2 h |
| 7 | P9 part 2: cut the batch at transaction boundaries and let each worker split, check and decode in one pass | The last large speed item: the apply thread is the limit of a drain at about 257k tx/s | 2-3 days with design and review |
| 8 | A stronger mergefail test: prove with a test hook that the first table was written before the second one failed | Turns the atomicity check from "nothing is there" into "it was written and rolled back" | 2 h |
| 9 | A test that pins the current BINLOG-path behaviour for collated keys (`NOCASE.NOACCENT`), so a future change to it is visible | Documents the difference between the two paths in a test | 1 h |
| 10 | Early spool group flush: sync and publish as soon as the previous sync finished instead of waiting for `duckdb_cdc_spool_group_timeout_ms` | Lower data age at low load; changes what the setting means | 3 h with a decision |
| 11 | CRC32C in the spool instead of CRC32 | About twice the checksum speed; the checksum is not the limit today (step 2 showed no effect) | 1 day, changes the spool format |
| 12 | The row-id locator (P5) or the leaner scan (P5b) | Removes the scan of the key column from every flush | Weeks; rejected: a wrong row id is a silent wrong delete |

### Review of that list

| # | Verdict | Why |
|---|---|---|
| 1 | Done | Five million rows, two online compactions under churn and a held reader snapshot: the data matched the source, no compaction failed, no copy was left, plain checkpoint succeeded. Details below. |
| 2 | Closed by reading the code | `NativeBatch::Build` runs its `CREATE ... SELECT` on the binlog names, so with a different case in the target the plan is unsupported and the table goes through BINLOG; the two paths cannot both write the same table in one flush. No silent loss; a test would need two servers with different `lower_case_table_names`, and the cost is not worth it. |
| 3 | Done | 10 million row aggregation: cores-1 and cores-2 cost 1-2 % of its time, half the cores 7 %, a quarter 1.9 times. |
| 4 | Done | Next to live replication at 15,000 tx/s, cores-1 and cores-2 cost the aggregation 2-6 % and do not move the age (p99 3-7 s); the saturation case needs AWS. |
| 5 | Dropped | The throttle sees the rate (logged 10,000) but the backlog was read in under 0.5 s, so it does not pace; the cause was not found. Not needed: saturation is measured with a live source on AWS. |
| 6 | Done | 20 tables, 500 rows each, accumulation of 64 KB with native decode: peak RSS 217, 219 and 219 MB over three rounds, growth of 2 MB; the limit is visible in the `memory` scenario. |
| 7 | Tried, no gain | Decoding the batch on the injection workers instead of the apply thread: 257,438 to 256,918 tx/s and 7.1 to 7.7 microseconds of CPU per transaction (medians of 5). Removed; the experiment is below. |
| 8 | Done | The merge logs each table it starts to write under the test hook; `mergefail` checks the order t then u, so the atomicity check is no longer vacuous. |
| 9 | Not done, by design | Freezing a behaviour that loses rows in a test is wrong until the collation mapping is decided. |
| 10 | Decision needed | It changes what `duckdb_cdc_spool_group_timeout_ms` means; the gain is latency at low load only. |
| 11 | Drop | No measured gain (the checksum is not the limit) for a format change and a migration. |
| 12 | Drop | Rejected earlier: a wrong row id is a silent wrong delete; the owner does not accept that risk. |

### Local plan

1. **Correctness first (1, 2, 8). Done.** `onlinebig` compacted 5 million rows twice, once with a reader holding a snapshot, and the data matched the source; the table-name case was closed by reading the code; `mergefail` now proves the first table was written before the second failed.
2. **Rule 7 (3, 4). Done.** The numbers are in "Threads and analytics, local (relative numbers)"; the saturation case moved to the AWS list.
3. **Tool (5). Dropped.** The paced replay does not limit the read (the throttle sees the rate but the backlog is read in under 0.5 s); the command was removed. Saturation is measured on AWS with a live source.
4. **Memory (6). Done.** The `memory` scenario keeps the peak at 217 to 219 MB over three rounds of 20 tables; no counter was added and the meaning of the setting was not changed.
5. **Remaining local work.** None from this list; P9 part 2 was tried and gave no gain (below).

## What is left for AWS

1. **Steps 2 and 4 on other hardware.** Step 2 (zlib CRC32) and step 4 (the spool mutex out of fsync and reads) showed no effect on this machine. Run both on a slow disk (a network volume or gp3 at its baseline) and with more cores; if there is no effect there either, remove them, as decided.
2. **Saturation.** Live replication at 100,000 tx/s next to two or four aggregations, with `duckdb_max_threads` at cores-1 and cores-2. This is the colleague's case (100k to 50k); the local source delivers only 15-20k tx/s, so it cannot be reproduced here. Report the rate, the age p50/p99 and the query time, all as ratios to the same run at `duckdb_max_threads = 0`.
3. **The branch numbers on the target hardware.** The backlog rate, the CPU per transaction and the live CPU from "Results of steps 1 to 7" and "Separate measurements of steps 8 to 10" were measured on one desktop; repeat the write mix, the DECIMAL fixture and the insert-only fixture there, with the same 5 interleaved runs and table hashes.
4. **A long run.** 30 minutes or more at a sustained rate with compaction on: memory, file growth, the length of pauses, and that the age does not drift. The local runs are one minute of live load and a backlog drain.
5. **P9 part 2 before and after**, if it is done: the same backlog and insert-only fixtures, plus the age under live load.
6. **Large-table compaction under live load**, if item 1 of the local list is not done here: a table of 10 million rows or more, a swap under a held reader snapshot and under replication.

### Large-table compaction, local

`onlinebig` in `mysql-test/duckdb/cdc_staged_apply_integration.py` (run by name, not in the default list): 5 million rows of 190 bytes (about 950 MB in InnoDB), two online compactions under churn (5,000 rows updated every 0.3 s), the second one after a reader held a snapshot over the first.

| Check | Result |
|---|---|
| Rows and keys on the replica | 5,000,000 / 5,000,000, equal to the source including `SUM(v)` |
| Online compactions | 2, first reached 121 s after the churn started, second 90 s after the reader committed |
| Failures, leftover copies | 0 / 0 |
| Reader with an open snapshot | saw all 5,000,000 rows through both compactions; no error |
| Plain `CHECKPOINT` after the swaps | succeeded |

What this does not measure: the length of the swap pause itself (only that it happened and nothing failed), a table of 10 million rows or more, and replication of a sysbench live load at the same time (the churn is a single client). Ten million rows need about twice the time and memory; the shipped cap is `duckdb_cdc_vacuum_max_table_rows = 20,000,000`.

### Memory of in-memory rows, local

`memory` in `mysql-test/duckdb/cdc_staged_apply_integration.py`: 20 tables of 500 rows, two injection workers, pipeline and accumulate on, `duckdb_cdc_accumulate_bytes = 64 KiB`, native decode on, 200 updates and 50 deletes per table per round, three rounds.

| Round | Peak RSS of the target |
|---|---|
| 1 | 217 MB |
| 2 | 219 MB |
| 3 | 219 MB |

The peak does not grow from round to round (2 MB) and stays far below the 400 MB the scenario allows. The unknown left is many more tables touched in one batch (1,000 rather than 20), where the fixed 128-row buffer per table, worker and batch dominates; the formula from the known limits predicts about 8 KB per table, worker and batch.

### Experiment: decode on the injection workers (P9 part 2)

Idea from the research: the apply thread decodes every transaction of a batch (`DecodeEffects`) and the workers then walk the same events again to inject them. Instead, the workers could decode their slice and inject from it, leaving the apply thread with reading, ordering and the DDL/format boundary.

What was built: a startup switch `duckdb_cdc_parallel_decode` (default OFF). With it on and staged apply, `Apply` first checks the spool sequence, then hands the records to the same injection workers in equal slices; each worker calls `DecodeEffects` for its records and checks the filtered-payload rules; the apply thread then walks the decoded results in order, stops at a DDL or a format change as before, validates tables and passes them to `Prepare` and the workers' inject as today. A `parallel` scenario in `mysql-test/duckdb/cdc_staged_apply_integration.py` ran the ordinary `rows` scenario with the switch on: 13 checks, pass.

Result on the backlog (8 x 200,000 rows, 1.11M transactions, 5 interleaved runs, medians):

| | tx/s | CPU us per transaction |
|---|---|---|
| Decode on the apply thread (today) | 257,438 | 7.1 |
| Decode on the injection workers | 256,918 | 7.7 |

No gain, and slightly more CPU: the hand-off, the second pass over the batch for validation and the wait for the slowest worker cancel the saving of about 2 microseconds per transaction, and the apply thread was no longer the limit at this rate. Not adopted; the switch and the code were removed. What could change the answer: a working paced replay or a source at 100k tx/s, where the front would matter more; and moving `Prepare` and the per-table checks into the workers too, which needs the per-table fallback to be decided across workers.
