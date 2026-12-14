# bench

Готовит sysbench-фикстуру и запускает сценарии. Долгие операции помечены
`changed_when` и не входят в обычную проверку идемпотентности.

| Переменная | По умолчанию | Назначение |
|---|---|---|
| `bench_action` | `setup` | `setup`, `prepare`, `run`, `live`, `paced`, `drain` |
| `bench_tables` | `8` | число таблиц sbtest |
| `bench_table_size` | `8000000` | строк на таблицу |
| `bench_threads` | `16` | потоки sysbench |
| `bench_seconds` | `300` | длительность прогона |
| `bench_lua` | `workload.lua` | lua-сценарий из `files/` |
| `bench_use_proxysql` | `false` | направлять клиента в ProxySQL |
| `bench_proxysql_host` / `_port` | `127.0.0.1` / `6033` | адрес ProxySQL, когда `bench_use_proxysql=true` (homelab: отдельный контейнер) |
| `bench_query_sql` | аналитический SELECT | запрос query stream |
| `bench_force` | `false` | пересоздать фикстуру |

`prepare` идемпотентен: при полной фикстуре пропускается, при частичной
падает без `bench_force=true`. `live`/`paced`/`drain` запускаются
отдельным плейбуком и не являются частью обычного `site.yml` без
`site_run_bench=true`.

`bench_use_proxysql=true` направляет клиента в `bench_proxysql_host:bench_proxysql_port`
(на AWS ProxySQL ставится на сам клиент, поэтому там это `127.0.0.1:6033`).
На homelab-стенде ProxySQL — отдельный контейнер, и
`inventories/local/host_vars/client.yml` выключает флаг: прогоны идут в
`source`, а в ProxySQL можно пойти, задав `bench_use_proxysql=true` и
`bench_proxysql_host=proxysql`.
