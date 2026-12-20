# Python-тесты CDC

Описание файлов `mysql-test/duckdb/cdc*.py` для отдельных модулей/пакетов engine `ha_duckdb.so` и daemon `DUCKDB_CDC` в `duckdb_cdc.so`. Оба используют точную версию `2.0.1-3` из `VERSIONS` и должны соответствовать target MariaDB SDK/server. Standalone checkout CDC использует установленный engine SDK через `find_package(duckdb-engine CONFIG REQUIRED)` и не требует исходников engine. Статус реализации и незавершённые release gates — в [плане разделения](cdc-plugin-separation-plan.md). Исторические baseline counts ниже не означают свежий pass split-версии.

Набор разделён на unit/mock tests, функциональные integration tests, fault/recovery tests, package smoke и отдельный нагрузочный harness. Это не единый автоматический test runner; Python-файлы запускаются явно.

## 1. Состав набора

### Helpers и unit/mock tests — без MariaDB servers

| Файл | Назначение |
|---|---|
| [cdc_benchmark_stats.py](../mysql-test/duckdb/cdc_benchmark_stats.py) | Helper parser для stdout/stderr sysbench: transactions/TPS, query counters, retries и validation errors. MySQL counter mode учитывает перенос successful zero-affected DML в OTHER. Самостоятельного тестового прогона не содержит. |
| [cdc_benchmark_stats_test.py](../mysql-test/duckdb/cdc_benchmark_stats_test.py) | Unit tests parser: conservation counters, zero-affected DML, retry prefixes, ошибки/неполные отчёты. В baseline — 19 tests. |
| [cdc_benchmark_reuse_test.py](../mysql-test/duckdb/cdc_benchmark_reuse_test.py) | Unit/mock tests preflight `--reuse`: допустимый profile, hashes/checkpoint, корректировка команд и отсутствие bootstrap/load. Читает AST соседнего `cdc_benchmark.py`, не запускает sysbench/MariaDB. Текущий набор — 10 tests, включая отказ от legacy bundled fixtures. |
| [cdc_shutdown_order_gdb_test.py](../mysql-test/duckdb/cdc_shutdown_order_gdb_test.py) | Семь unit tests точного checkpoint DELETE predicate, timeout diagnostics и обработки GDB events/EOF. Читает класс Gdb через AST, не импортирует запускаемый integration script и не требует GDB/server. Включён в быстрый CI unit step. |
| [cdc_source_head_test.py](../mysql-test/duckdb/cdc_source_head_test.py) | Восемь mock-проверок `source_head`: bootstrap floor, rotation metadata, trimming только распознанного metadata-tail. Не допускает скрыть неизвестный или транзакционный event. Это собственный main, не unittest TestCase. |

[cdc_bootstrap_test.py](../mysql-test/duckdb/cdc_bootstrap_test.py) проверяет внешний `cdc/bootstrap.py`: metadata P0, повторные `[config]` закреплённого release, отказ при неоднозначных coordinates, безопасную замену ENGINE, защищённые configs, явный TCP/socket transport, PK, SHA256 data chunks и failure/rerun states. Запуск: `python3 -B mysql-test/duckdb/cdc_bootstrap_test.py`; 29 tests без servers.

Импорт общего fixture может создать пустой `/tmp/cdc-plugin-*`; сам по себе он servers не запускает.

### Функциональные integration и fault/recovery tests

Все перечисленные файлы используют общий fixture `cdc_plugin_integration.py`.

