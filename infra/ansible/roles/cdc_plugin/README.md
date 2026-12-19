# cdc_plugin

Ставит `duckdb_cdc.so`, настраивает источник/позицию binlog, снимает
snapshot в DuckDB и включает поток. Артефакт `.so` не входит в release и
передаётся с control-хоста.

| Переменная | По умолчанию | Назначение |
|---|---|---|
| `cdc_plugin_install_mode` | `so` | `so` или `deb` |
| `cdc_plugin_so_src` | `local/artifacts/pair/<arch>/duckdb_cdc.so` (`group_vars/all.yml`) | путь к модулю на control-хосте |
| `cdc_plugin_so_sha256` | из `SHA256SUMS` пары | checksum |
| `cdc_plugin_source_host` / `_port` / `_user` / `_password` | source vars | подключение к source |
| `cdc_plugin_database` | `cdc_bench` | база |
| `cdc_plugin_tables` | `bench_tables` | список таблиц snapshot |
| `cdc_plugin_bootstrap_snapshot` | `false` | снять snapshot и загрузить |
| `cdc_plugin_force_snapshot` | `false` | снять snapshot заново поверх существующего |
| `cdc_plugin_capture_position` | `false` | взять стабильную позицию `SHOW MASTER STATUS` |
| `cdc_plugin_enable` | `true` | включить поток |
| `cdc_plugin_manage_switch` | `true` | впервые запускать и останавливать поток (`duckdb_cdc_enabled`); плэй, который только рендерит конфиг, ставит `false` |
| `cdc_plugin_resume_after_restart` | `true` | при `cdc_plugin_manage_switch: false` включать обратно поток, который уже был поднят и выключился рестартом |
| `cdc_plugin_resume_from_checkpoint` | `false` | считать поток поднятым по его строке в `_duckdb_cdc.checkpoints`, когда маркера `cdc-snapshot.done` нет (таблицы и позицию готовили вручную) |
| `cdc_plugin_wait_running_seconds` / `cdc_plugin_wait_stopped_seconds` | см. defaults | сколько ждать `RUNNING` после включения и `STOPPED` после выключения |
| `cdc_plugin_verify_snapshot` | `true` | сверять count(*) source/replica |
| `cdc_plugin_snapshot_client` | `client_host` | узел с mariadb-dump |
| `cdc_plugin_snapshot_method` | `dump` | `dump`: `mariadb-dump` и INSERT; `load_data`: строки текстом в `LOAD DATA LOCAL INFILE`, нужны только NOT NULL колонки (роль проверяет это на source до остановки потока) |
| `cdc_plugin_snapshot_parallel` | `1` | сколько таблиц грузится одновременно; быстрый вариант (`vars/fixture_fast.yml`): `load_data` и 8 |

Snapshot: `SHOW CREATE TABLE` → замена `ENGINE=InnoDB` на `ENGINE=DuckDB`,
drop/create на реплике, `mariadb-dump | mariadb`, затем сверка counts.
Позиция переиспользуется из существующего `z90-duckdb-cdc.cnf`, иначе
берётся из явных переменных или снимается двумя samples с паузой 5 с.

Повторный snapshot (`cdc_plugin_force_snapshot` или нет маркера
`cdc-snapshot.done`): поток выключается, роль ждёт `STOPPED`, удаляет строку
потока из `_duckdb_cdc.checkpoints`, `ddl_intents`, `ddl_recovery` и очищает
`cdc_plugin_spool_directory`, и только потом пересоздаёт таблицы. Иначе новый
поток (позиция входит в его идентичность) упал бы на старом checkpoint с
`stream identity or database mismatch`. Позиция источника читается до
остановки потока и после загрузки; если она сдвинулась, плей падает с
сообщением, что в источник писали во время snapshot, и маркер не ставится.
`snapshot_load.sh` ждёт каждую фоновую загрузку и завершается с ошибкой,
если упала хотя бы одна таблица. В режиме `load_data` каждая таблица читается
одним `SELECT` внутри `START TRANSACTION WITH CONSISTENT SNAPSHOT`, как и
`--single-transaction` у `dump`; позиция binlog и сверка `COUNT(*)` те же.

Включение (`enable.yml`): после `duckdb_cdc_enabled=ON` роль ждёт
`Duckdb_cdc_state=RUNNING` и `Duckdb_cdc_source_connected=1`. `ERROR`
завершает ожидание сразу, таймаут тоже роняет плей; в сообщении состояние
и `Duckdb_cdc_error`. Поток, который включён, но стоит в `ERROR`, роль
выключает и включает заново. Модуль проверяется по строке `DUCKDB_CDC`
со статусом `ACTIVE`.

Рестарт: конфиг запускает сервер с `duckdb-cdc-enabled=OFF`. Плей с
`cdc_plugin_manage_switch: false` (`resume.yml`; из роли `duckdb_engine` он
вызывается, когда роли `cdc_plugin` в плее нет) включает поток обратно, если
есть маркер snapshot, конфиг CDC на месте и сервер запущен с позицией
binlog, и ждёт `RUNNING` так же, как `enable.yml`. Не срабатывает при
`cdc_plugin_force_snapshot` и в check mode.

Перезапуск MariaDB: роль нотифицирует `mariadb restart` и объявляет такой
handler сама (`handlers/main.yml`), поэтому работает и в плеe без роли
`mariadb` (snapshot-плей `site.yml`/`local.yml`). Если роль `mariadb` в том же
плее, её handler остаётся единственным: собственные handlers роли в этом
случае пропускаются (`ansible_play_role_names`), чтобы сервер перезапускался
один раз.
