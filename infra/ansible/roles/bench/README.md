# bench

Готовит sysbench-фикстуру и запускает сценарии. Долгие операции помечены
`changed_when` и не входят в обычную проверку идемпотентности.

| Переменная | По умолчанию | Назначение |
|---|---|---|
| `bench_action` | `setup` | `setup`, `prepare` (старт, ожидание и возврат настроек source), `prepare_start`, `prepare_wait`, `settle`, `run`, `live`, `paced`, `drain` |
| `bench_prepare_light_writes` | `true` | на время `prepare` source получает `innodb_doublewrite=OFF` и больший redo (`bench_prepare_log_file_size`, не больше трети свободного места); значения сохраняются в `/run/cdc-prepare-saved.env` и возвращаются `cdc-prepare-settings restore` |
| `bench_prepare_dirty_pages_max` / `bench_prepare_dirty_wait` | `1000` / `3600` | сколько грязных страниц допустимо и сколько секунд ждать перед возвратом настроек |
| `bench_prepare_marker` | `prepare.done` | метка успешного `prepare` в `bench_workdir`; без неё фикстура проверяется по строкам и индексу `k`, неполная строится заново |
| `bench_tables` | `8` | число таблиц sbtest |
| `bench_table_size` | `10000000` | строк на таблицу |
| `bench_threads` | `16` | потоки sysbench |
| `bench_rate` | `0` | tx/s (0 — максимум) |
| `bench_seconds` | `300` | длительность прогона |
| `bench_lua` | `workload.lua` | lua-сценарий из `files/` |
| `bench_rand_seed` | `42299` | seed sysbench |
| `bench_queries` / `bench_query_sql` | `0` / аналитический SELECT | поток отчётных запросов рядом с OLTP |
| `bench_use_proxysql` | `false` | направлять клиента в ProxySQL |
| `bench_proxysql_host` / `_port` | `127.0.0.1` / `6033` | адрес ProxySQL, когда `bench_use_proxysql=true` (homelab: отдельный контейнер) |
| `bench_force` | `false` | пересоздать фикстуру |

`prepare` идемпотентен: при полной фикстуре пропускается, при частичной
падает без `bench_force=true`. `live`/`paced`/`drain` запускаются
отдельным плейбуком и не являются частью обычного `site.yml` без
`site_run_bench=true`.

Пароль sysbench получает из файла `{{ bench_workdir }}/password.sysbench`
(`0600`, пишет `setup`) через `--config-file`, в командной строке его нет.
sysbench обрезает значение в таком файле по пробелу и считает `#` началом
комментария, поэтому `setup` отказывается от `bench_password` с пробельными
символами или с `#` в начале.

`run`, `live` и `paced` перед стартом удаляют результаты прошлой попытки с
той же меткой (`q.*`, `qerr.*`, `cdc.raw`, `fill.txt`, `sysbench.txt`,
`meta.txt`, `summary.*` — список в `bench_run_file_patterns`), а поток
запросов начинает `q.N` и `qerr.N` с пустого файла. Повторный прогон с той же
меткой не смешивает свои числа со старыми.

`summary.json`: в `queries` поля `runs` (все запросы), `ok` и `errors`;
`mean_ms`, `p95_ms`, `max_ms` считаются только по успешным и отсутствуют,
если успешных не было. `cdc.states` — состояния CDC, встреченные за прогон.

Окно метрик (`playbooks/bench.yml`, роль `collect`) покрывает только
измеряемую фазу: в `run` и `live` — работу sysbench, в `paced` — от старта
сэмплера до конца замера, в `drain` — серию прогонов `drain_node.py`.
Роль записывает края в факт `bench_window_ms` (`start`, `end`, мс).

`live` после нагрузки ждёт, пока реплика применит всё полученное: два
снимка статуса с интервалом 2 с должны показать `Duckdb_cdc_state=RUNNING`,
нулевые `backlog_records`/`pending_records` и `buffered_records` и
неизменный `applied` (то же условие, что в `bench/lib/common.sh`,
`bench_cdc_wait_caught_up`). Один ноль `pending_records` этого не
доказывает: в него не входят записи, которые читатель принял, но ещё не
положил в очередь. `catchup_s` в `meta.txt` включает эти 2 с.

`bench_use_proxysql=true` направляет клиента в `bench_proxysql_host:bench_proxysql_port`
(на AWS адрес задаётся `proxysql_node_private_ip` в группе `client` и зависит от `proxysql_placement`: клиент, источник или узел `prx`).
На homelab-стенде ProxySQL — отдельный контейнер, и
`inventories/local/host_vars/client.yml` выключает флаг: прогоны идут в
`source`, а в ProxySQL можно пойти, задав `bench_use_proxysql=true` и
`bench_proxysql_host=proxysql`.

## drain: дельты, а не накопительные пороги

Счётчики `Duckdb_cdc_received` и `Duckdb_cdc_applied` кумулятивные с момента
старта сервера, поэтому `drain.yml` и `files/drain_node.py` работают с
**дельтой**:

- перед заливкой роль читает `received` (baseline), после заливки считает
  `получено = received - baseline`;
- `drain_node.py --target-records N` — это число записей, которое должна дать
  **эта** заливка (дельта), а не накопительный порог: скрипт сам запоминает
  baseline после старта с восстановленным datadir и ждёт
  `received - baseline >= N`.

Сделка «транзакция = одна запись» не выполняется: одно событие binlog может
дать несколько записей, поэтому оба порога заданы долями от заливки, а не
равенством:

| Переменная | По умолчанию | Что проверяет |
|---|---|---|
| `bench_drain_transactions` | из `transactions:` в `fill.txt` | сколько транзакций дала заливка |
| `bench_drain_received_ratio` | `0.99` | какую долю `bench_drain_transactions` считать «читатель забрал бэклог» |
| `bench_drain_hold_ratio` | `0.05` | какую долю заливки применение вправе разобрать, пока `duckdb_cdc_apply_hold=ON`; больше — hold не сработал, прогон `partial` |

Остальные параметры: `bench_drain_tx` (по умолчанию 3 000 000),
`bench_drain_runs` (3), `bench_drain_threads` (128), `bench_drain_seed` (777),
`bench_drain_snapshot_dir`, `bench_drain_timeout` (3600 с),
`bench_drain_checkpoint_timeout` (1800 с, свой срок для `duckdb_checkpoint(1)`
после применения; по истечении скрипт шлёт `KILL QUERY` и прогон считается
ошибкой),
`bench_drain_extra_cnf` (дописывается в конфиг реплики на время серии).

Сценарий (см. `docs/bench.md`, §1.3): реплика догоняется до пустого
бэклога, `apply_hold=ON`, источник заливается нагрузкой, датадир копируется,
затем `drain_node.py` для каждого прогона поднимает сервер с копии, ждёт
`received` (дельту) и снимает hold. Числа `records_per_s` считаются по
`applied` за окно, а `hold_effective` — по тому, сколько применилось, пока
hold был включён.

`paced` отличается тем, что `duckdb_cdc_reader_max_tps` ставится до заливки и
действует всё время накопления; `bench_paced_tps` — целевой темп,
`bench_paced_fill_seconds`/`bench_paced_measure_seconds` — окна,
`bench_paced_max_threads` — `duckdb_max_threads` на время прогона.
