# s2r drain-main, AWS 2026-12-17

Setup:
- stand arm-article (m7g.2xlarge replica), us-east-1, 8 tables x 10M rows, sysbench oltp_write_only;
- drain of 3,000,000 transactions per run;
- FSST disabled, fresh fixture;
- pair engine db24fd3 + plugin e33cfc9;
- 3 interleaved rounds per variant; values are medians [min-max].

Raw run JSONs: /home/aleksei/Projects/our_venture/cdc-bench-infra/local/artifacts/aws/htap-cdc4/bench/drain-main-a1/run_*.json

Definitions:
- applied = records/s until the replica applied everything;
- cpu = mariadbd process CPU per record over the durable window.

| variant | applied rec/s | vs base | cpu us/rec |
|---|---|---|---|
| base | 162988 [161262-165639] | 0 | 18.9 |
| all | 268208 [265770-270076] | +64.6% | 12.9 |
| all_but_key_arena | 263689 [259234-265918] | -1.7% vs all | 11.7 (durable) |
| all_but_crc32_hw | 266453 [261040-271658] | -0.7% vs all | 11.8 process (all 11.15) |
| all_but_spool_read_buffer | 268249 [267429-272153] | 0.0% vs all | 11.13 process |
| all_but_dedup_batch | 259772 [249871-265462] | -3.1% vs all | |
| all_but_known_once | 232386 [232312-234026] | -13.4% vs all | 12.8 process |
| all_but_count_single_pass | 230800 [220181-237152] | -13.9% vs all | 12.6 process |
| all_but_read_ahead | 230982 [230932-231310] | -13.9% vs all | 12.3 process |
| w1 / w2 / w8 inject workers (base) | 164610 / 163732 / 161198 | within 1% of base (w4) | |
| sql_base (native_decode=OFF) | 80630 [79999-80973] | | 68.8 process |
| sql_stage_clear_batch (native_decode=OFF) | 80296 [80092-80739] | -0.4% vs sql_base | 68.9 process |

## Per-record phase times from plugin counters (ns/record, medians)

all vs all_but_crc32_hw:
- read_ahead_us (spool read done in the read-ahead thread): 698 vs 1369;
- process_cpu: 11150 vs 11794;
- merge_us: 2083 vs 2269.

all vs all_but_spool_read_buffer: every counter is the same within noise:
- process_cpu 11150 vs 11126;
- read_ahead_us 698 vs 695.

all vs all_but_key_arena:
- merge_us 2083 vs 2275;
- commit_us 1013 vs 1239.

all vs all_but_read_ahead: spool_read_us on the reader thread is 6 vs 646.

sql_base vs sql_stage_clear_batch:
- clear_us 801 vs 710 (stage clear is about 1% of 68.8 us/record; injection_work_us is 45413);
- process_cpu 68815 vs 68896.

## Durable window

FORCE CHECKPOINT after the drain is bimodal:
- In runs where a background checkpoint completed during the drain (checkpoint_contended=true), FORCE CHECKPOINT takes 0.4-0.9 s and the durable rate is about 245-251k.
- Otherwise it takes about 5 s and the durable rate is about 185k for all.

Compare durable rates only on uncontended runs:
- all 185-188k;
- all_but_known_once, all_but_count_single_pass, all_but_read_ahead about 167k;
- base about 129k;
- sql_stage_clear_batch 71.0k vs sql_base uncontended 70.4k.

## Live at 5500 tx/s, default settings, no experiment switches

- The replica keeps up: applied median 5640 tx/s against source median 5493.
- Apply lag median 0 s, p95 2 s at 1 s resolution.
- Commit age median 0.89 s, p95 1.89 s.