| Файл | Что проверяет | Итоговый JSON в каталоге artifacts |
|---|---|---|
| [cdc_staged_apply_integration.py](../mysql-test/duckdb/cdc_staged_apply_integration.py) | Staged/pipeline/accumulate/native paths, snapshot visibility, position/background checkpoint, copy-and-swap/online compaction и crash/failure cases. Принимает имя scenario; без аргумента запускает все сценарии в отдельных fixtures. Test-hook scenarios требуют согласованных модулей с `DUCKDB_CDC_TEST_HOOKS=ON`; это не production default. | `staged-<scenario>-summary.json` |
| [cdc_plugin_integration.py](../mysql-test/duckdb/cdc_plugin_integration.py) | Одновременно общий fixture и самостоятельный legacy CDC test. Создаёт source InnoDB/target DuckDB, проверяет OFF/ON, DML, transaction/checkpoint, rotation, target crash/replay, source availability/reconnect, TLS/row-image rejection, DDL barriers, unresolved intent и выгрузку CDC. Экспортирует SQL/status/drain/server helpers. | `summary.json` |
| [cdc_table_filter_integration.py](../mysql-test/duckdb/cdc_table_filter_integration.py) | Qualified allowlist нескольких баз, selected/excluded/mixed DML, checkpoint-only skip, target crash/replay, identity mismatch, case mode, MINIMAL rejection и selected DDL rejection scenario. Без аргументов дополнительно запускает изолированные дочерние scenarios. | `table-filter-summary.json` для каждого fixture |
| [cdc_table_filter_ddl_integration.py](../mysql-test/duckdb/cdc_table_filter_ddl_integration.py) | Selected/excluded DDL, qualified/default scope, rename boundaries, unsupported ALTER, prior-DML prefix, prepared/done/unmarked crash windows, ambiguous ALTER, case folding, source verification до journal replay и ожидание блокировок в режиме include_tables: блокировка journal во время selected ALTER, блокировка checkpoints или journal при включении CDC. Без аргументов запускает также дочерние scenarios. | `table-filter-ddl-summary.json` для каждого fixture |
| [cdc_ddl_recovery_integration.py](../mysql-test/duckdb/cdc_ddl_recovery_integration.py) | Legacy DDL journal/recovery. Удерживает table/checkpoint locks и делает SIGKILL собственного target в контролируемых точках TRUNCATE/ALTER/RENAME; проверяет восстановление либо fail-closed при неоднозначности. | `ddl-recovery-summary.json` |
| [cdc_spool_group_integration.py](../mysql-test/duckdb/cdc_spool_group_integration.py) | RAM-группа до fsync не видна applier/checkpoint; SIGKILL до flush и повтор из durable cursor; byte/timer triggers, oversized whole transaction, flush завершённой группы при OFF и replay при ON. | `spool-group-summary.json` |
| [cdc_batch_ready_integration.py](../mysql-test/duckdb/cdc_batch_ready_integration.py) | Regression serialized-size batch budget: полные batches применяются до длинного timer, хотя payload bytes ниже budget; partial tail продолжает ждать, остаётся durable и применяется ровно один раз после restart. | `batch-ready-summary.json` |
| [cdc_active_shutdown_integration.py](../mysql-test/duckdb/cdc_active_shutdown_integration.py) | Пять SIGTERM/restart циклов при активном SQL applier и удерживаемом checkpoint lock (applier в APPLYING или LOCK_WAIT). Проверяет чистый выход и exact source/target rows после resume. | `active-shutdown-summary.json` |
| [cdc_lock_wait_integration.py](../mysql-test/duckdb/cdc_lock_wait_integration.py) | Чужие блокировки на 6–25 с: `LOCK TABLES _duckdb_cdc.checkpoints WRITE`, `FLUSH TABLES WITH READ LOCK`, `BACKUP STAGE BLOCK_COMMIT`, на legacy-пути ещё блокировка самих таблиц. Проверяет LOCK_WAIT при state RUNNING, счётчики `Duckdb_cdc_apply_lock_*`, warning в логе и exact rows после снятия блокировки; OFF и shutdown во время ожидания, блокировку при включении, DDL при блокировке journal и position. Отдельно: долгие аналитические SELECT (агрегат с join, join трёх таблиц, открытый consistent snapshot) во время применения не дают ни одного LOCK_WAIT, и applied растёт; реплицируемый ALTER ждёт открытую читающую транзакцию и применяется после её COMMIT. | `cdc-lock-wait-summary.json` |
| [cdc_shutdown_order_gdb.py](../mysql-test/duckdb/cdc_shutdown_order_gdb.py) | Детерминированная lifecycle-проверка. Non-stop GDB останавливает `Link::Sql` перед точным DELETE checkpoint-таблицы внутри незавершённой транзакции; фактический SQL дополнительно проверяется. SIGTERM не должен пропустить полный teardown до освобождения worker. Затем проверяются exit 0, restart, данные и checkpoint. | `shutdown-order-gdb-summary.json`, также `gdb-mi.log` |
| [cdc_api_integration.py](../mysql-test/duckdb/cdc_api_integration.py) | Native C API readiness, bounded caller-owned buffers/sentinels, прежняя N/V snapshot serialization по golden bytes, exact/folded catalog lookup; missing engine, старый короткий info и bad ABI отклоняются до workers; восстановление согласованной пары с сохранёнными данными. Требует отдельно собранные test-only modules, см. ниже. | `api-summary.json` |
| [cdc_fault_recovery_integration.py](../mysql-test/duckdb/cdc_fault_recovery_integration.py) | Filtered source SIGSTOP/SIGCONT/reconnect; два source SIGKILL с незакоммиченной mixed transaction и проверкой rollback; совместный crash source/target с durable backlog, target-first startup без source, recovery gate и последующий exact replay. | `fault-recovery-summary.json` |

