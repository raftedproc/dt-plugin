# Ideas that were measured and not adopted

Two optimisations were implemented far enough to be measured and then left out of the branch. Each section keeps the measurements, the reasons and what would bring it back.

## Delete replaced rows by DuckDB row id instead of scanning the table

Status: abandoned prototype. Not on any shared branch.

### 1. Summary

The replica applies MariaDB changes into DuckDB tables. Each flush first deletes the old version of every changed key, then inserts the new version. The delete is a SQL semi-join that scans the whole table. The idea: keep a map from key to DuckDB row id inside the plugin and delete those rows through DuckDB's storage API, so no scan happens.

It was tried because the flush is the serial step that limits the replica, and the delete scan looked like its biggest part. The verdict:

- Not merged. The code lived on a local prototype branch only.
- The measured gain is small. In one paced-replay run the sustained apply rate was about 58.0k transactions per second with the SQL delete and about 56.9k with the row id delete. The difference is inside one-run noise.
- The prototype is unfinished. A test written to reproduce open review findings fails on the last commit, and a rewrite of the map code was in progress when work stopped.
- The reason the gain is small is measured: on these tables the delete is only about a third of the DuckDB part of a flush, and the commit is the largest part.

### 2. The problem

The replicated tables have no index. Each flush runs, per table, a statement of this shape:

    DELETE FROM t WHERE pk IN (SELECT pk FROM stage)

DuckDB answers it with a scan of the whole table, dead rows included. A dead row is a row that was deleted but not yet removed from storage. Dead rows are removed only by a vacuuming checkpoint or by compaction, so between those the tables grow beyond their live size.

Numbers and their conditions:

- Row counts including dead rows were 10.4M to 14.2M per table for 10M live rows (final report, replica with no queries, 8 tables).
- At the ceiling (a paced step that offered 90k transactions per second, 62.9k applied) the server process used about 362 % of 800 % CPU (mean of one-second samples over 60 s). No thread was at 100 %. The disk was not the limit (utilisation 18-19 %). So the limit is the ordered apply path, not total CPU.
- In the committer, flushing took about 40-50 % of the time and committing about 25-40 % (one-second samples of the committer phase, replay steps of 60k to 90k transactions per second, about 13 samples per step).
- CPU per applied transaction was about 58 us at the ceiling against about 31 us in a fresh-table drain.
- In a pipelined drain of 3M transactions (4 injection workers), flush plus commit used about 48 us of CPU per transaction out of 91 us for the whole process, which is 53 %. Injection through the server took 36 %. This is a reading from one run with thread roles inferred from thread ids.
- Profile hot spots in the delete: row-version visibility checks on deleted rows (7.5 % of CPU) and the key filter of the delete (6.9 % and 3.5 %).
- An estimate, not a measurement: the scan may be up to 75 % of the delete's CPU, because the scan is the parallel part and the wall-clock timing hides it across 8 threads.

So the delete scan is a plausible limiter by CPU. The prototype was built to find out whether removing it raises the sustained rate.

### 3. The idea and the options

Delete through the storage API: the plugin knows which row id holds each key, calls DuckDB's table delete with a sorted list of row ids, and never scans.

Options considered:

(a) Key to row id map in the plugin, delete through the table delete call. Chosen.
- No scan. Cost per deleted row is one hash lookup plus DuckDB's per-row delete marker.
- Memory: open addressing, 16 bytes per slot (8-byte key, 8-byte row id), about 1.5 to 2 slots per key. That is about 2 to 2.7 GB for 80M keys (estimate from the design, the real byte size was not measured).
- Measured: the delete step ended roughly equal to the SQL delete in a direct C++ test (section 5).

(b) A DuckDB ART index (a real PRIMARY KEY) on the key. Not chosen.
- Measured in a standalone test (one 10M-row table, 8 threads, dead rows built up with checkpoints suppressed): with 18k keys per flush the delete took 15 ms with a primary key and 13 ms without at no dead rows, and 49 ms against 47 ms at about five times dead rows. The delete still walks the table.
- Insert became 4-5 times slower (29 against 6 ms at 18k keys, 103 against 20 ms at 73k keys), and CPU per flush rose by 30-140 %.
- The index plan for this delete was not captured; "the index is not used" is inferred from the timings and from DuckDB using an index only for constant filters.
- An index scan would need a constant IN list and a raised index scan limit, and the index is written at every checkpoint.

