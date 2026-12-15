# duckdb_engine

Устанавливает плагин DuckDB (`ha_duckdb.so`) и настраивает engine.
SHOW ENGINES проверяется через `ansible.mysql.mysql_query`.

| Переменная | По умолчанию | Назначение |
|---|---|---|
| `duckdb_engine_install_mode` | `so` | `so` (пара из `local/artifacts/pair/<arch>/`, по умолчанию), `repo` (архив), `deb` (release); реплика больше не переопределяет режим |
| `duckdb_engine_install_packages` | `true` | ставить пакет/зависимости |
| `duckdb_engine_package_version` | `1:13.2.1-2.0.1+maria~ubu2404` | версия плагина |
| `duckdb_engine_deb_src` / `_url` / `_sha256` | `""` | артефакт для режима `deb` |
| `duckdb_engine_so_src` / `_sha256` / `_tag` | пара из `duckdb_pair_dir` | `.so` для режима `so`; sha256 берётся из `SHA256SUMS`, tag (`2.0.1-3;duckdb-api=10`) ищется в файле |
| `duckdb_engine_memory_limit` | `16G` | `duckdb-memory-limit` |
| `duckdb_engine_checkpoint_threshold` | `16G` | порог checkpoint |
| `duckdb_engine_dml_in_batch` | `true` | `duckdb-dml-in-batch` |
| `duckdb_engine_manage_tuning` | `true` | писать `99-duckdb-tuning.cnf` |

`duckdb-disabled-compression-methods` не выставляется: не каждая сборка
движка поддерживает эту переменную. Конфиг валидируется до restart.