[cdc_bootstrap_integration.py](../mysql-test/duckdb/cdc_bootstrap_integration.py) выполняет настоящий GitHub-release mydumper/myloader bootstrap двух sysbench-таблиц и typed edge table под source writes, проверяет transaction через P0, rotation, integrity/rerun refusal, generated config, baseline/pipeline/native/fallback и crash/restart catch-up. Нужны `CDC_TEST_MYDUMPER_DIR` и `CDC_TEST_MYDUMPER_PACKAGE`, остальные binary/module/port overrides — общие `CDC_TEST_*`. Команды и результаты: [sysbench bootstrap](cdc-sysbench-bootstrap.md). Итоговый JSON — `summary.json`, локальный smoke 2026-12-06 прошёл 145 checks; это не performance gate.

`drain` в общем fixture проверяет не только received=applied, но и source transaction head, отсутствие RAM buffered records и точное совпадение строк. Состояние ERROR может быть ожидаемым результатом negative scenario; такой test проходит только при сохранённых данных/checkpoint и нужной диагностике.

### Специализированные прогоны

| Файл | Назначение и отличие от integration suite |
|---|---|
| [cdc_binlog_gate.py](../mysql-test/duckdb/cdc_binlog_gate.py) | Низкоуровневый gate пути `BINLOG` → DuckDB, не end-to-end CDC reader/spool test. Сам читает source binlog file, формирует bundles и через persistent SQL session проверяет COMMIT/ROLLBACK данных вместе с test checkpoint, rejection обычного SQL и partial row images. Имеет собственные fixture/constants, не использует общий `CDC_TEST_*` override mechanism. |
| [cdc_package_smoke.py](../mysql-test/duckdb/cdc_package_smoke.py) | Получает извлечённый engine prefix и `--engine-only` либо `--cdc-prefix` для отдельной пары. Находит actual modules/config, проверяет отсутствие приватных Connector/C exports при наличии nm и динамической libmariadb dependency при наличии readelf, engine-only и opt-in CDC startup, runtime OFF, persistence строки и clean shutdown. Проверяет STABLE descriptors; см. §6. Использует Unix socket, сеть выключена. |
| [cdc_benchmark.py](../mysql-test/duckdb/cdc_benchmark.py) | Отдельный actual-CDC sysbench harness: source и один batched target либо два target с разными batching profiles. Bootstrap, workload, samples lag/receive/apply, source fence, drain, полные ordered hashes, retries и clean shutdown. Это нагрузочный эксперимент, не часть обычного functional loop. |

## 2. Зависимости между файлами

```text
cdc_plugin_integration.py
    ← batch_ready / spool_group / ddl_recovery
    ← active_shutdown / shutdown_order_gdb / source_head_test / lock_wait
    ← cdc_table_filter_integration.py
        ← cdc_table_filter_ddl_integration.py
            ← cdc_fault_recovery_integration.py

cdc_benchmark_stats.py ← cdc_benchmark.py
                      ← cdc_benchmark_stats_test.py
cdc_benchmark.py       ← cdc_benchmark_reuse_test.py (читает AST)
```

Filtered DDL импортирует и общий fixture напрямую; fault test импортирует общий fixture и оба filtered modules. Все эти siblings должны присутствовать в checkout, а не только локально как untracked files.

**Не импортируйте integration scripts для discovery:** `cdc_active_shutdown_integration.py`, `cdc_lock_wait_integration.py`, `cdc_spool_group_integration.py`, `cdc_ddl_recovery_integration.py`, `cdc_shutdown_order_gdb.py` выполняют main при импорте. `cdc_benchmark.py` разбирает CLI arguments на верхнем уровне. `--help` используйте только у argparse entry points benchmark/package smoke; остальные scripts не предоставляют универсального help-mode.

