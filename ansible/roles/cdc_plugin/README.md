# cdc_plugin

Ставит `duckdb_cdc.so`, настраивает источник/позицию binlog, снимает
snapshot в DuckDB и включает поток. Артефакт `.so` не входит в release и
передаётся с control-хоста.

| Переменная | По умолчанию | Назначение |
|---|---|---|
| `cdc_plugin_install_mode` | `so` | `so` или `deb` |
| `cdc_plugin_so_src` | `artifacts/duckdb/duckdb_cdc.so` | путь к модулю |
| `cdc_plugin_so_sha256` | `""` | checksum (рекомендуется) |
| `cdc_plugin_source_host` / `_port` / `_user` / `_password` | source vars | подключение к source |
| `cdc_plugin_database` | `cdc_bench` | база |
| `cdc_plugin_tables` | `bench_tables` | список таблиц snapshot |
| `cdc_plugin_bootstrap_snapshot` | `false` | снять snapshot и загрузить |
| `cdc_plugin_capture_position` | `false` | взять стабильную позицию `SHOW MASTER STATUS` |
| `cdc_plugin_enable` | `true` | включить поток |
| `cdc_plugin_manage_switch` | `true` | менять runtime-переключатель `duckdb_cdc_enabled`; плэй, который только рендерит конфиг, ставит `false` |
| `cdc_plugin_verify_snapshot` | `true` | сверять count(*) source/replica |
| `cdc_plugin_snapshot_client` | `client_host` | узел с mariadb-dump |

Snapshot: `SHOW CREATE TABLE` → замена `ENGINE=InnoDB` на `ENGINE=DuckDB`,
drop/create на реплике, `mariadb-dump | mariadb`, затем сверка counts.
Позиция переиспользуется из существующего `z90-duckdb-cdc.cnf`, иначе
берётся из явных переменных или снимается двумя samples с паузой 5 с.

Перезапуск MariaDB: роль нотифицирует `mariadb restart` и объявляет такой
handler сама (`handlers/main.yml`), поэтому работает и в плеe без роли
`mariadb` (snapshot-плей `site.yml`/`local.yml`). Если роль `mariadb` в том же
плее, её handler остаётся единственным: собственные handlers роли в этом
случае пропускаются (`ansible_play_role_names`), чтобы сервер перезапускался
один раз.
