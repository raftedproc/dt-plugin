# proxysql

Устанавливает ProxySQL 3.0.13, настраивает backends, пользователя `app`
и правило аналитических запросов на hostgroup 30 (DuckDB replica).

| Переменная | По умолчанию | Назначение |
|---|---|---|
| `proxysql_version` | `3.0.13` | версия GitHub deb |
| `proxysql_source_host` / `_port` | source | hostgroup 10 |
| `proxysql_replica_host` / `_port` | replica | hostgroup 30 |
| `proxysql_app_user` / `_password` | `app` / `bench_password` | пользователь приложения |
| `proxysql_report_pattern` | normalized regex | правило аналитических SELECT |
| `proxysql_verify_report_rule` | `true` | проверять route через digest |
| `proxysql_verify_query` | `SELECT id,k FROM sbtest3 ORDER BY k` | отчётный запрос |
| `proxysql_force_apply` | `false` | применить SQL даже без изменений |

Важно: ProxySQL матчит нормализованный `digest_text`, а не исходный SQL.
Пробелы после запятых в digest убираются, поэтому паттерн содержит `id,k`.
После применения роль отправляет отчётный запрос через :6033 и требует
строку в `stats_mysql_query_digest` с `hostgroup=30`; иначе play падает
с digest_text в сообщении.