## 3. Окружение и безопасность

Для unit/mock tests используется стандартная библиотека; bootstrap helper и его tests требуют Python 3.11+ (`hashlib.file_digest`). Общий fixture не требует pip dependencies. Bootstrap integration дополнительно требует sysbench и согласованные `mydumper`/`myloader` из закреплённого GitHub DEB v1.0.19-1; задайте `CDC_TEST_MYDUMPER_DIR` и `CDC_TEST_MYDUMPER_PACKAGE`, как в [runbook](cdc-sysbench-bootstrap.md).

Для server integration в текущем виде нужны:

- Linux и запуск от root: scripts используют `mariadb-install-db --user=root`.
- `mariadb`, `mariadb-install-db`, source/target `mariadbd`, согласованная пара `ha_duckdb.so`/`duckdb_cdc.so`, собранная под target SDK/server. CDC собирается независимо из корня checkout; прямой engine build его не подтягивает. Установленный engine SDK должен иметь точно такую же plugin version и `SERVER_VERSION`, как CDC и MariaDB SDK.
- Installed MariaDB test TLS assets в `/usr/share/mariadb/mariadb-test/std_data`: `cacert.pem`, `untrusted-cacert.pem`, `server-cert.pem`, `server-key.pem`.
- Для GDB test — `/usr/bin/gdb` с возможностью отладки собственного дочернего процесса. Если окружение запрещает ptrace, это blocker проверки, а не доказательство корректного shutdown; не ослабляйте системные ограничения автоматически.
- Для benchmark дополнительно — sysbench с MySQL driver и `/usr/share/sysbench/oltp_read_write.lua`, `mariadb-dump`; parser assumptions проверялись на sysbench 1.0.20.

Общий fixture использует TCP 24491/24492; `cdc_binlog_gate.py` использует те же порты. Benchmark использует source 24591, target 24592/24594; 24593/24595 в нём — reader server IDs, не отдельные TCP listeners. **Прогоны с общими портами должны идти последовательно.**

Integration scripts создают собственные datadir/spool под `/tmp/cdc-plugin-*`; binlog gate — `/tmp/cdc-binlog-gate-*`; package smoke — `/tmp/cdc-package-*`. Они сохраняют artifacts и останавливают собственные процессы. Сохранённые datadir'ы никто не убирает: полный прогон `cdc_staged_apply_integration.py` на 64 сценария занимает десятки гигабайт, и на машине с `/tmp` в tmpfs он упирается в ENOSPC. Признак — `bootstrap: 1 != 0` и `InnoDB: preallocating … failed with error 28` в `source-bootstrap.log`; лечится удалением старых `/tmp/cdc-plugin-*` между сценариями. Fault tests намеренно используют SIGKILL/SIGSTOP и locks только на созданных ими fixtures. Не подставляйте production datadir/spool и не направляйте их на системную MariaDB.

Source/target defaults — `/usr/sbin/mariadbd`. Для общего fixture явно задавайте matching binaries и engine module, если он не установлен в стандартном plugin directory.

Автономная сборка с установленными MariaDB SDK и engine SDK (Connector/C должен быть PIC/OpenSSL static archive):

```bash
cmake -S . -B build \
  -Dduckdb-engine_DIR=/git/duckdb-engine/build/sdk/share/cmake/duckdb-engine \
  -DCMAKE_PREFIX_PATH=/usr -DDEB=1 -DCMAKE_BUILD_TYPE=RelWithDebInfo \
  -DCMAKE_EXPORT_COMPILE_COMMANDS=ON \
  -DDUCKDB_CDC_CLIENT_ARCHIVE=/tmp/duckdb-cdc-sdk.Azz2kF/usr/lib/x86_64-linux-gnu/libmariadb.a \
  -DDUCKDB_CDC_CLIENT_INCLUDE_DIR=/tmp/duckdb-cdc-sdk.Azz2kF/usr/include/mariadb
cmake --build build -j 4
cmake --build build --target duckdb_cdc_spool_test duckdb_cdc_spool_group_test \
  duckdb_cdc_crc32_test duckdb_cdc_ddl_test duckdb_cdc_events_test \
  duckdb_cdc_filter_events_test duckdb_cdc_table_filter_test duckdb_cdc_ddl_recovery_test \
  duckdb_cdc_metrics_test duckdb_cdc_plugin_api_test duckdb_cdc_server_build_test \
  cdc_api_probe cdc_api_legacy_engine cdc_api_bad_engine -j 4
for test in build/duckdb_cdc_*_test; do "$test" || exit "$?"; done
```