(c) SQL `DELETE ... WHERE rowid IN (SELECT ...)`. Not chosen.
- Measured: the delete step went from 109 ms to 87 ms, about 20 % less, with process CPU 834 ms against 687 ms (component benchmark, section 5).
- DuckDB prunes row ids by row group and vector, but random keys land in almost every vector, so little is pruned.
- It still needs to know the row ids, which means a map or a lookup scan.
- A read of only the tail, `WHERE rowid >= N`, is pruned well: 2.4 ms for 23k rows of 12.8M. That fact is used by the map to catch up with new rows.

Why (a): it is the only option that removes the scan. (b) makes insert dearer and does not help the delete. (c) saves too little.

### 4. Design in detail

#### 4.1 The map

- One map per replicated table. Key type: one integer primary key. Other tables use the SQL path.
- The map is a cache, never the source of truth. It can be dropped at any time and rebuilt.
- Layout: two parallel arrays (key, row id) with linear probing, a hash of the key multiplied by a large odd constant, and backward-shift deletion so no tombstones are needed. The smallest 64-bit integer is the empty-slot marker, so that key value is not supported and makes the table ineligible.
- Toggle: a dynamic variable with three values. 0 uses the SQL delete (default). 1 deletes by row id. 2 deletes by row id and checks every row against its key before deleting (test mode).
- Status counters: rows deleted by row id, fallbacks to SQL, map rebuilds, total rebuild time in microseconds, number of keys in the maps.

#### 4.2 When the map is built or dropped

