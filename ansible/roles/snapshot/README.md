# snapshot

Демо-снапшот стенда в стиле pg-style: SQL-дамп OLTP-базы плюс Parquet-выгрузка
аналитических таблиц, всё под `/opt/snapshot/<label>/` с манифестом (версии,
размеры, sha256, счётчики строк) и команда restore.

Роль работает на **аналитическом** хосте: Parquet пишет сам движок DuckDB
(функция `run_in_duckdb`), а `mariadb-dump` читает OLTP-хост по сети.

## Безопасность

* Снапшот только читает стенд: `SELECT`, `SHOW CREATE TABLE`,
  `mariadb-dump --single-transaction --skip-lock-tables` и `COPY (...) TO
  parquet` внутри DuckDB. Единственные записи — файлы в `/opt/snapshot`.
* CDC не останавливается. Каждая таблица снимается одним `SELECT`, поэтому
  снапшот потаблично консистентен, а не кластерно: при живом потоке поздние
  таблицы содержат более новые строки. Позиции `Duckdb_cdc_applied` до и
  после выгрузки записаны в манифест.
* Restore по умолчанию пишет только в scratch-имена: дамп в
  `<db>_restore` на аналитическом сервере, Parquet в `<table>_restore`
  DuckDB-таблицы. `cdc_bench` и рабочие таблицы не трогаются; дамп,
  содержащий `USE`/`CREATE DATABASE`/`DROP DATABASE`, отклоняется.
* Restore требует явного `-e snapshot_restore_confirm=true`.

## Переменные

| Переменная | По умолчанию | Назначение |
|---|---|---|
| `snapshot_action` | `snapshot` | `snapshot`, `verify` или `restore` |
| `snapshot_label` | `demo-<timestamp>` | метка каталога; для verify/restore задаётся явно |
| `snapshot_root` | `/opt/snapshot` | корень снапшотов |
| `snapshot_min_free_mb` | `2048` | минимум свободного места |
| `snapshot_tables` | `sbtest1..<bench_tables>` | список DuckDB-таблиц |
| `snapshot_analytics_database` | `bench_database` | схема аналитики |
| `snapshot_analytics_socket` | `mariadb_socket` | сокет локальной MariaDB |
| `snapshot_parquet_enabled` | `true` | выгружать Parquet |
| `snapshot_parquet_compression` | `zstd` | сжатие Parquet |
| `snapshot_oltp_enabled` | `true` | снимать SQL-дамп OLTP |
| `snapshot_oltp_host` | `oltp_host`/`source_private_ip` | OLTP-хост |
| `snapshot_oltp_user` / `_password` | `bench` / `bench_password` | аккаунт дампа |
| `snapshot_oltp_collect_row_counts` | `true` | `COUNT(*)` по таблицам на OLTP |
| `snapshot_oltp_dump_args` | `--single-transaction --quick ...` | аргументы mariadb-dump |
| `snapshot_restore_confirm` | `false` | обязательное подтверждение restore |
| `snapshot_restore_database` | `<db>_restore` | scratch-база для дампа |
| `snapshot_restore_table_suffix` | `_restore` | суффикс scratch-таблиц |
| `snapshot_restore_oltp` / `_duckdb` | `true` | какие части восстанавливать |

## Что появляется на хосте

```
/opt/snapshot/
  README.txt                     # как читать снапшоты (один на каталог)
  <label>/
    manifest.json                # schema_version 1, версии, файлы, sha256, строки
    README.txt
    analytics/sbtest1.parquet
    analytics/sbtest1.schema.sql
    oltp/cdc_bench.sql.gz
/etc/cdc-demo/oltp-dump.cnf      # 0600, аккаунт bench на источнике
```

Права: каталог `<label>` — `root:mysql 0750` (группе нужен проход к каталогу
Parquet), `analytics/` — `mysql:mysql 0750`, файлы — `0640`. Читать с `sudo`.

## Манифест

```json
{
  "schema_version": 1,
  "label": "demo-20261214T013000",
  "created_at_utc": "...",
  "versions": {"mariadb_analytics": "...", "duckdb_library": "...",
                "plugins": {"DUCKDB": {...}, "DUCKDB_CDC": {...}}},
  "tables": {"sbtest1": {"engine": "DuckDB", "live_rows": 1000000,
                          "parquet_rows": 1000000, "parquet": "analytics/sbtest1.parquet",
                          "schema": "analytics/sbtest1.schema.sql"}},
  "oltp": {"dump": "oltp/cdc_bench.sql.gz", "row_counts": {...}},
  "cdc": {"applied_before": 123, "applied_after": 456},
  "files": [{"path": "...", "bytes": 1, "sha256": "...", "mtime": 0}],
  "totals": {"files": 20, "bytes": 123456}
}
```

`parquet_rows` считается по самому Parquet-файлу (`read_parquet`), поэтому
restore сверяется с содержимым файла, а не с живой таблицей.

## Запуск

```
# снять снапшот (в demo.yml это последний play с тегом snapshot)
ansible-playbook -i inventories/magento/hosts.yml playbooks/demo.yml --tags snapshot

# проверить существующий
ansible-playbook -i inventories/magento/hosts.yml playbooks/demo.yml \
  --tags snapshot -e snapshot_action=verify -e snapshot_label=demo-20261214T013000

# восстановить в scratch-имена
ansible-playbook -i inventories/magento/hosts.yml playbooks/demo.yml \
  --tags snapshot -e snapshot_action=restore -e snapshot_label=demo-20261214T013000 \
  -e snapshot_restore_confirm=true
```

Повторный `snapshot` создаёт новый каталог с новой меткой — это ожидаемо для
инструмента снапшотов; повторный `restore` с той же меткой пересоздаёт
scratch-объекты и даёт тот же результат.

## Ограничения

* Parquet-выгрузка требует `duckdb_allow_run_in_duckdb=ON` (роль
  `duckdb_engine` включает по умолчанию) и `SUPER`: роль работает от root
  через локальный сокет. Если функция выключена, снапшот честно падает с
  инструкцией; `-e snapshot_parquet_enabled=false` снимает только SQL.
* Схема DuckDB-таблиц берётся из `SHOW CREATE TABLE`; restore переименовывает
  таблицу в DDL и заливает Parquet через `INSERT ... SELECT * FROM
  read_parquet(...)`.
* Дамп OLTP снимается без `--databases`, поэтому в нём нет `USE`; restore
  дополнительно проверяет это регуляркой.
* На живом потоке `live_rows` и `parquet_rows` могут отличаться — пара
  значений показывает, сколько строк прошло между `COUNT(*)` и `COPY`.