Пути SDK и Connector/C выше — пример текущего окружения; замените их путями установленных SDK. Результат — `build/duckdb_cdc.so`. Ни установка на host, ни restart MariaDB для сборки/unit tests не нужны. `DUCKDB_CDC_TEST_HOOKS` по умолчанию OFF. Package metadata сохраняет полный release `2.0.1-3`, хотя MariaDB CMake SDK получает numeric `2.0.1`.

Для clangd подключите сгенерированную базу команд к корню checkout:
`ln -s build/compile_commands.json compile_commands.json` (один раз, если файла
ещё нет). Эта база описывает и `cdc/`, и test-only API fixtures. Старую базу
сборки движка использовать нельзя: пути SDK и определения daemon target другие.
После смены базы перезапустите language server, если он сохранил старые diagnostics.

GDB shutdown test требует debug information для собственного кода CDC, включая
параметр `sql` в `myduck::cdc::Link::Sql`. Сборка без `CMAKE_BUILD_TYPE` получает
`-O2`, но не `-g`; debug sections из статического Connector/C не заменяют эту
информацию. Для GDB используйте `RelWithDebInfo` или `Debug`, при необходимости
через `CDC_TEST_CDC_PLUGIN` укажите отдельную тестовую сборку.

## 4. Запуск unit/mock tests

Все команды ниже выполняются из корня checkout.

```bash
python3 -B mysql-test/duckdb/cdc_benchmark_stats_test.py
python3 -B mysql-test/duckdb/cdc_benchmark_reuse_test.py
python3 -B mysql-test/duckdb/cdc_source_head_test.py
python3 -B mysql-test/duckdb/cdc_shutdown_order_gdb_test.py
python3 -B mysql-test/duckdb/cdc_bootstrap_test.py
python3 -B mysql-test/duckdb/cdc_package_smoke_test.py
```

Текущий состав — 19 stats + 10 reuse + 8 source-head + 7 GDB-helper + 29 bootstrap + 8 package/SDK-mock checks/tests (исторический baseline reuse содержал 7). Это проверки parser/preflight/head logic, не запуск CDC applier. Не заменяйте запуск source-head script одним unittest discovery: его проверки находятся в собственном main.

## 5. Последовательный functional/fault прогон

Пример для installed MariaDB 13.2.2 и модуля, собранного строго под его SDK:

```bash
export CDC_TEST_SOURCE_BINARY=/usr/sbin/mariadbd
export CDC_TEST_TARGET_BINARY=/usr/sbin/mariadbd
export CDC_TEST_PLUGIN=/path/to/matching/ha_duckdb.so
export CDC_TEST_CDC_PLUGIN="$PWD/build/duckdb_cdc.so"

# Test-only root targets EXCLUDE_FROM_ALL: без явной сборки API test не запустится
cmake --build build --target cdc_api_probe cdc_api_legacy_engine cdc_api_bad_engine -j 4
export CDC_TEST_API_PROBE="$PWD/build/cdc_api_probe.so"
export CDC_TEST_API_LEGACY_ENGINE="$PWD/build/cdc_api_legacy_engine.so"
export CDC_TEST_API_BAD_ENGINE="$PWD/build/cdc_api_bad_engine.so"

(
for test in \
  cdc_api_integration \
  cdc_plugin_integration \
  cdc_batch_ready_integration \
  cdc_table_filter_integration \
  cdc_table_filter_ddl_integration \
  cdc_ddl_recovery_integration \
  cdc_spool_group_integration \
  cdc_active_shutdown_integration \
  cdc_shutdown_order_gdb \
  cdc_fault_recovery_integration \
  cdc_lock_wait_integration
do
  python3 -B "mysql-test/duckdb/${test}.py" || exit "$?"
done
)
```

Подоболочка останавливается на первом failed script и сохраняет ненулевой exit code, не завершая интерактивную родительскую shell.

Staged suite запускается отдельно с теми же overrides; быстрые примеры без test hooks:

```bash
python3 -B mysql-test/duckdb/cdc_staged_apply_integration.py plans
python3 -B mysql-test/duckdb/cdc_staged_apply_integration.py compact
```

Без аргумента staged script запускает все зарегистрированные scenarios, включая checkpoint-holder/fault/online-compaction случаи. Hook-based cases требуют engine и CDC, собранных с `DUCKDB_CDC_TEST_HOOKS=ON`; обычные production modules этого не обещают. Bootstrap integration не включён в общий цикл, поскольку требует дополнительно закреплённые инструменты; его точная команда — в [snapshot runbook](cdc-sysbench-bootstrap.md#10-repeat-the-isolated-tests).

- `CDC_TEST_PLUGIN` обязателен, если `ha_duckdb.so` не найден в стандартных installed plugin directories (`/usr/lib/mysql/plugin`, `/usr/lib64/mysql/plugin`, multiarch MariaDB/MySQL или `/usr/local/mysql/lib/plugin`). Optional `CDC_TEST_CDC_PLUGIN` по умолчанию — `build/duckdb_cdc.so` относительно checkout CDC. Overrides полезны для проверки извлечённых package modules. Fixture создаёт собственный `ROOT/plugins` с symlinks на оба модуля, не меняя системный plugin directory.
- API test дополнительно принимает `CDC_TEST_API_PROBE`, `CDC_TEST_API_LEGACY_ENGINE`, `CDC_TEST_API_BAD_ENGINE`; defaults — соответственно `build/cdc_api_probe.so`, `build/cdc_api_legacy_engine.so`, `build/cdc_api_bad_engine.so` относительно checkout. Это test-only modules, не содержимое release packages.
- `CDC_TEST_SOURCE_BINARY` и `CDC_TEST_TARGET_BINARY` defaults — `/usr/sbin/mariadbd`.
- `CDC_TEST_SOURCE_CASE_MODE` / `CDC_TEST_TARGET_CASE_MODE` задают startup `lower_case_table_names`. Обычно не выставляйте их вручную: filtered suites сами создают нужные isolated scenarios.
- `cdc_binlog_gate.py` использует только `CDC_TEST_PLUGIN` (default `/usr/lib/mysql/plugin/ha_duckdb.so`) и `CDC_TEST_TARGET_BINARY`; package smoke и CLI benchmark имеют собственные CLI options. Benchmark требует явный `--plugin`.

На baseline до разделения получены: legacy 72, batch-ready 36, filtered DML 237 с дочерними fixtures, filtered DDL 341 с дочерними fixtures, legacy DDL recovery 28, group spool 33, active shutdown 22, GDB 23, combined/source fault 83 — суммарно **875 assertions**. Число assertions является результатом конкретного прогона, не версией публичного интерфейса tests.

## 6. Package smoke

`cdc_package_smoke.py` явно запускает обе фазы (`engine`, `cdc`) под server policy `stable` и проверяет STABLE maturity всех engine/function/CDC descriptors. Пакетный `duckdb.cnf` не задаёт maturity override; проверка не зависит от неявной default policy сервера. CDC загружается только во второй фазе и остаётся runtime OFF.

Корневой `CMakeLists.txt` извлекает ABI для `duckdb-cdc-pair.txt` из `DUCKDB_PLUGIN_API_VERSION` установленного SDK header `${DUCKDB_ENGINE_INCLUDE_DIR}/duckdb_plugin_api.h`. Header включён в configure dependencies, поэтому его изменение перегенерирует manifest. После смены ABI необходимо пересобрать согласованную пару модулей: старые build/package artifacts не становятся актуальными от исправления документации.

Исторические package-pass counts относятся к указанным там версиям. Факт исправления smoke/manifest не означает свежую package/server integration-приёмку текущего ABI.

Передайте prefix **извлечённого пакета**, а не архив и не установленную системную директорию:

```bash
# Только engine
python3 -B mysql-test/duckdb/cdc_package_smoke.py /path/to/engine-prefix \
  --engine-only --server /usr/sbin/mariadbd

# Согласованная пара отдельных пакетов
python3 -B mysql-test/duckdb/cdc_package_smoke.py /path/to/engine-prefix \
  --cdc-prefix /path/to/cdc-prefix --server /usr/sbin/mariadbd
```

Без `--engine-only` smoke ожидает отдельный `duckdb_cdc.so`; без `--cdc-prefix` он ищется внутри engine prefix (например, если оба пакета извлечены вместе). Это не проверка старого bundled module. Опции `--install-db`, повторяемый `--install-db-arg`, `--client`, `--server` выбирают matching tools; автоматического исправления ABI mismatch нет. Исторический bundled baseline — 86 assertions, не ожидаемый count split smoke. Если nm/readelf отсутствуют, соответствующие checks могут быть SKIPPED — такой прогон не доказывает symbol/dependency isolation.

**Безопасность упаковки:** smoke ничего не упаковывает. Оба текущих CMake entry points принудительно задают `CPACK_SET_DESTDIR=ON` до подключения SDK; безопасная staging-конфигурация теперь закреплена в source. Для ранее сгенерированных CPack configs с абсолютными destinations всё равно явно используйте `-D CPACK_SET_DESTDIR=ON` либо переконфигурируйте проект. Исторический инцидент с OFF в этапе 0 не описывает текущий default; не повторяйте его против старого cache. Подробнее — [этап 0 плана](cdc-plugin-separation-plan.md#этап-0-воспроизводимый-baseline).

## 7. Benchmark — отдельно и только по явному решению

```bash
out=$(mktemp -d /tmp/cdc-smoke.XXXXXX)
python3 -B mysql-test/duckdb/cdc_benchmark.py "$out" \
  --source-server /usr/sbin/mariadbd --target-server /usr/sbin/mariadbd \
  --plugin /path/to/matching/ha_duckdb.so --cdc-plugin "$PWD/build/duckdb_cdc.so" \
  --batched-only --table-filter \
  --rows 1000 --tables 2 --threads 4 --rate 100 --seconds 10
```

Это небольшой smoke example, **не 2000-TPS capacity gate**. Output directory должен уже существовать, быть пустым и иметь путь не длиннее 75 байт. Текущие guards: не более 1M суммарных строк, 600 секунд, 64 threads и requested 2000 TPS; дополнительно проверяются ресурсы. Эти пределы не доказывают производительность на верхней границе.

- `--batched-only` запускает один target вместо dual-target сравнения.
- `--table-filter` использует `cdc_bench.*`; иначе legacy database mode.
- `--batch-timeout-ms`, `--spool-group-timeout-ms`, `--spool-group-bytes` задают соответствующие budgets/timers.
- `--reuse <previous-artifacts>` повторно использует физические datadir/spool и **изменяет fixture**. Нужны исходный `status=pass`, clean shutdown, совпадающий profile/versions/module, hashes и согласованное состояние. Legacy bundled fixtures явно отклоняются: переход на split требует отдельной maintenance-процедуры с полным drain, а не `--reuse` старого performance fixture. Это не универсальный restore и не способ обойти failed summary. Не запускайте против сохранённого эталона без согласования; split validation не требует автоматического performance rerun.
- `--capture-only` / `--capture-no-fsync` предназначены для отдельно инструментированных экспериментов, не обычной проверки durability. Сами flags не переделывают production plugin в такой режим.

Benchmark использует собственные CLI options, а не `CDC_TEST_*` variables. Его следует запускать явно, не включать автоматически в functional loop.

## 8. Интерпретация результатов и ограничения

Проверяйте одновременно process exit code, JSON status, assertions и cleanup/server exits. В части старых entry points cleanup error даёт ненулевой exit code, даже если ранее выставленный JSON status остался pass.

Для integration обычно используется `status=pass/fail`, для package smoke — `passed/failed`; benchmark дополнительно может вернуть `not_caught_up`. Дочерние filtered scenarios имеют отдельные artifacts/summary. Общий JSON родителя не заменяет просмотр child return codes и cleanup errors.

SIGKILL проверяет process crash, не потерю питания/kernel page cache. SIGSTOP — зависший source, не настоящий network partition. Python suite не заменяет standalone C++ spool CRC/torn-tail/fsync-EIO tests, ASan/UBSan, MTR или SDK/package matrix. Smoke и совпавшие hashes не означают production certification или максимальную capacity.

Исторические результаты и ограничения последнего baseline: [план разделения, этап 0](cdc-plugin-separation-plan.md#этап-0-воспроизводимый-baseline). Подключение реальной реплики: [cdc-replica-setup.md](cdc-replica-setup.md).