- Built by a scan `SELECT key, rowid FROM t` at the first flush of a table after the toggle is turned on.
- Dropped and rebuilt after a compaction swap (explicit invalidation, because the swap replaces the table's storage).
- Dropped after any flush that fell back to SQL, because that flush changed rows the map did not follow.
- Dropped when the validity check fails (section 4.4).
- Lost on restart; the map lives in memory only and is rebuilt at the first flush.
- Changing the toggle drops all maps.

#### 4.3 How row ids move, and why they are stable during a flush

- New rows are appended at the table's next row id. A delete leaves a gap and does not renumber anything.
- Row ids move only when a checkpoint vacuums deleted rows, that is when it merges row groups.
- Argument, taken from reading DuckDB's source (not tested by a fault injection): a vacuuming checkpoint needs the exclusive vacuum lock of the table, and every transaction that inserts or deletes holds that lock shared until it ends (in `DuckTransaction::SetModifications`). The flush therefore first runs `DELETE FROM t WHERE false`. That statement modifies nothing but takes the shared lock, so from then on a vacuum cannot run until the flush transaction ends. Checks made after this point stay true until the commit.
- A second reading, related to compaction: a vacuum also needs that no older snapshot is alive, otherwise the checkpoint silently becomes the non-vacuuming kind. That only reduces vacuums, it does not make them unsafe.

#### 4.4 Checks before the map is used

At each flush, after the lock step:

1. The table object must be the same one the map was built for.
2. The table's total row count and next row id must equal what the map expects. Only the applier appends, deletes change neither number, and a vacuum changes at least one. A mismatch means the map is stale.
3. Every target row id must be below the next row id.
4. In mode 2 only: every target row id must be visible to the transaction (`CanFetch`), and the key stored at that row id is fetched and compared with the expected key.

Any failure: nothing is deleted by row id, the SQL delete runs for that table, the map is dropped and the fallback counter goes up.

#### 4.5 The delete itself

- The keys to remove are read from the stage table (`SELECT DISTINCT ... FROM stage`).
- Row ids found in the map are sorted ascending and passed in chunks of one vector (2048 ids) to the table delete call with a delete state.
- Sorting matters. Unsorted ids made DuckDB mark deletes row by row and the commit time tripled in the direct C++ test.
- If the delete reports fewer rows than asked, the flush fails and the map is dropped.
- The deleted keys are removed from the map. The insert that follows is the normal SQL insert.

#### 4.6 After the commit

- First version: the rows the flush inserted were read back with `WHERE rowid >= previous next row id` under the shared lock in a separate transaction. The number of rows read must equal what the insert reported and the totals must match, otherwise the map is dropped. The new keys then enter the map.
- This read-back cost about 55 ms per flush for 8 tables in the direct C++ test.
- The later (unfinished) version drops the read-back and catches up at the start of the next flush instead (section 6).

#### 4.7 Memory and limits

- Memory: see section 3. In the replica test the maps held 80.0M keys at the end.
- Rebuild by a full scan: 6.5-6.8 s for 8 tables of 12.6M rows with a standard unordered map in the C++ test. In the replica test 53 rebuilds (first flush and after compactions) took 53.6 s in total, about 1 s each, on the committer path.
- Limits: one integer primary key per table. Only the applier may write the replicated tables. An append by another writer is caught by the row count check, but an in-place change or an outside delete is not. DDL on the key column is not handled; the map is dropped only if the table object itself changes.

### 5. What was measured

#### 5.1 Component benchmark, SQL only

Condition: standalone DuckDB 2.0.1 (the same version as the vendored one) on a build host, 8 tables of 10M rows shaped like sysbench tables, about 2.6M dead rows per table, a flush of 61k transactions (about 22.9k keys per table, the size of a flush at the replica's ceiling), 8 threads. Mean of 4 flushes after one warm-up.

| variant | DELETE (8 tables) | INSERT (8 tables) | COMMIT | process CPU |
|---|---|---|---|---|
| SQL semi-join DELETE | 109 ms | 66 ms | 149 ms | 834 ms |
| SQL `DELETE WHERE rowid IN (SELECT ...)` | 87 ms | 62 ms | 151 ms | 687 ms |

The delete is about a third of the DuckDB part (109 of 324 ms). The commit is the largest part.

#### 5.2 Direct delete in C++

Condition: a small program linked against the plugin's DuckDB, same 8-table database and flush shape, mean of 4 flushes after a warm-up, milliseconds per flush over 8 tables. The build host was shared with another compile (load about 27), so commit times swung between 160 and 290 ms for the same variant.

| variant | delete step | of which table delete | of which CanFetch | insert | commit | read-back after commit | total |
|---|---|---|---|---|---|---|---|
| SQL semi-join, first run | 117 | - | - | 70 | 166 | - | 353 |
| SQL semi-join, second run | 116 | - | - | 70 | 273 | - | 459 |
| row id, 2048 per call, unsorted | 234 | - | - | 82 | 571 | 56 | 943 |
| row id, sorted | 167 | - | - | 76 | 291 | 54 | 587 |
| row id, sorted, one call per table | 165 | 19 | 50 | 77 | 249 | 54 | 545 |
| row id, sorted, one call, no CanFetch | 120 | 23 | 0 | 73 | 161 | 56 | 410 |

Findings:
- DuckDB's own delete of 183k rows takes about 20 ms. The steps around it (the no-op delete that takes the locks, the key list query, the map lookups) cost about 95 ms. So the delete step ends equal to the semi-join (about 120 against 116 ms), and the read-back adds about 55 ms.
- The semi-join scans 12.6M rows per table in about 14 ms with 8 threads. At this table size the scan is not the expensive part.
- The per-row visibility check cost about as much as the delete itself (50 ms), so mode 1 skips it and only mode 2 keeps it.
- Expected effect on the replica from this benchmark: none, or slightly negative.

#### 5.3 Replica test

Condition: paced replay of a backlog, not live load and not a drain. The source wrote without a rate limit for the whole run (24 x 32 threads, 79.7M transactions at 53.2k per second over 1500 s, first 200 s as a head start). The replica reader was limited by a rate variable that was changed in place. The toggle was switched in place, 0 first and then 1. A step counts as "holds" if the reader got at least 95 % of the rate and the pending count (received minus applied) had a slope of at most 3 % of the rate over the last 25 s of a 30 s step. One-second samples. Mode 2 was not measured. One run only.

| toggle | bisect, 30 s steps | confirmation at the bisect edge, 180 s, window 169 s |
|---|---|---|
| 0, SQL delete | holds 55k and 60k; behind 62.5k and 65k | at 60k: behind. Applied rate mean 58.0k per second, pending slope +2.5k per second, data age mean 4.8 s and max 10.2 s, longest stop 4.2 s |
| 1, row id delete | holds 55k and 65k; behind 67.5k, 70k, 75k | at 65k: behind. Applied rate mean 56.9k per second, pending slope +8.4k per second, data age mean 14.2 s and max 27.0 s, longest stop 3.1 s |

Reading:
- Both confirmation runs fell behind, so 30 s steps overstate the edge.
- The sustained apply rate is about 57-58k per second with either setting. No gain is visible.
- With toggle 1: 181.9M rows were deleted by row id, 0 fallbacks, 53 map rebuilds, 80.0M keys at the end.
- Correctness gate: after the run and the drain, the full-table hashes of all 8 tables matched the source, and the row count equalled the distinct key count (10M per table). A gate taken just before the run reported a difference on all 8 tables with equal row counts. That was after other sessions' interrupted runs had restarted the replica. The same tables matched afterwards, so the first gate was most likely taken while data was still moving. This is not determined.
- Not done on the replica: a kill -9 test with the row id path, a key type matrix, a TRUNCATE test, the review fixes.

#### 5.4 Why the gain is bounded

- The commit is the largest part of the flush (149-151 ms against 109 ms for the delete in 5.1), and the row id path does not change it.
- The delete is about a third of the DuckDB part. Removing all of it would shorten the DuckDB part by at most a third.
- Random keys touch almost every vector of the table. The delete's per-vector work (marking deletes, visibility bookkeeping) remains even when no scan is needed. Sorted row ids helped, but the marking cost stays.
- The SQL form with row ids saves only about 20 % of the delete.
- The work around the delete (locks, key list, map lookups, read-back) costs about as much as the scan it replaces at 10M rows per table.
- The scan cost grows with table size and dead rows. At 10M rows per table with about 2.6M dead rows, it is not large enough.

Conclusion: the full-table scan does not limit the flush on these tables. Removing it did not raise the sustained rate.

### 6. Why it was dropped and what is unfinished

#### 6.1 Open review findings

A test program (`duckdb_cdc_rowid_test`) was written to reproduce the review findings against the map code. Its commit says it fails on that commit. The test code and map code could not be rebuilt and run when this document was written, so the pairing below is from reading the test cases and the committed map code. It is not from a fresh run. Each item is a case the test exercises:

1. Row deleted outside the applier. The row count and next row id do not change on a delete, so the map still points at the dead row. In mode 1 nothing checks it. The table delete then removes fewer rows than asked, which throws, and the exception is not caught in the flush path. The test expects no exception and a correct final state.
2. Whole-table delete or TRUNCATE without telling the map. Same cause: counts are unchanged, row ids are stale. The test runs it with and without the reset hook.
3. Rolled back flush. The map erases deleted keys right after the row id delete, before the commit. If the transaction rolls back, for example because the insert failed on a NOT NULL column, or another table's part of the flush failed, the rows are still in the table and the counts are unchanged, so the map stays "valid" but has lost those keys. A later flush would then skip the delete for them and leave a duplicate. The test covers a failed insert and a rolled back flush of another table.
4. Duplicate keys already in the table. The build overwrote the earlier row id with the later one, so one old row stayed. The test seeds duplicates and expects the delete to remove both.
5. Keys cast to a 64-bit integer. DECIMAL(4,1) key 1.5 casts to 2 and collides with other keys. VARCHAR keys '7' and '007' cast to the same integer. Other key types (date, UUID, 128-bit integers, unsigned 64-bit, double) are also unsafe. The test has cases for each. The later code accepts only the integer types up to 32 bits and signed 64 bits.
6. The smallest 64-bit integer as a key. It is the empty-slot marker. The test expects the table to be given up once, not rebuilt on every flush.
7. Recreated table. The table was identified by its storage pointer only. A dropped and recreated table can reuse an address. The test drops and recreates the table eight times with different content.
8. Exception after the commit. If the connection factory throws in the post-commit step, the exception escaped. The test expects it to be swallowed and the next flush to work.
9. Random workload with vacuum. 60 flushes of random puts, removes, sweeps of ranges and forced checkpoints on tables with small row groups (2048 rows), compared against an in-memory model after each flush. It checks that the total row count and next row id are enough to detect a moved row id. The later code added a snapshot of the row group layout to the check, which suggests the two counters alone were not enough. That is an inference from the diff, not a reproduced failure.
10. Mode change in the middle of a run, and maps that must be dropped when the toggle changes.

#### 6.2 The bug fixed in the first build

The first build used the row count as the base for rows a flush inserts. New rows are appended at the next row id, which is larger than the row count once a checkpoint has left gaps behind vacuumed rows. So row ids of new keys were wrong after a vacuum. The fix tracks the next row id and checks it together with the row count.

#### 6.3 What the uncommitted edits were trying to do

The working tree held a rewrite of the map module, not finished and not confirmed to pass the test. In plain words:

- The map is built in slices of about 2M row ids at a time (the slice size is a constructor argument), by scanning `rowid >= scanned AND rowid < end`, instead of one scan that blocks the committer for about a second.
- Until the map covers the whole table, the flush uses the SQL delete.
- At every flush the map catches up by scanning only the new tail, so the post-commit read-back is removed.
- A snapshot of the table is kept: table entry, catalog object id, storage pointer, total rows, next row id and the list of row group start and count. The map continues only if the new snapshot is a pure growth of the old one: same table, same row group starts, every group but the last unchanged, the last only larger, and total growth equal to next row id growth. Any vacuum or table replacement breaks that, and the map restarts.
- Deleted keys are erased from the map and the table is marked "flush open". If a flush never reached the commit hook, the next flush drops the map. That addresses finding 3.
- A table becomes ineligible, permanently, for a non-integer key, an index, a duplicate key found in the scan, an unsupported key value, or any error in the scan.
- Errors inside the delete or the scan are caught and turned into a fallback to SQL.
- A method returning the map size in bytes was added.
- Temporary debug output (an environment variable) was added in both the map code and the test to compare the map against a full scan and print layouts.

Whether this version passes the whole test is not known.

### 7. If someone picks it up

Preconditions that would make it worth trying:

- The delete share of the flush must be well above a third. That needs larger tables, more dead rows, or a flush where the commit is small. The standalone numbers say the delete scales with table size and dead rows while the commit does not.
- Fewer vectors touched per delete: keys that sit close together in row id order, or far fewer keys per flush relative to table size. With random keys the per-vector cost stays.
- The flush must still be what limits the replica. If the committer waits for something else, nothing here helps.
- A check on a large table (hundreds of millions of rows) that the map-based delete step stays flat while the SQL delete step grows. This is a standalone test and needs no replica.
- Acceptance bar, from the single run above: a clear gain in sustained applied rate over the SQL delete, in repeated runs, not inside one-run noise.

Acceptance test plan:

- Correctness gates:
  - Run the 10 test cases above, in modes 1 and 2, and make them pass.
  - Mode 2 on the replica for a full run with zero fallbacks that are not explained. Count fallbacks and compare against compactions.
  - After each run and drain, compare full-table hashes and row counts against the source for every table.
- Crash safety: kill -9 of the server during flushes with the row id path, repeated at different phases (flushing, committing). After restart the tables must match the source after catch-up. The map is memory only, so it must rebuild.
- DDL: TRUNCATE, DROP and CREATE of a replicated table, ALTER on the key column, a table with a second writer, a table swapped by compaction.
- Types: a matrix of key types (all integer sizes signed and unsigned, decimal, varchar numeric strings, date, UUID, 128-bit). Only integer types may use the map.
- Memory: record resident memory and the map byte size at 80M keys against the 2 to 2.7 GB estimate, and watch memory over a long soak.
- Rebuild cost: total and per-rebuild time on the committer path, and the longest stop of the applier.

Risks:

- A wrong row id is a silent wrong delete. Stale maps are the main risk. The checks above are layered because no single check is complete.
- The code uses DuckDB internal C++ interfaces (table delete, fetch, next row id, row group layout). They change between DuckDB versions, so every DuckDB upgrade needs the test program rerun.
- The vacuum-lock argument rests on reading one DuckDB version. A different version needs the argument re-checked.
- Memory use of 2 to 2.7 GB for 80M keys competes with DuckDB's own memory limit.
- Another writer on the tables, or any outside change, silently invalidates the map unless a check catches it.
- Compaction swaps and restarts force rebuilds on the committer path, which is a stop of the applier.

### 8. Pointers

These are local only and may be deleted. The algorithm above is meant to be enough to rebuild without them.

- Branch: `cdc-rowid`, cut from the branch that held the final CDC changes (commit 3644fa7, "Compact deleted rows from CDC tables between batches").
- Commits on the branch, oldest first:
  - be08836: the first version of the delete by row id from a key map, with the toggle (inside the delta appender).
  - 20bdf75: track the next row id (the fix in 6.2).
  - 578cdc0: sort row ids ascending, check visibility only in mode 2.
  - f236450: move the map code into its own module, no behaviour change.
  - 70b8e00: add the test program that reproduces the review findings (fails).
- Files: the map module (a header and one source file), its test program (an extra CMake target built only on request), and the delta appender, which calls the map once per table in the flush and once after the commit.
- Uncommitted on top of the last commit: the rewrite in 6.3, in the map module, its header, the test, and a two-line removal in the delta appender.
- Hooks in the flush: before the first table, take the map's mutex and let it drop stale maps (`BeginFlush`); per table, ask the map to delete (`Delete`, which returns whether it handled the table) and run the SQL delete if it did not; after the commit, call the post-commit hook (`AfterCommit`); on a compaction swap or table drop call `Forget`.
- Build host copies of the standalone benchmark programs and the raw replica data may no longer exist. The tables above are the record.

## Combine DuckDB write-ahead log delete records

Status: measured on a prototype, not adopted. A local DuckDB patch is not wanted. The patch and its programs are kept for a possible upstream pull request.

### 1. Summary

The replica commits one DuckDB transaction per flush. When the flush deletes keys from a large table, DuckDB 2.0.1 writes one write-ahead log record for every 2,048-row vector that holds a deleted row. Each record builds its own serializer, memory stream and checksum. A patch that collects the row ids of consecutive delete entries of the same table into one record of up to 2,048 ids cut the commit of a scattered delete by about a third and the log bytes by more than half. The log format does not change.

### 2. The problem

Where the cost is, in `DuckTransactionManager::CommitTransaction` and `WALWriteState::WriteDelete` (`src/transaction/wal_write_state.cpp`):

- The commit holds the per-database log lock while it writes the log, so the flush of one database cannot overlap another commit.
- A delete creates one `DeleteInfo` per touched vector. `WriteDelete` turns each into one `DELETE_TUPLE` record through `WriteAheadLog::WriteDelete`.
- 23,000 scattered keys of a 10 million row table touch thousands of vectors, so thousands of records of about 75 bytes each are written one by one.

### 3. The change

`WALWriteState` keeps a chunk of pending row ids. `WriteDelete` appends the ids of its `DeleteInfo` to the chunk and the chunk is written as one record:

- when it would exceed 2,048 ids;
- when the table changes (before the new SET_TABLE record);
- when an entry of any other kind follows (catalog, insert, update, sequence value);
- at the end of `UndoBuffer::WriteToWAL`, through a new `WALWriteState::Flush()`.

The patch is `mysql-test/duckdb/speed-bench/wal-combine-delete-records.patch` (three files, about 30 lines). Replay already deletes every row id of a chunk (`ReplayDelete` calls `DataTable::Delete`, which splits ids by row group and vector), so an unpatched DuckDB reads a patched log and the other way round.

### 4. What was measured

Standalone DuckDB 2.0.1, `walbench.cc`: a table of 10 million rows with a primary key, eight transactions that each delete 23,000 scattered keys, the commit timed alone, three runs of each build.

| | Commit (median of the last six) | Log bytes of one commit |
|---|---|---|
| Unpatched | 34.3 to 35.9 ms | 408.8 KB |
| Patched | 22.0 to 22.9 ms | 181.6 KB |

That is 0.64 of the commit time and 0.44 of the log bytes. One of three patched runs was noisy (24 to 48 ms) because the machine was shared.

`walreplay.cc` writes a transaction, kills the process before a checkpoint and reads the database again. The row count and the sums were equal for all four combinations of patched and unpatched writer and reader, on a 3 million row table with deletes, updates and inserts in one transaction and on two more tables with interleaved deletes, a temporary table and exact multiples of 2,048 ids.

In the CDC replica the backlog drain onto fresh 200,000-row tables did not change (214,103 transactions per second unpatched, 215,106 patched, median of five, equal table hashes in all ten runs). Those tables have only about a hundred vectors each, so there is little to combine.

### 5. Why it was not adopted

- It is a local patch to a pinned third-party source tree. The build then has to apply it to the submodule (the project builds DuckDB without local patches), and the submodule shows as modified.
- The gain appears only on large tables with scattered deletes. It was not shown on the replica itself.
- The first estimate in `docs/cdc-speed-research.md` (P1) said two thirds of the commit; the measurement shows about a third.

### 6. How to revive it

1. Send the patch to DuckDB as a pull request and take it with a DuckDB version bump. No project change is needed then.
2. Or apply it at build time through a cmake step (`patch --forward`, idempotent, with an option to turn it off). This was built and tested on this branch and then removed; the patch step must run again when the submodule is reset, and build directories with the option on and off must not share a submodule.
3. Before either, measure the effect on a replica with tables of 10 million rows or more and a live load, not on a drain of small fresh tables.
