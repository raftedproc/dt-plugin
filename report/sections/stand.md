## Как мерили: стенд на AWS и тестовая нагрузка

> **Коротко.** Источник и реплика стоят на отдельных машинах AWS (8 vCPU, 32 ГиБ), нагрузку подаёт третья машина. Реплика считает одну применённую транзакцию источника одной записью.
> Живую нагрузку проверили до 5 500 транзакций/с и в одном прогоне без ограничения (5 858 транзакций/с по sysbench). Накопленную очередь реплика разбирает со скоростью 163–167 тыс. транзакций/с при выключенных ускорениях и 268–281 тыс. при включённых.
> На AWS источник и реплику сверяли только по числу строк в таблицах. Значения строк сравнивает лишь интеграционный тест плагина, и в нём ускоренный путь выключен.

### Машины и диски

| Узел | Машина | Диск gp3 |
|---|---|---|
| Источник | `m7g.2xlarge`: 8 vCPU Graviton3, 32 ГиБ | 200 ГиБ, 3000 IOPS, 125 МиБ/с |
| Реплика | `m7g.2xlarge`: 8 vCPU Graviton3, 32 ГиБ | 200 ГиБ, 3000 IOPS, 500 МиБ/с |
| Клиент (sysbench) | `m7g.xlarge`: 4 vCPU, 16 ГиБ | 40 ГиБ, 3000 IOPS, 125 МиБ/с |

Зона us-east-1c, Ubuntu 24.04 для ARM (aarch64), MariaDB 13.2.1, sysbench 1.0.20. Плагин CDC забирает журнал изменений (binlog) источника и применяет его к таблицам движка DuckDB на реплике. На стенде был и узел ProxySQL (`m7g.xlarge`), в замерах репликации он простаивал.
<!-- src: terraform/envs/arm-article/terraform.tfvars (volume_iops 3000, volume_throughput 125/500/125, volume_size 200/200/40; единицы AWS gp3: ГиБ и МиБ/с); local/artifacts/aws/htap-cdc4/bench/live-5500-a-a2/run-1/meta.json; metrics/reports/pilot-live-a2.md (prx cpu_busy p50 0.45 %) -->

{{diagram:aws-stand}}

### Настройки серверов

| | Источник (InnoDB) | Реплика |
|---|---|---|
| Буфер InnoDB | 20 ГиБ | 1 ГиБ |
| Журнал | redo 4 ГиБ, `innodb_flush_log_at_trx_commit=2`, `sync_binlog=0` | `innodb_flush_log_at_trx_commit=1`, `sync_binlog=0` |
| binlog | ROW, FULL, CRC32; файл до 1 ГиБ; групповая запись `binlog_commit_wait_count=16`, `binlog_commit_wait_usec=1000` | — |
| Прочее | `innodb_io_capacity` 2000, `innodb_io_capacity_max` 3000, `innodb_flush_neighbors=0` | DuckDB: память 16 ГиБ, порог контрольной точки 16 ГиБ; настройки плагина в разделе «Настройки плагина и их влияние» |

Настройки источника взяты из конфигурации развёртывания и сверены с записанными перед замерами значениями: буфер InnoDB перед каждым замером, формат binlog, сброс журналов, размер redo и `innodb_io_capacity` перед замерами третьего и четвёртого подъёмов стенда. Настройки реплики записаны в каждом прогоне, кроме серии настроек плагина, одиночных замеров ускорений движка и замеров размера файла.
<!-- src: ansible/roles/mariadb/defaults/main.yml (article_arm: innodb_buffer_pool_size 20G, innodb_log_file_size 4G, io_capacity 2000/3000; max_binlog_size 1G; binlog_commit_wait 16/1000; sync_binlog 0; flush_log_at_trx_commit 2; flush_neighbors 0; replica buffer pool 1G); ansible/roles/mariadb/tasks/verify.yml (ROW/FULL/CRC32); campaign/logs/gate-*.source (var_innodb_buffer_pool_size 21474836480 во всех; gate-drain-main, gate-drain-chunk, gate-live-5500-a, gate-proxy-dedicated: ещё binlog_format/row_image/checksum, flush_log_at_trx_commit 2, sync_binlog 0, innodb_log_file_size 4294967296, innodb_io_capacity 2000); bench/*/run-1/settings-replica.txt и drain-main-a1, drain-chunk-a1, drain-combo-a2/run_*.json settings (innodb_buffer_pool_size 1073741824, innodb_flush_log_at_trx_commit 1, sync_binlog 0, duckdb_memory_limit 17179869184, duckdb_checkpoint_threshold 17179869184); drain-knobs-a1, drain-toggles-a1/run_*.json и compact-*/ без настроек -->

