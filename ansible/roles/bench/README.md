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
| `bench_query_sql` | аналитический SELECT | запрос query stream |
| `bench_force` | `false` | пересоздать фикстуру |

`prepare` идемпотентен: при полной фикстуре пропускается, при частичной
падает без `bench_force=true`. `live`/`paced`/`drain` запускаются
отдельным плейбуком и не являются частью обычного `site.yml` без
`site_run_bench=true`.