### Сборки и условия

Сборки движка и плагина в разных сериях замеров разные, поэтому каждая цифра в отчёте привязана к своему условию.

| Условие | Что мерили | Ускорения в сборке | Сжатие FSST |
|---|---|---|---|
| Первый подъём стенда | живая нагрузка 1000–5500, без ограничения и 30 минут при 5000; удалённые строки и размер файла | четырёх ускорений плагина нет, два ускорения движка выключены | включено |
| Второй подъём стенда | серия настроек плагина и одиночные замеры ускорений движка (счётчик опрашивался раз в 0,5 с, настройки не записывались); замеры отклонённых изменений (опрос раз в 0,05 с, настройки записаны) | четырёх ускорений плагина нет; свёртка повторов устроена иначе, чем в текущем коде | включено |
| Третий подъём стенда | основная серия разбора очереди (14 вариантов по 3 прогона); живая нагрузка 5500, один прогон | все шесть, включаются настройками; кроме них два отклонённых эксперимента | выключено |
| Четвёртый подъём стенда | повтор «все ускорения выключены / включены»; `chunk_rows` | сборка из веток без коммитов, которые меняют только умолчания: все шесть ускорений, включаются настройками | выключено |

В текущих вершинах веток шесть ускорений, встроенный декодер, конвейер и накопление включены по умолчанию. В таком виде на AWS они не прогонялись.
<!-- src: bench/{live,steady,pilot,longrun-compaction}-*/run-1/meta.json (cdc_so_sha256 95bc2d89..., duckdb_so_sha256 df1966de... на первом подъёме; c3d3e0f7.../ea3a8a92... на третьем); settings-replica.txt (duckdb_cdc_exp_*; duckdb_disabled_compression_methods пусто на первом подъёме, dict_fsst,fsst в live-5500-a-a2); campaign/events.log (drain-toggles-a1 2026-12-16T15:47Z и drain-combo-a2 18:04Z раньше коммита duckdb-engine 48100b5 «fold only adjacent repeats», 19:41Z); drain-combo-a2/run_*.json (poll_s 0.05; settings: compression пусто; experiments без count_single_pass/read_ahead/known_once/crc32_hw); drain-main-a1/run_all_1.json (experiments: spool_read_buffer + шесть; stage_experiments: stage_clear_batch); drain-chunk-a1/run_*.json (experiments и stage_experiments: только шесть ускорений и chunk_rows); local/artifacts/pair/arm64/BUILD_INFO (engine_commit d34781a, plugin_commit 5dc3957; после них в ветках только 0590681, f0d3991, b01f1be, меняющие умолчания) -->

### Нагрузка и команды

Нагрузка: sysbench `oltp_write_only`, 8 таблиц по 10 000 000 строк, целочисленный первичный ключ, 32 потока клиента, без чтений. Ключи выбираются распределением sysbench по умолчанию (`special`: 75 % обращений приходится на 1 % ключей). Очередь заполняет тот же набор запросов (скрипт поверх `oltp_read_write` с выключенными чтениями): 18 000 000 запросов на 3 000 000 транзакций.
<!-- src: ansible/roles/bench/files/workload.lua; bench/lib/common.sh:1103-1117 (bench_sysbench_run: --mysql-ignore-errors, --auto-inc=off, --report-interval=1, --percentile=95, --rand-seed; --rand-type не задаётся); sysbench 1.0.20 --help (rand-type [special], rand-spec-pct [1], rand-spec-res [75]); local/artifacts/aws/htap-cdc4/bench/drain-main-a1/fill.txt (Number of threads: 32; queries performed 18000000; transactions 3000000) -->

Живая нагрузка (клиент пишет в источник, реплика применяет сразу), общие параметры:

```
sysbench oltp_write_only.lua --tables=8 --table-size=10000000 --auto-inc=off --threads=32 \
  --mysql-ignore-errors=1213,1020,1205,1062 --rand-seed=S --report-interval=1 --percentile=95 \
  --rate=N --time=T run
```

Сначала прогрев `--time=30`, затем замер `--time=300`. Прогон без ограничения идёт без `--rate` с замером 120 с. Самый длинный прогон: `--rate=5000`, прогрев 60 с, замер 1800 с.
<!-- src: bench/run_cdc_apply.sh (live: warmup, measure); campaign/events.log (pilot-live-a2: --rate 0 --duration 120 --warmup 30; longrun-compaction-a1: --rate 5000 --duration 1800 --warmup 60) -->

Разбор накопленной очереди:

1. На реплике `SET GLOBAL duckdb_cdc_apply_hold=ON`: плагин складывает изменения в очередь на диске реплики, но не применяет.
2. Клиент пишет 3 000 000 транзакций без ограничения скорости: те же параметры и `--events=3000000 --time=0`. После этого каталог данных реплики копируется.
3. Каждый прогон: копия каталога данных восстанавливается, кэш страниц сбрасывается (`echo 3 > /proc/sys/vm/drop_caches`), затем файл DuckDB и очередь читаются целиком (`cat __duckdb.db* duckdb_cdc/*`) и сервер запускается.
4. `SET GLOBAL duckdb_cdc_apply_hold=OFF` начинает отсчёт. Счётчик плагина опрашивается каждые 0,05 с, конец разбора это момент, когда применено всё полученное. Счётчик показывает 3 000 006 записей на 3 000 000 транзакций, и скорость считается по 3 000 006; шесть лишних записей к нагрузке не относятся, их происхождение не проверено.
5. «С записью на диск»: к времени разбора добавляется `FORCE CHECKPOINT`, после которого данные лежат в файле DuckDB.

Файл DuckDB и очередь перед каждым прогоном лежат в памяти, поэтому скорость разбора не включает чтение с холодного диска.
<!-- src: ansible/roles/bench/tasks/drain.yml:105-117 (fill: --mysql-ignore-errors=1213,1020,1205,1062, --auto-inc=off, --threads, --events, --time=0, --rand-seed); ansible/roles/bench/files/drain_node.py (install_datadir, drop_caches + cat, apply_hold=OFF, end_time интерполяция, FORCE CHECKPOINT); drain-main-a1/run_*.json (records 3000006) -->

### Правильность данных

- На AWS перед каждым замером и после него сверялось только число строк в каждой из 8 таблиц на источнике и реплике. Числа совпадали. Значения строк не сравнивались.
- Интеграционный тест плагина 11 раз сравнивает содержимое таблиц источника и реплики целиком: после изменения ключа, удаления, перезапуска, аварийной остановки (SIGKILL), смены файла binlog и изменений структуры таблиц. Тест запускается с выключенными встроенным декодером, конвейером и накоплением, а на текущих коммитах полный набор тестов плагина не перезапускался. Путь, на котором получены скорости этого отчёта, по значениям строк не проверен.
<!-- src: bench/aws/campaign.sh (gate: check_counts перед шагом; после шага check_counts "$logf.post"; node_counts.sh на источнике и реплике, diff, GATE FAIL при расхождении); bench/aws/node_counts.sh (select count(*) по sbtest*); dt-plugin mysql-test/duckdb/cdc_plugin_integration.py (11 вызовов drain(): snapshot SELECT * ORDER BY на обоих узлах; --duckdb-cdc-apply-pipeline=OFF --duckdb-cdc-apply-accumulate=OFF --duckdb-cdc-native-decode=OFF) -->

### Повторы и разброс

- В основной серии разбора очереди варианты чередуются по раундам.
- В основной серии и повторе прогон не засчитывается, если на сервере стоят не те настройки, что задал вариант. Проверочный прогон перед серией требует, чтобы каждое включённое ускорение сработало хотя бы раз; в основной серии каждое из шести включённых ускорений срабатывало во всех прогонах.
- Разброс трёх прогонов одного варианта в основной серии: от 0,2 до 7,4 % медианы, у 11 вариантов из 14 не больше 3 %. Разница двух вариантов считается результатом, только если их диапазоны прогонов не пересекаются.
- Все прогоны одной серии разбирают одну и ту же заполненную очередь, поэтому диапазоны прогонов не включают разброс между заполнениями. На третьем и четвёртом подъёмах стенда (разные заполнения и сборки) «все выключены» различаются на 2,6 %, «все включены» на 4,9 %.
<!-- src: drain-main-a1/run_*.json (round, position; switches.*.runs > 0 у всех включённых шести); drain-chunk-a1/run_*.json; drain-knobs-a1/run_*_{1,2}.json; bench/aws/validate_run.py (settings vs requested для каждого прогона; switches never ran только для canary); report/data/cdc-aws-drain.csv; разброс (max-min)/медиана: all 1.61, count_single_pass 7.35, crc32_hw 3.98, dedup_batch 6.00, key_arena 2.53, known_once 0.74, read_ahead 0.16, spool_read_buffer 1.76, base 2.69, sql_base 1.21, sql_stage_clear_batch 0.81, w1 2.33, w2 0.90, w8 2.32 %; между сериями: 167236/162988 = 1.026, 281237/268208 = 1.049 -->
