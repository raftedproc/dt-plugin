# Ревью кода PR #24 (`cdc-apply-speed`): CDC apply-путь, stage-счётчики, vacuum

- **Дата:** 2026-12-14.
- **Объект:** `drrtuy/duckdb-engine` PR #24, ветка `cdc-apply-speed` (cross-repo: head в `liqlos/duckdb-engine`), база `foundry`.
- **Снимок:** head `f32fc833b16a68610d5597e2d764bf7fb9ef9292` (`chore: release 2.0.1-3 for plugin API 10`), база `168611607ba6b6c45e68475c650345ea06917005`. 24 файла, +2261/−117, 8 коммитов.
- **Режим:** только чтение. PR не менялся, ветка не пушилась; `gh` использовался для чтения (`pr view`, `pr diff`, `pulls/24/commits`), затем ветка склонирована в отдельный каталог для контекста. Номера строк ниже — по файлам head-коммита (новая сторона диффа).
- **Что это:** ревью кода по скоупу «CDC apply-путь, работа с DuckDB API, многопоточность, ошибки binlog/DDL/транзакции, счётчики, тесты, стиль». Это не проверка производительности и не приёмка PR.

## 0. Коротко

PR несёт три разные вещи, и их надо оценивать по отдельности:

1. **ABI 10 и `stage_report`** — новое последнее поле `duckdb_engine_api_v1`, 48 счётчиков флаша/мержа в одном блоке, `VERSIONS` → `2.0.1-3`. Сделано аккуратно: поле добавлено в конец, плагин, собранный под API 10, но с `NULL`-указателем, грузится, размер передаётся вызывающим, память под структуру выделяет плагин.
2. **Всегда включённые изменения** — переделка оценки размера копии в vacuum (`dt_checkpointer`) и `shared_mutex` вокруг состояния нативного декодера. Это не эксперименты: они меняют поведение после апгрейда.
3. **Эксперименты merge-пути** за свитчами `duckdb_cdc_exp_*` (по умолчанию OFF) плюс вариант сборки DuckDB с другим `STANDARD_VECTOR_SIZE`.

**Главный вывод.** На пути по умолчанию (все `duckdb_cdc_exp_*` = OFF) я не нашёл ни падений, ни порчи данных; рефакторинг merge-пути сохраняет порядок и семантику операций (проверял по каждому изменённому месту). Риски сосредоточены в двух точках:

- **B2** — при `duckdb_cdc_exp_key_table_reuse=ON` ключевая таблица переиспользуется между мержами, а движок **не сериализует мержи**: `TakeMerge()`/`RequestMerge()` — `thread_local` (`runtime/delta_appender.cc:723-727`), глобального лока мержа нет. Два потока, которым плагин выдал мерж, могут одновременно вести один и тот же набор ключей одной таблицы: `DELETE FROM cdc_keys_*`, дозапись ключей и `DELETE ... WHERE EXISTS` идут без лока, поэтому часть строк переживёт удаление и будет вставлена повторно. Это единственное место в PR, где включённый эксперимент может испортить данные; на дефолте недостижимо.
- **E2–E4** — vacuum-оценка переписана и включена всегда. Логика оценки корректна и покрыта тестом на чистых функциях, но (а) `PickTable()` теперь отдаёт `error` и в раунде, где компактить нечего, а `CompactOnce()` превращает это в `failed`-рапорт в плагин (**E2**), (б) порог `vacuum_max_table_rows` сравнивается с живыми строками вместо stored, и убран fallback `wal_bytes_` — это изменение поведения без release-note и без MTR (**E3**), (в) для VARCHAR/BLOB ширина по-прежнему считается как 64 байта, и в случае «в блоках ничего нет» оценка = `live * 64`, то есть копия широкой таблицы может не влезть, а free-space gate её пропустит (**E4**). Тест это поведение фиксирует как ожидаемое (`CheckDeclaredWidthIsAGuess`).

**Счётчики.** Все 48 полей структуры заполняются, порядок совпадает с объявлением (проверил скриптом, см. Приложение A), единицы везде микросекунды, переполнения нет (`uint64` мкс ≈ 584 тыс. лет; `uses` — `uint32` при лимите ≤ 100000). Проблемы не в переполнении, а в семантике:

- в накопительные суммы попадает работа неудавшегося флаша (**B4**), и gauge-поля после неудачи описывают флаш, который не применился (**D5**);
- `stage_rows_by_generation` не чистится ни `Clear`, ни `ClearAll` — утечка на процесс и завышенный `flush_stage_rows` при повторном мерже (**B3**);
- заявленная в шапке согласованность снимка при `memory_order_relaxed` не достигается (**D6**);
- `merge_parallel_tables` пишется через `store()` и остаётся «замороженным» до следующего параллельного раунда, `chunk_rows_runs` считает не чанки, а таблицы (**D3**, **D4**).

В этом репозитории числовых `Duckdb_cdc_*` статус-переменных нет: единственная — `Duckdb_cdc_stage_experiments` (`ha_duckdb.cc:1991`), строковый дамп свитчей. Числа публикует плагин из `stage_report`, поэтому ниже проверяется именно контракт структуры и то, как движок её наполняет.

**Тесты.** В PR один новый бинарь — `runtime/dt_checkpointer_test.cc` (391 строка, чистые функции `EstimateCopy`/`DecideVacuumCandidate`/`DecideVacuumAffordable`/`VacuumSkipName`) плюс четыре проверки ABI в `common/plugin_api_test.cc`. На сам apply-путь (спул, stage-таблицы, ключевая таблица, сортировка ключей, дедуп, batch-DROP, повтор после сбоя) тестов нет вовсе. Новый бинарь не запускается в CI, хотя компилируется и проходит локально одной командой (проверил, **F2**).

**Блокеров на merge по коду я не вижу.** До релиза нужно закрыть E3 (release-note на изменение поведения vacuum) и A5 (документация: `architecture.md` всё ещё говорит «current release 2.0.1-2, ABI 9», а `CLAUDE.md` — «RPM release 2»). B2 — до того, как `cdc_exp_key_table_reuse` кому-либо включат.

## 1. Как проверялось

| Проверка | Способ | Результат |
|---|---|---|
| Объём и состав | `gh pr view 24 --json files`, `gh pr diff 24` (3145 строк), `pulls/24/commits` | 24 файла, +2261/−117, 8 коммитов; ядро — `delta_appender.cc` (692+/60−), `dt_checkpointer.cc/h` (190+/30− и 261+), `duckdb_context.h` (147+/4−) |
| Полнота `stage_report` | скрипт: поля структуры из `duckdb_plugin_api.h` vs присваивания в `FillStageReport` | 48 / 48, порядок идентичен, пропусков и лишних нет |
| Тест vacuum | `c++ -std=c++17 runtime/dt_checkpointer_test.cc && ./a.out` локально | компилируется standalone (в заголовке только STL), «all checks passed» |
| Исходники для контекста | `git clone --branch cdc-apply-speed git@github.com:liqlos/duckdb-engine` (cross-repo head) | чтение целых файлов, а не только хунков; поиск вызовов/мёртвого кода grep-ом |
| Мёртвый код | grep по всему дереву: `ObserveVacuum`, `VacuumStats`, `KeyCount`, `Impl::connection`, `merge_parallel` | часть объявленного не вызывается ниоткуда (E1, G2) |
| Документация | сверка утверждений `CLAUDE.md:57` и `docs/disabled-tests-plan.md:5` с деревом | 104 `*.test`, 24 в `disabled.def`, ровно 3 включённых с `have_debug.inc` (`create_table_column_timestamp`, `create_table_constraint`, `cross_engine_scan_error`), `duckdb_kill`/закомментированный `create_table_column` — как написано: **верно** |
| `STANDARD_VECTOR_SIZE` | `curl` DuckDB upstream `CMakeLists.txt` | опция существует (`set(STANDARD_VECTOR_SIZE ... CACHE STRING)`, добавляется в `CMAKE_CXX_FLAGS`) — передача `-DSTANDARD_VECTOR_SIZE` во ExternalProject корректна |

**Не проверялось:** сборка плагина (нет MariaDB SDK/тулчейна, а сборка DuckDB — часы), MTR, живые прогоны, гонки под нагрузкой. Всё, что ниже помечено как гонка (B2, C3) или как риск переполнения диска (E4), — вывод из чтения кода, а не воспроизведение; в §3 для таких пунктов сказано, как это проверить.

## 2. Сводная таблица

Severity: **medium** (стоит закрыть до релиза или до включения свитча), **low** (не блокирует), **info** (замечание/подтверждение). High/critical в этом PR по коду не нашлось — на дефолтной конфигурации путь остаётся прежним.

| ID | Sev | Где | Что не так |
|---|---|---|---|
| **B2** | medium | `runtime/delta_appender.cc:1173-1240, 1387-1413, 1505-1551` | переиспользуемая ключевая таблица не защищена от параллельного мержа той же таблицы: имя — только из (schema, table), лок держит лишь map, а не таблицу |
| **E4** | medium | `runtime/dt_checkpointer.cc:471-511, 563-570`; `runtime/dt_checkpointer.h:189-210` | VARCHAR/BLOB оцениваются в 64 байта; при «в блоках ничего нет» оценка = `live*64`, gate ×2 не спасает — копия широкой таблицы может залить диск |
| **B4** | medium | `runtime/delta_appender.cc:1840-1853` | накопительные счётчики мержа и gauge-поля обновляются и для неудавшегося флаша; повтор увеличивает `flush_keys_total` |
| **E2** | medium | `runtime/dt_checkpointer.cc:700, 1075` | `PickTable()` отдаёт `error`, когда компактить нечего, а `CompactOnce()` шлёт `failed` в `compaction_report` — плагин увидит «ошибку компакции» в обычном раунде |
| **E3** | medium | `runtime/dt_checkpointer.h:229-246, 2004-2018`; `runtime/dt_checkpointer.cc:514-572` | всегда включённое изменение поведения: `vacuum_max_table_rows` теперь про живые строки, fallback `wal_bytes_` удалён, ошибка измерения стала отказом |
| **E1** | medium | `runtime/dt_checkpointer.cc:421-470, 607-608, 699`; `runtime/dt_checkpointer.h:288-330` | `ObserveVacuum()` не вызывается ниоткуда: вся новая статистика vacuum считается (и держит `mutex_` + map на каждую таблицу раунда) и не публикуется |
| **F1** | medium | весь PR | нет ни одного теста на apply-путь: stage-счётчики, reuse ключевой таблицы, сортировка ключей, дедуп, batch-DROP, повтор после сбоя |
| **F2** | medium | `.github/workflows/build-foundry.yml:21-34`; `runtime/CMakeLists.txt:43-47` | новый `dt_checkpointer_test` не запускается в CI (и никем не запускается под `-DDUCKDB_UNIT_TESTS=ON`), хотя компилируется standalone |
| **B1** | low | `runtime/delta_appender.cc:1362, 1375-1386` | проверка «в батче смешались две кодировки ключа» стоит после `plan.rows= std::move(rows)` и итерирует уже пустой вектор — недостижима |
| **B3** | low | `runtime/duckdb_context.h:117-139`; `runtime/delta_appender.cc:1945-1986` | `stage_rows_by_generation` не чистится `Clear`/`ClearAll`: запись на каждую брошенную генерацию, память не возвращается |
| **D6** | low | `runtime/duckdb_context.h:44-49`; `duckdb_plugin_api.cc:182-233` | шапка обещает согласованный снимок счётчиков, а чтения `memory_order_relaxed` без seqlock этого не дают |
| **D1** | info | `runtime/duckdb_context.h:61-143`; `duckdb_plugin_api.cc:182-233` | единицы (мкс), диапазоны и переполнение — **в порядке**; числовых `Duckdb_cdc_*` в репозитории нет, только `Duckdb_cdc_stage_experiments` |
| **C3** | low | `runtime/dt_experiments.cc:8-16`; `runtime/dt_native_stage.cc:373-385, 640-650`; `runtime/delta_appender.cc:1274-1286` | свитчи читаются из рабочих потоков без синхронизации, а `SET GLOBAL` может их писать; часть свитчей меняет представление строк внутри одного батча |
| **B5** | low | `runtime/delta_appender.cc:925-946` | при раннем `return` для уже зарегистрированной stage-таблицы дельта строк не списывается и достанется следующей регистрации (другая таблица/генерация) |
| **B6** | low | `runtime/delta_appender.cc:854-880` | batch-DROP считает `stage_clear_batch_*` до выполнения и меняет семантику отказа с «по таблице» на «всё или ничего» |
| **B7** | low | `runtime/delta_appender.cc:1485-1503, 1857-1864` | `StatementRows()` может бросить на NULL-счётчике, а в `ApplyRows`/`MergeStage`/`CdcStage::Merge` нет `try/catch` — исключение уйдёт в `commit()` MariaDB |
| **A5** | low | `docs/architecture.md:64-66`; `CLAUDE.md:131-134` | документация противоречит себе после бампа: «current release 2.0.1-2, ABI 9» рядом с «ветка поднимает до 10»; «RPM release 2» при `VERSIONS 2.0.1-3` (release выводится из последней цифры, будет 3) |
| **A1** | low | `duckdb_plugin_api.h:60-70`; `duckdb_plugin_api.cc:235-242` | у `duckdb_cdc_stage_report` нет ни версии, ни `struct_size` внутри, а копирование позиционное — «только добавлять в конец» нигде не записано |
| **A2** | low | `duckdb_plugin_api.h:61-70` | «все поля монотонны, кроме двух gauge последнего мержа» — gauge-полей пять (и шестое пишется через `store()`) |
| **A3** | low | `runtime/delta_appender.cc:1495-1503, 1513-1514` | `rows_deleted_unknown` — «мержи без счётчика DELETE», а считается по statements и растёт также на **ошибочном** DELETE |
| **D2** | low | `runtime/duckdb_context.h:268-279` | `last_flush_only_us` обновляется только когда было что флашить: «последний вызов» на деле «последний непустой» |
| **D3** | low | `runtime/delta_appender.cc:1835` | `merge_parallel_tables` — `store()`, то есть gauge, но описан как сумма; после последовательного флаша не сбрасывается |
| **D4** | low | `runtime/dt_native_stage.cc:373-385, 640-650` | `chunk_rows_runs` считает stage-таблицы, а не чанки; `int_key_runs`/`key_arena_runs` — тоже таблицы, хотя имена говорят «runs» |
| **D5** | low | `runtime/delta_appender.cc:1845-1852` | gauge `flush_keys`/`flush_stage_rows` заполняются и после неудачи, то есть описывают флаш, который не применился |
| **E5** | low | `runtime/dt_checkpointer.cc:471-472` vs `:516` | `DeclaredRowWidth()` открывает **второе** соединение на каждого кандидата, хотя у `TableBytes()` уже есть своё |
| **E6** | info | `runtime/dt_checkpointer.cc:542` | проверка `blocks.IsNull()` недостижима (`count(DISTINCT ...)` не бывает NULL); текст ошибки про block size покрывает два разных случая |
| **C1** | low | `runtime/delta_appender.cc:1606-1623, 1789-1837` | параллельный мерж скомпилирован только под `DUCKDB_CDC_TEST_HOOKS` и по собственному комментарию в 3,6 раза медленнее — 60 строк мёртвого кода в прод-сборке |
| **C4** | info | `runtime/duckdb_context.h:22, 146-155` | `getrusage(RUSAGE_THREAD)` + `<sys/resource.h>` — только Linux; CI и пакеты Linux-only, но dev-сборка на macOS сломается |
| **G1** | low | `ha_duckdb.cc:1793-1862` | 8 почти одинаковых сеттеров + три пустые строки подряд (`:1863-1865`) |
| **G2** | low | `runtime/dt_stage_rows.h:29`; `runtime/dt_native_stage.cc:103` | мёртвые `KeyCount()` и `NativeBatch::Impl::connection` |
| **G3** | low | `runtime/delta_appender.cc:1770-1788` | вывод отвергнутого эксперимента (3,6× медленнее) оставлен в коде над веткой, которая компилируется только в тестовой сборке |
| **G4** | low | `runtime/delta_appender.cc:942` | магическая база `(worker+1) << 40` — неявно ограничивает и число воркеров, и число строк на воркера |
| **G6** | low | `tools/build-duckdb-variant.sh:63-68` | безусловный `ccache`, `-fpermissive` поверх пользовательских флагов, нет валидации `--vector-size`/`--name`; скрипт нигде не упомянут |
| **G5** | info | изменённые `*.cc`/`*.h` | `TODO`/`FIXME`/`XXX`/`HACK` и отладочного вывода нет (grep) |
| **B9** | low | `runtime/delta_appender.cc:1628-1673` | тело `ApplyMaterialized` сдвинуто на 4 пробела, как будто осталось внутри удалённого `if` |
| **F3** | low | `runtime/dt_checkpointer_test.cc` | не покрыты `TableBytes` (SQL, NULL/пустые блоки), `DeclaredRowWidth` (типы), `PickTable` (порядок кандидатов, space gate) |
| **G7** | info | `common/plugin_api_test.cc:14`; `common/plugin_api_fake_engine.cc:100-104` | `memset` без `<cstring>` (работает только через `<string.h>` из публичного заголовка) |
| **A4** | info | `duckdb_plugin_api.cc:182-242`; `common/plugin_api_test.cc:45-54` | заполнение всех 48 полей и совместимость с `NULL`-указателем — **корректны**, проверено |
| **B8** | info | `runtime/dt_native_stage.cc:468-503` | логика dedup-перезаписи строки — **корректна** (индекс чанка, deque для ключей, перенос `#mdb_row_no`) |
| **C2** | info | `runtime/dt_native_stage.cc:102-110, 268-272, 591-594` | `shared_mutex` вокруг meta/plans/checksum — **корректная** правка, рекурсивных захватов нет |
| **E7** | info | `runtime/dt_checkpointer.h:189-260` | математика `EstimateCopy` (аффинный worst case, границы, разложение на persisted_live/dead_rows) — **верна** |

## 3. Детали

### 3.1. API 10 и `stage_report`

**A4 — заполнение структуры (проверено, не баг).** Скрипт сравнил поля `struct duckdb_cdc_stage_report` (`duckdb_plugin_api.h:71-121`) с присваиваниями в `FillStageReport()` (`duckdb_plugin_api.cc:182-233`): 48 из 48, порядок идентичен. `StageReport()` (`duckdb_plugin_api.cc:235-242`) копирует `min(size, sizeof(full))` из локальной обнулённой структуры, поэтому «старый плагин с меньшим size» и «новый плагин с большим size» оба безопасны; плагин обязан обнулить блок до вызова — это записано в шапке (`duckdb_plugin_api.h:152-157`). `duckdb_engine_api_get()` (`:169-180`) по-прежнему требует `struct_size >= sizeof(*api)`, а тест явно проверяет, что `stage_report == NULL` **не** мешает загрузке (`common/plugin_api_test.cc:45-50`) — это соответствует обещанию «поле в конце, поэтому старый движок/плагин не ломается».

**A1 (low) — append-only контракт структуры нигде не зафиксирован.** `duckdb_cdc_stage_report` копируется позиционно (`memcpy` по смещениям), но внутри нет ни версии, ни размера, и в комментарии (`duckdb_plugin_api.h:60-70`) не сказано, что поля можно только дописывать в конец. Правило «в конец» соблюдено для `stage_report` в `duckdb_engine_api_v1` и даже вынесено в комментарий (`:152-157`), а для самой структуры отчёта — нет: если API 11 вставит поле в середину, обе стороны прочитают мусор без единой ошибки, `size` не поможет. *Фикс:* строка-контракт в комментарии + `static_assert(sizeof(duckdb_cdc_stage_report) == 48 * 8)` или константа `DUCKDB_CDC_STAGE_REPORT_BYTES`, которую обе стороны проверяют.

**A2 (low) — шапка неверно описывает gauge-поля.** `duckdb_plugin_api.h:61-70`: «Every field is monotone except the two gauges of the last merge». На деле gauge-полей пять: `last_flush_only_us`, `last_merge_us`, `last_merge_cpu_us`, `flush_keys`, `flush_stage_rows`, плюс `merge_parallel_tables` пишется через `store()` (`runtime/delta_appender.cc:1835`) и ведёт себя как gauge. *Фикс:* перечислить gauge-поля по именам — по этому тексту плагин решает, что считать дельтой, а что абсолютным значением.

**A3 (low) — `rows_deleted_unknown` считает не то, что написано.** Объявлено «merges whose DELETE reported no row count» (`duckdb_plugin_api.h:80`), а `AccountStatementRows()` (`runtime/delta_appender.cc:1495-1503`) вызывается на каждый DELETE и увеличивает счётчик также когда DELETE **завершился ошибкой** (`StatementRows()` возвращает −1 при `HasError()`), то есть «unknown» и «failed» смешаны. *Фикс:* либо считать по мержам (один инкремент, если хотя бы один DELETE не дал счётчик), либо переименовать в `delete_counts_missing` и добавить отдельный `delete_errors`.

**A5 (low) — документация противоречит себе.** `docs/architecture.md:64-66` в одном абзаце: «The current release is 2.0.1-2, with ABI 9» и «The cdc-apply-speed branch raises the ABI to 10 … so it needs a new release version before it ships», хотя `VERSIONS` уже `2.0.1-3` (`CLAUDE.md:131`). `CLAUDE.md:134` сохраняет «RPM release 2», но `cmake/duckdb-release.cmake` выводит release из последней цифры версии (`STRING(REGEX MATCH [0-9]+$ ...)`), то есть у `2.0.1-3` будет release **3**. *Фикс:* переписать два предложения после бампа (и решить, что релиз — `2.0.1-3` с release 3).

### 3.2. CDC apply-путь (`runtime/delta_appender.cc`)

**B2 (medium) — переиспользуемая ключевая таблица не сериализована между мержами.**

*Что не так.* При `duckdb_cdc_exp_key_table_reuse=ON` таблица ключей одной целевой таблицы живёт между флашами. Полный цикл одного мержа — это четыре раздельных обращения к ней: `DELETE FROM cdc_stage.main.cdc_keys_<hash>` перед дозаписью (`:1406`), `Appender` с ключами удаляемых строк (`:1432-1480`), `DELETE FROM <target> ... WHERE EXISTS (SELECT 1 FROM cdc_keys_... )` (`:1510-1511`) и `DELETE FROM cdc_stage.main.cdc_keys_...` после (`:1539`). Между ними лок `keys_table_mutex` **не держится** — он защищает только сам `std::map` (`:1196-1209, 1212-1216, 1547-1550`). Имя таблицы выводится только из `(schema, table)` (`KeysTableName`, `:1041-1049`), а ключ кэша включает ещё `pk_list` и `DESCRIBE`-форму (`:1195`), поэтому создание/пересоздание (`:1217` `DROP TABLE IF EXISTS`, `:1226` `CREATE TABLE`) идёт по общему физическому имени без лока.

*Доказательство.* Сериализации мержей в движке нет: `CdcStage::RequestMerge()`/`TakeMerge()` работают с `thread_local` (`:723-727`), `MergeStage()` не берёт глобального лока на время работы (только `stage_mutex` на сбор `targets`, `:1679-1693` и на регистрацию материализованных строк, `:1730-1737`), а `CdcStage::Merge()` (`:1857-1864`) — просто вызов `MergeStage` с логированием. При этом `DuckdbThdContext::flush_appenders()` (`runtime/duckdb_context.h:268-299`) вызывается из семи мест `ha_duckdb.cc` (109, 146, 510, 913, 1152, 1210, 1378), то есть на любом коммите плагина; мерж выполняет тот поток, у которого в `thread_local` стоит заявка. Если плагин когда-нибудь будет коммитить с двух потоков (или переиспользует соединение в двух коммиттерах), два мержа одной таблицы начнут делить один набор ключей: поток A удалит ключи потока B до `DELETE ... EXISTS`, часть строк B переживёт удаление и будет вставлена повторно (дубликаты PK/строк), а поток B может `DROP`-нуть таблицу, которую A ещё читает. Ровно об этом предупреждает и собственный комментарий PR в `dt_native_stage.cc:102-109`: «the invariant is not written down anywhere in the plugin», — но защиту получает только нативный декодер, а не ключевая таблица.

*Фикс (любой из трёх).* (1) `std::mutex merge_mutex` на весь `MergeStage` — самый дешёвый и честный вариант, последовательный мерж всё равно быстрее параллельного (это измерено в самом PR, `:1770-1774`); (2) включить идентификатор генерации/флаша в имя ключевой таблицы (`cdc_keys_<hash>_<generation>`) и держать кэш в расчёте на одну живую таблицу; (3) перенести ключевую таблицу в stage-путь с `std::shared_ptr`-владением и держать лок на всё время `PrepareRows` → `ApplyRows`.

*Как проверить.* Плагином с двумя коммиттерами или тестовым хуком, который вызывает `StageRequestMerge` из двух потоков на одну таблицу, под `-DDUCKDB_CDC_TEST_HOOKS` и с `cdc_exp_key_table_reuse=ON`; ожидаемо — либо дубликаты ключей в target, либо `write-write conflict` от DuckDB.

**B1 (low) — проверка смешанных кодировок ключа недостижима.**

*Что не так.* `PrepareRows()` берёт `rows` (список `StageRows` одной таблицы), в `:1362` делает `plan.rows= std::move(rows)` и только в `:1375-1386` проверяет, что у всех стадий одинаковый `int_encoded`:

```
1362:  plan.rows= std::move(rows);
...
1375:  int encoding= -1;
1376:  for (const auto &stage : rows)      // rows уже пуст после move
1377:  {
1378:    const int current= stage->int_encoded ? 1 : 0;
...
1383:      error= "key encoding changed inside a batch";
```

*Доказательство.* `std::vector` после `std::move` валиден, но пуст; цикл не выполняется ни разу, `encoding` остаётся −1, ошибка не выдаётся никогда. При этом на этой проверке держится обещание из `ha_duckdb.cc:414-420`: «The key of a stage table is encoded with the setting the table was written under, and the merge refuses a batch that carries two encodings» — то есть комментарий к `cdc_exp_int_key` описывает защиту, которой нет. Сейчас смешать кодировки в одной таблице, насколько я вижу, нельзя (`single_int` выводится из плана таблицы, а смена PK-набора ловится `SamePlan()` в `Inject`), поэтому это «спящая» защита, а не активный баг; но она станет настоящей, как только кодировка станет настраиваемой на батч.

*Фикс.* Перенести блок проверки выше `std::move` (или итерировать `plan.rows`). Одна строка.

**B5 (low) — атрибуция stage-строк по воркеру теряет дельту при раннем `return`.** `CdcStage::Register()` (`:925-946`) сначала ищет `stage_table` в уже зарегистрированных и делает `return` (`:933-934`), и только потом списывает дельту: `staged= stage_row - base - stage_rows_reported` (`:943`). `stage_rows_reported` — `thread_local` (`:722`), `stage_row` двигает `NextRow()` (`:905`) на каждый `Append` (`:143, 225`). Сценарий: `flush_all()` упал на середине и не очистил `m_append_infos` (`:649-666`), плагин повторяет коммит — тот же `(schema, table, generation, worker)` даёт то же имя stage-таблицы (`CdcStage::TableName` в `Initialize`, `:1172-1174`), `CREATE TABLE IF NOT EXISTS` дописывает строки в неё же, `Register()` выходит по раннему `return`, дельта остаётся «в долгу» и достанется следующей регистрации (другая таблица или другая генерация), а если поток больше не зарегистрирует ничего — пропадёт. *Фикс:* списывать дельту до проверки на дубликат (или считать `stage_rows` прямо в `NextRow()` — там же, где инкремент, это одна атомарная операция на строку).

**B3 (low) — `stage_rows_by_generation` не очищается.** `TakeStageRows(first, last)` (`runtime/duckdb_context.h:130-140`) — единственное место, где `std::map` уменьшается. `CdcStage::Clear()` (`delta_appender.cc:1873-1943`) снимает `stage_targets` и дропает таблицы, но запись в `stage_rows_by_generation` оставляет; `CdcStage::ClearAll()` (`:1945-1986`) чистит `stage_targets`, `keys_table_cache`, `retention`, но не карту строк (проверено grep-ом: имя встречается только в `duckdb_context.h` и в `TakeStageRows`). Последствия: (а) запись на каждую брошенную генерацию на всё время жизни процесса; (б) если позже мерж запросят на диапазон, включающий брошенную генерацию, `flush_stage_rows` (`:1845`) покажет строки, которых в stage уже нет. *Фикс:* в `Clear()` и `ClearAll()` вычитать/удалять диапазон из `stage_rows_by_generation`.

**B4 (medium) — накопительные счётчики мержа включают неудавшуюся работу.** В `MergeStage()` блок `:1840-1853` выполняется **после** того, как `failed` уже известен:

```
1840:  if (failed && side) DropKeysTables(*side, plans);
1845:  cdc_stage_counters.flush_stage_rows.store(staged, ...);
1846:  uint64_t keys= 0;
1848:    keys+= plan.second.keys;                        // все планы, включая неприменённые
1852:    cdc_stage_counters.flush_keys_total.fetch_add(keys, ...);
1854:  return failed;
```

*Доказательство.* `plans` наполняется в `PrepareRows()` до применения (`:1716-1719`), а `ApplyRows`/`ApplyMaterialized` могут упасть на любой таблице — тогда часть таблиц применена, часть нет, но `flush_keys_total`, `flush_keys`, `merge_rows_targets`/`merge_table_targets` (инкременты в `:1760, 1765`) уже/всё равно посчитаны. Плюс `TakeStageRows()` (`:1696`) к этому моменту **уже стёр** записи, поэтому повторный мерж покажет `flush_stage_rows = 0`, хотя строки будут те же. Плагин публикует эти поля как свои `Duckdb_cdc_*`, и на стенде, где сбои apply — обычное дело, «сумма ключей всех мержей» окажется завышенной, а `flush_stage_rows` — заниженным. *Фикс:* считать и публиковать только при `!failed` (или по каждому реально применённому плану), а `TakeStageRows` вызывать после успеха либо возвращать значение обратно в карту при ошибке.

**B6 (low) — batch-DROP: счётчики до успеха и смена семантики отказа.** `DropStageTables()` (`:854-880`): при `CdcExpStageClearBatch()` и `names.size() > 1` инкременты `stage_clear_batch_runs`/`_tables` (`:864-865`) идут до `BEGIN; DROP ...; COMMIT;` (`:866-873`), поэтому упавшая транзакция всё равно засчитывается как «удалено одним statement-ом». Кроме того прежний цикл (`:874-887`) дропал таблицы по одной и продолжал после первой ошибки, а batch-вариант — «всё или ничего»: одна кривая таблица теперь не даёт удалить остальные (утечка stage-таблиц в `cdc_stage`). *Фикс:* инкрементить после успеха и при ошибке откатываться на per-table цикл.

**B7 (low) — `StatementRows()` может бросить, `try/catch` вокруг мержа нет.** `:1488` `chunk->GetValue(0, 0).GetValue<int64_t>()` на NULL-значении бросит `duckdb::Exception`; `AccountStatementRows()` вызывается из `ApplyRows` (`:1513-1514`) и `ApplyMaterialized` (`:1670-1672`), у которых нет `catch`, у `MergeStage` тоже, у `CdcStage::Merge` (`:1857-1864`) — только логирование. Исключение уйдёт в `DuckdbThdContext::commit()` (`runtime/duckdb_context.h:268-299`) и дальше в коммит MariaDB. На практике DELETE/INSERT всегда возвращают счётчик, поэтому это латентная дыра, но дешёвая в закрытии: `if (value.IsNull()) return -1;` плюс `try/catch` в `Merge` по образцу `NativeInject` (`duckdb_plugin_api.cc:329-342`).

**B8 (info) — dedup-перезапись строки проверена, ошибок нет.** `Sink::Emit()` в режиме `cdc_exp_dedup_batch` (`runtime/dt_native_stage.cc:468-503`) хранит в `seen` пару `(индекс чанка, строка)`, где индекс — `out->chunks.size()` на момент записи, то есть ровно будущий индекс после `Flush()`; `key_store` — `std::deque<std::string>`, поэтому `string_view` в `seen` не инвалидируются при росте; повторная запись делает `WriteRow(..., overwrite=true)` и переносит `#mdb_row_no` более поздней строки (`:538-541`), так что выбор победителя в мерже (`ORDER BY batch_no DESC, row_no DESC`) сохраняется. Проверял оба направления — delete поверх insert и insert поверх delete — оба корректны.

**B9 (low) — форматирование `ApplyMaterialized`.** `:1628-1673`: тело функции сдвинуто на 4 пробела (как будто осталось внутри удалённого `if`). На поведение не влияет, но при следующем рефакторинге легко принять за вложенный блок.

### 3.3. Многопоточность

**C2 (info) — `shared_mutex` в нативном декодере: правка корректна.** `NativeBatch::Impl::mutex` (`runtime/dt_native_stage.cc:102-110`) закрывает `meta`, `plans`, `checksum`; `Prepare()` берёт `unique_lock` (`:268-272`), `Inject()` и `Known()` — `shared_lock` (`:592-594`, `:232`), `Describe()/Forget()` — `unique_lock` (`:236-241`). Рекурсивных захватов нет: `Known()`/`Describe()` не вызываются изнутри `Inject()`; `s.checksum` читается один раз под shared-lock. Плагин, который джойнит inject-воркеры перед `Prepare()`, от этого становится быстрее, а не медленнее; если дисциплина нарушится, будет корректная блокировка, а не гонка.

**C3 (low) — свитчи читаются из потоков без синхронизации.** `runtime/dt_experiments.cc:8-16` — обычные `my_bool`/`ulonglong`, а читаются они в `Sink::NewChunk()`/`Emit()` (`:373-385, 640-650`), `PrepareRows()` (`delta_appender.cc:1274-1286, 1318, 1387`) и в нативном мерже. Все они меняются `SET GLOBAL` (`ha_duckdb.cc:1793-1862`), причём `PLUGIN_VAR_READONLY` стоит только у `cdc_exp_int_key`, и именно там комментарий объясняет, почему менять на ходу нельзя. По той же логике `key_arena`/`dedup_batch`/`chunk_rows` меняют представление строк **внутри одного батча** (разные `Sink` одного батча получат разные настройки), а чтение неатомарного `my_bool` — формально UB/TSAN. *Фикс:* `PLUGIN_VAR_READONLY` для `key_arena`/`dedup_batch`/`chunk_rows` (как у `int_key`), либо снимать снимок настроек в начале батча и передавать его в `Sink`/`PrepareRows` явно.

**C1 (low) — параллельный мерж: мёртвый код в прод-сборке.** `MergeWorkers()` (`:1606-1623`) в обычной сборке возвращает 1, а весь параллельный блок — под `#ifdef DUCKDB_CDC_TEST_HOOKS` (`:1789-1837`). Собственный комментарий (`:1770-1774`) сообщает, что четыре соединения дали 191,6 мс против 53,1 мс, то есть эксперимент отвергнут. 60 строк, две лишние `CreateConnection()` на воркера и обработка ошибок через `bad`/`first_error` остаются в дереве без теста. Плюс запись с нескольких соединений в одну базу DuckDB не обрабатывает `write-write conflict`: конфликт придёт как `HasError` и уронит весь флаш. *Фикс:* либо вынести в отдельный тестовый TU, либо удалить, оставив вывод в сообщении коммита.

**C4 (info) — Linux-only CPU-время.** `runtime/duckdb_context.h:22` безусловно включает `<sys/resource.h>`, `ThreadCpuUs()` (`:146-155`) использует `getrusage(RUSAGE_THREAD)`. На macOS `RUSAGE_THREAD` нет — сломается dev-сборка. CI (`ubuntu-24.04`, `almalinux:10`) и пакеты Linux-only, так что это info; если macOS нужен, `#ifdef __linux__` и возврат 0.

### 3.4. Счётчики (`duckdb_cdc_stage_report`)

**D1 (info) — диапазоны и единицы.** 48 `uint64` в микросекундах/штуках; переполнение невозможно (`uint64` мкс ≈ 5,8·10^5 лет), `KeyCacheEntry::uses` — `uint32` при лимите ≤ 100000 (`ha_duckdb.cc:1860-1862`), `stage_keys_counter` — `std::atomic<uint64_t>` (`delta_appender.cc:959`). Все накопительные поля — `fetch_add`, все gauge — `store`. В репозитории числовых `Duckdb_cdc_*` нет: есть только `Duckdb_cdc_stage_experiments` (`ha_duckdb.cc:1968-1991`), который печатает свитчи и `min(chunk_rows, STANDARD_VECTOR_SIZE)`; числа публикует плагин.

**D6 (low) — «согласованный снимок» не обеспечен.** `runtime/duckdb_context.h:44-49`: «Every field is written by whichever thread did the work and read through the plugin status lock with a single call, so a reader never pairs a figure from before a flush with one from after it». `FillStageReport()` (`duckdb_plugin_api.cc:182-233`) читает все 48 полей с `memory_order_relaxed`, лок плагина с писателями движка не связан, поэтому статус-чтение может увидеть `flush_only_us` уже после флаша, а `merge_us` — ещё до мержа того же коммита (таймеры ставятся в разные моменты, `duckdb_context.h:277-278` и `:288-292`). На числа это влияет в пределах одного коммита, на диагностику — заметно, когда по `flush_only_us + merge_us` сверяют COMMIT. *Фикс:* либо ослабить формулировку, либо добавить поколение (seqlock): `uint64_t epoch`, `fetch_add` в начале/конце мержа, плагин перечитывает блок, если epoch изменился.

**D2 (low) — `last_flush_only_us` — «последний непустой».** `flush_appenders()` (`duckdb_context.h:268-279`) обновляет gauge только внутри `if (m_appenders && !m_appenders->is_empty())`. Коммит без appender-ов gauge не трогает, и `last_flush_only_us` может месяцами описывать старый флаш. Такое же поведение у `merge_*`-gauge. *Фикс:* либо документировать («последний непустой»), либо писать 0 в ветке «нечего флашить».

**D3 (low) — `merge_parallel_tables` — gauge, а не сумма.** `:1835` `merge_parallel_tables.store(items.size())`; после последовательного флаша не сбрасывается, поэтому в статусе висит число таблиц последнего параллельного раунда (а он бывает раз в жизни). Объявлено как «tables that went through that dispatch» (`duckdb_plugin_api.h:87`), что читается как сумма. *Фикс:* `fetch_add` (счётчик `merge_parallel_runs` уже есть), а для gauge — сбрасывать в 0 в последовательной ветке.

**D4 (low) — имена счётчиков расходятся со смыслом.** `chunk_rows_runs` (`dt_native_stage.cc:373-385`) инкрементится один раз на `Sink`, то есть на stage-таблицу, а называется «stage chunks that started from the configured row capacity»; `int_key_runs`/`key_arena_runs` (`:640-650`) тоже считают stage-таблицы. Комментарии в структуре (`duckdb_plugin_api.h:113-119`) это уточняют, но имена — нет. *Фикс:* `chunk_rows_tables`, `int_key_tables`, `key_arena_tables`.

### 3.5. Checkpoint / vacuum (`runtime/dt_checkpointer.*`)

**E1 (medium) — новая статистика vacuum не публикуется.** `ObserveVacuum()` (`dt_checkpointer.cc:421-425`) объявлен публичным (`dt_checkpointer.h:323`) и не вызывается ни из `ha_duckdb.cc`, ни из `duckdb_plugin_api.cc`, ни из плагина — проверено grep-ом по всему дереву (`ObserveVacuum`, `VacuumStats`, `vacuum_stats_` встречаются только в `dt_checkpointer.*`). При этом `CountSkip()` (`:427-452`) на **каждую** неподходящую таблицу раунда пишет `last_reason[table]= "..."` в `std::map<std::string, std::string>` и берёт `mutex_`, `PickTable()` чистит эту map в начале раунда (`:607-608`), `CountEstimate()` (`:454-469`) и `picked` (`:699`) тоже никем не читаются. На схеме с тысячами таблиц это тысячи вставок/копий строк и захватов мьютекса на каждый `vacuum_every`-коммит ради данных, которых никто не видит. *Фикс:* либо довести до `SHOW STATUS`/API (одно поле на причину + `last_reason` через отдельный вызов), либо выкинуть из PR — сейчас это половина коммита `6b1d5c3`, невидимая снаружи.

**E2 (medium) — `CompactOnce` шлёт `failed` в обычном раунде «компактить нечего».**

*Что не так.* `PickTable()` возвращает пустое имя и в случае «кандидатов нет», и в случае «были кандидаты, но размер не измерился»; во втором случае он кладёт причину в `error` (`:700` `if (name.empty()) error = first_error;`). `CompactOnce()` (`:1069-1076`) теперь вызывает `fail(error)` при непустом `error` даже когда `picked` истинно, а `fail()` дергает `compaction_report_` плагина с `failed=1` (`:1047-1051`).

*Доказательство.* `fail()` — это колбэк в плагин (`duckdb_plugin_api.cc:110-118` собирает `duckdb_compaction_report` с `failed`), то есть плагин зафиксирует ошибку компакции в раунде, где компакция просто не нашла, что копировать (например, единственная таблица не отдала `pragma_database_size()`). `NoteSwapFailure()` в `PickTable` (`:676`) ограничивает частоту backoff-ом, но первое срабатывание будет на каждом «плохом» столе. Раньше такие ошибки молча терялись — это была другая крайность, но теперь метрика ошибок компакции перестаёт означать «компакция упала». *Фикс:* вернуть из `PickTable()` исход (`Picked` / `NothingToDo` / `MeasurementFailed`) и `fail()` вызывать только для третьего, с `sql_print_warning` один раз на стол.

**E3 (medium) — всегда включённое изменение поведения без release-note.** Заголовок PR и его тело обещают «merge experiments … off by default; with every switch off the merge path behaves as before», но `TableBytes()`/`DeclaredRowWidth()` (`:471-572`), `EstimateCopy()`/`DecideVacuumCandidate()`/`DecideVacuumAffordable()` (`dt_checkpointer.h:189-260, 2004-2028`) и правки `PickTable()`/`CompactOnce()` (`:574-706, 1069-1076`) включены всегда. Что меняется для пользователя: (1) `duckdb_cdc_vacuum_max_table_rows` теперь сравнивается с живыми строками, а не с `duckdb_tables().estimated_size` — таблицы, которые раньше навсегда исключались порогом, снова попадают в компакцию (это и есть цель коммита, но это изменение политики); (2) при `persisted_rows = 0` оценка больше не `wal_bytes_`, а `live * declared_width`; (3) отсутствие `block_size`, `pragma_storage_info` или `duckdb_columns()` теперь **отказ** компакции, а не «возьмём wal_bytes_». Для апгрейда это три разных поведения сразу. *Фикс:* строка в release notes/`docs/`, MTR или хотя бы запись в `CLAUDE.md` о смене семантики порога; PR body стоит поправить.

**E4 (medium) — VARCHAR/BLOB по 64 байта: gate ×2 не покрывает широкие строки.** `DeclaredRowWidth()` (`:471-511`) суммирует «объявленные» ширины: для `VARCHAR%`/`BLOB%`/`VARINT%`/`BIT%` — 64, для остальных неизвестных — 256. В случае `CopyBasis::EmptyFile` (в блоках нет ни одной строки, `dt_checkpointer.h:194-205`) оценка целиком `live * max(64, width)`. Таблица с 7 млн живых строк и VARCHAR-ами по 4 КБ в этом режиме оценивается в 448 МБ при реальной копии 28 ГБ; `DecideVacuumAffordable()` требует свободных `2 * 448 МБ`, gate открывается, копия пишет 28 ГБ — на файловой системе, где лежит и сама база, и её WAL. Тест это поведение **фиксирует** как ожидаемое: `CheckDeclaredWidthIsAGuess` (`dt_checkpointer_test.cc:2302-2314`) прямо проверяет `estimate.bytes < 7e6 * 4000`. Старый код в этом случае брал `wal_bytes_`, то есть был не лучше, — это не регрессия, но PR заявляет честную оценку, а дыра остаётся. *Фикс (дешёвый):* для переменных типов брать выборочную среднюю длину (`SELECT avg(octet_length(c)) FROM t USING SAMPLE 10000 ROWS` по каждой колонке) или, если `persisted_rows = 0` и в таблице есть VARCHAR/BLOB, требовать запас не ×2, а ×4–×8 по числу таких колонок; ещё проще — запрещать компакцию таблицы без блоков, если оценка по фиксированным ширинам заметно меньше `free/2`. Как минимум — вынести риск в release-note.

**E5 (low) — лишнее соединение на кандидата.** `DeclaredRowWidth()` (`:471-472`) зовёт `DuckdbManager::CreateConnection()` для каждого кандидата, а `TableBytes()` (`:516`) уже создал своё. `PickTable()` вызывает `TableBytes` только для отфильтрованных кандидатов, так что это не O(все таблицы), но два открытия соединения (с настройкой DuckDB) на кандидата в фоновом цикле vacuum. *Фикс:* передать `connection` аргументом.

**E6 (info) — `blocks.IsNull()` недостижим.** `:542`: первый подзапрос — `count(DISTINCT b)` (`:519`), он не бывает NULL; реально проверить можно только `block_size`. Текст ошибки «no block size» покрывает и «нет block_size», и «нет блоков» — при разборе логов это путает.

**E7 (info) — математика оценки корректна.** Проверил `EstimateCopy()` (`dt_checkpointer.h:192-216`): оценка аффинна по `new_live`, берётся максимум на концах отрезка `[new_live_min, new_live_max]`, границы корректно зажимаются при несогласованных счётчиках, `persisted_live + new_live == live_rows`, `persisted_live + dead_rows == persisted_rows` (при `persisted_rows >= 1`). `uint64_t`-вычитания безопасны, `std::ceil` к double — без переполнений на реальных объёмах. Тест покрывает 6 точек × 4 ширины, монотонность по трём осям, границы кандидатов и имена причин; я прогнал его локально — проходит.

### 3.6. Обработка ошибок: binlog, DDL, транзакции

- **Binlog-события.** `NativePrepare`/`NativeInject` (`duckdb_plugin_api.cc:310-342`) ловят `std::exception` и возвращают код/текст — исключения из `Build()`/`Packed()`/`Image()` через C-ABI не утекают. Отказ по «частичному образу» и «неизвестному типу события» реализован через `excluded`/`flags` и не роняет батч (`Prepare`, `:284-360`). Отдельно отмечу: `NativeInject` бросает при `row event without a prepared table` и при `table metadata changed inside a batch` — это верно, но означает, что частично застейдженные `Sink` уничтожаются, а `StageRows()`/`RegisterRows()` не вызываются (оба в конце функции, `:695-703`), то есть счётчик не расходится с реально зарегистрированными строками. Хорошо; жаль, что тот же приём не применён к `stage_rows_by_generation` (B3).
- **DDL.** Новых обработчиков DDL в PR нет; `CdcStage::RetainBreak()` (`:2012-2024`) по-прежнему ломает online-компакцию при DDL. Замечание: кэш ключевых таблиц (B2) при DDL не инвалидируется — если у таблицы меняется PK-проекция, `KeysCacheKey` меняется (в нём есть `pk_list` + `DESCRIBE`-форма, `:1195`), и старая запись стирается по имени (`:1212-1216`), но физическая таблица пересоздаётся (`:1217-1233`) в том числе под работающим мержем — это частный случай B2.
- **Транзакции.** Раскладка не изменилась: `DELETE FROM <target>` идёт на `connection` коммитящего потока (`:1510`), а работа с ключевой таблицей — на отдельном `side` (`:1518, 1539`, `side` из `DuckdbManager::CreateConnection()`, `:1705-1712`). Следствие прежнее: при откате транзакции плагина удаление и ключевая таблица уже применены/удалены, и корректность держится на том, что плагин переотправит батч и stage-строки сохранятся; новых поломок в этой схеме PR не вносит, но и не чинит. Единственное новое — batch-DROP в собственной транзакции (B6) и потенциальный выброс исключения (B7).

### 3.7. Тесты

**Что есть.** `runtime/dt_checkpointer_test.cc` (391 строка, новый): матрица `(persisted, deleted, inserted, live)` × 4 ширины, контрпример из ревью (10/8/5/7), bounded split, пустой файл, монотонность по трём осям, фильтр кандидатов, free-space gate, имена причин. Плюс 4 проверки в `common/plugin_api_test.cc:45-54`: `stage_report = NULL` не мешает `duckdb_engine_api_get`, `stage_report` со значением тоже, и плагин API 9 не цепляется к движку API 10 в обе стороны. Обе части я собрал и прогнал локально: тест vacuum проходит, standalone-компиляция работает без MariaDB-заголовков (в `dt_checkpointer.h` только STL).

**F1 (medium) — на apply-путь тестов нет.** Ни одного теста/сценария на: `PrepareRows` + `MergeStage` целиком, reuse ключевой таблицы (`AcquireKeysTable`, `ApplyRows` с `keys_reused`), сортировку ключей (`CdcExpSortKeys`), дедуп `Sink::Emit`, key arena, `int_key` и его защиту от смешивания (B1), batch-DROP (`DropStageTables`), `TakeStageRows`, и главное — **восстановление после сбоя**: упавший `ApplyRows` → `DropKeysTables` → повторный мерж; упавший `flush_all` → повторная регистрация (B5); `ClearAll` во время мержа. Это ровно те места, где PR меняет поток управления.

**F2 (medium) — новый тест не запускается в CI.** В `.github/workflows/build-foundry.yml:21-34` job `api-contract` собирает standalone только `common/plugin_api_test.cc` и `runtime/dt_stage_name_test.cc`; `dt_checkpointer_test` там нет. В CMake таргет появляется только под `-DDUCKDB_UNIT_TESTS=ON` (`runtime/CMakeLists.txt:43-47`, `build.sh:290-292`), и даже в этом режиме его никто не исполняет (ни `ctest`, ни скрипта). *Фикс:* две строки в job: `c++ -std=c++17 runtime/dt_checkpointer_test.cc -o ... && ...` — этого достаточно, тест намеренно не тянет ни DuckDB, ни MariaDB.

**F3 (low) — что не покрыто даже в новом тесте.** `TableBytes()` (сам SQL, `pragma_storage_info` с NULL/пустыми блоками, `block_size`), `DeclaredRowWidth()` (маппинг типов: `DECIMAL%`, `HUGEINT%`, `UUID%`, `INTERVAL`, `TIMESTAMP WITH TIME ZONE`, и fallback 256 для `STRUCT`/`LIST`/`MAP`), `PickTable()` (порядок `stable_sort` по `dead`, `space_warned_`, backoff `swap_failures_`). Это те места, где живут настоящие ошибки измерения, а не арифметика.

**F4 (info) — документация по тестам проверена.** `CLAUDE.md:57` и `docs/disabled-tests-plan.md:5`: 104 `*.test`, 24 в `disabled.def`, ровно 3 включённых с `have_debug.inc` (`create_table_column_timestamp`, `create_table_constraint`, `cross_engine_scan_error`), `duckdb_kill` (включает ещё `have_debug_sync.inc`) и закомментированный include в `create_table_column` — всё сходится с деревом. Единственное, чего не хватает: в PR body «MTR (79 pass, 3 debug-only skipped)» не складывается с 80 включёнными тестами, если «pass» — тесты, а не прогоны (в документации исторически считают прогоны, включая replication-комбинации). Стоит указать единицу измерения.

### 3.8. Стиль и поддерживаемость

- **G1 (low)** — `ha_duckdb.cc:1793-1866`: восемь почти идентичных `update_cdc_exp_*_cb` и три пустые строки подряд (`:1863-1865`). Ещё описание `cdc_exp_key_table_reuse_limit` (`:1861`: «the deleted rows of every flush stay in it until then, so 0 keeps them for the life of the process») не соответствует коду: таблица ключей очищается после каждого мержа (`runtime/delta_appender.cc:1539`), а не копится до пересоздания — DBA прочитает это как «растёт до лимита». Если MariaDB сохраняет значение без сеттера, достаточно `nullptr`; если нет — шаблон на тип. Сейчас это ~70 строк ради ничего.
- **G2 (low)** — мёртвый код: `StageRows::KeyCount()` (`runtime/dt_stage_rows.h:29`), `NativeBatch::Impl::connection` (`runtime/dt_native_stage.cc:103`), parallel-мерж в не-хук сборках (C1), `ObserveVacuum()`/`VacuumStats` (E1), недостижимая проверка кодировок (B1), `blocks.IsNull()` (E6).
- **G3 (low)** — `MergeStage()` держит «Serially, and measured to stay that way» (~10 строк вывода измерений) над веткой, альтернатива которой компилируется только в тестовой сборке. Такие выводы — место в commit message (там они и есть), а не в коде, который читают через год.
- **G4 (low)** — магические числа: `(uint64_t(stage_worker) + 1) << 40` (`delta_appender.cc:942`) — неявный контракт «до 2^24 воркеров, по 2^40 строк на воркера», нигде не названный константой; `64`/`256` в `DeclaredRowWidth` хотя бы описаны комментарием; `128` в `Sink::NewChunk` — прежний.
- **G5 (info)** — `TODO`/`FIXME`/`XXX`/`HACK` в изменённых C++ файлах нет (grep), отладочных `printf` нет; `sql_print_information` под `DUCKDB_CDC_TEST_HOOKS` — намеренные и закрыты `#ifdef`.
- **G6 (low)** — `tools/build-duckdb-variant.sh:63-68`: безусловный `-DCMAKE_CXX_COMPILER_LAUNCHER=ccache` (падение без ccache), `-DCMAKE_CXX_FLAGS=-fpermissive` затирает пользовательские `CXXFLAGS`, `--vector-size` не валидируется как число, `--name` без санитайза подставляется в путь, нет обработки `--`; сам скрипт не упомянут ни в `docs/`, ни в CI, а `.gitignore:9` добавляет `build-hooks/`, которое в PR ничто не создаёт. Вариант сборки, который никто не собирает, лучше либо подключить к CI-матрице, либо не тащить.
- **G7 (info)** — `memset` в `common/plugin_api_test.cc:14` и `common/plugin_api_fake_engine.cc:100-104` без `<cstring>`: работает только потому, что публичный заголовок включает `<string.h>`. В тесте `StageReport` не клампит `size` (в фикстуре — клампит), мелочь.

## 4. Что проверено и признано корректным

Чтобы не перечитывать заново:

1. **Все 48 полей `stage_report` заполняются, порядок совпадает** с объявлением структуры; `memcpy` ограничен `min(size, sizeof)`; `NULL`-указатель обрабатывается; тест фиксирует совместимость плагина API 9 с движком API 10 и наоборот (`common/plugin_api_test.cc:45-54`).
2. **Merge-путь с выключенными свитчами эквивалентен прежнему:** `PrepareRows()` в ветке без reuse создаёт `k_<n>` теми же двумя statement-ами (`:1415-1428`), `deletes` наполняется в том же месте (`:1345-1350`), `ApplyRows()` выдаёт те же DELETE/INSERT, `MergeStage()` собирает `items` в порядке `std::map` (как раньше цикл по `targets`) и вызывает `ApplyRows`/`ApplyMaterialized` в том же порядке. Различие только в таймерах, `Fetch()` результата DELETE (результат и так материализован: `duckdb_query` → `connection.Query`, `runtime/duckdb_query.cc:202-222`) и переставленной проверке ошибок DELETE/DROP (`:1513-1535`), которая сохраняет прежний приоритет сообщения.
3. **Dedup-перезапись строки** (B8) и **`shared_mutex` в нативном декодере** (C2) — ошибок не нашёл, разбор выше.
4. **Математика `EstimateCopy`** и её тест (E7) — корректны; границы, разложение и монотонность проверены и вручную, и тестом.
5. **Правки документации по тестам** (`CLAUDE.md:57`, `docs/disabled-tests-plan.md:5`: числа 104/24/3) — соответствуют дереву; удаление ссылок на несуществующий design-документ — правильно, но в `docs/architecture.md:64-66` осталось противоречие (A5).
6. **`STANDARD_VECTOR_SIZE`-вариант** передаётся и в ExternalProject DuckDB (`cmake/duckdb.cmake:211-214`), и в компиляцию плагина (`CMakeLists.txt:92-95`) — расхождения ABI между плагином и libduckdb в этой схеме нет (upstream DuckDB действительно читает `-DSTANDARD_VECTOR_SIZE` как CMake-переменную и добавляет в `CMAKE_CXX_FLAGS`).

## 5. Порядок работ (моя рекомендация)

| Приоритет | Что | Почему |
|---|---|---|
| P0 | **E3** (release-note/описание смены поведения vacuum), **A5** (документация про 2.0.1-2/ABI 9 и RPM release) | без этого апгрейд молча меняет политику компакции, а документация противоречит `VERSIONS` |
| P0 | **B2** (сериализация мержа или generation в имени ключевой таблицы) | единственное место, где свитч может испортить данные; до включения `cdc_exp_key_table_reuse` кому-либо |
| P1 | **B4/D5** (счётчики неудавшегося флаша), **B3** (чистка карты генераций), **E2** (`failed` в пустом раунде) | числа, по которым на стенде будут делать выводы о скорости и надёжности |
| P1 | **F1/F2** (тест на apply-путь + прогон `dt_checkpointer_test` в CI), **E4** (широкие VARCHAR при `persisted_rows = 0`) | тест в CI — две строки; E4 — риск переполнения диска в редком, но реальном случае |
| P2 | **B1**, **B5**, **B6**, **B7**, **C3**, **D6**, **D2–D4**, **A1–A3**, **E1** (дорешать: публиковать или убрать), **E5**, **C1**, **G1–G7** | корректность метрик, мёртвый код, мелочи |

Отдельно: **E1** и **C1** — это два места, где PR несёт код без потребителя (статистика vacuum и параллельный мерж). Если их не доводить в этом PR, лучше вырезать: иначе ревью следующего PR будет снова разбирать ~300 строк, которые никто не вызывает.

## Приложение A. Команды и артефакты проверки

```
gh pr view 24 --repo drrtuy/duckdb-engine --json title,state,author,additions,deletions,changedFiles,headRefName,baseRefName,mergeable
gh pr view 24 --repo drrtuy/duckdb-engine --json headRefName,headRefOid,headRepository,headRepositoryOwner,isCrossRepository
gh pr diff 24 --repo drrtuy/duckdb-engine > pr24.diff          # 3145 строк
gh api repos/drrtuy/duckdb-engine/pulls/24/commits
git clone --depth 80 --branch cdc-apply-speed git@github.com:liqlos/duckdb-engine.git   # head этого PR — в форке
```

Полнота `stage_report` (48/48, порядок совпадает):

```python
fields   = re.findall(r"uint64_t\s+(\w+);", struct_body)      # duckdb_plugin_api.h, duckdb_cdc_stage_report
assigned = re.findall(r"report->(\w+)\s*=", fill_body)        # duckdb_plugin_api.cc, FillStageReport
assert fields == assigned                                        # True
```

Тест vacuum (проходит, ничего не требует кроме STL):

```
c++ -std=c++17 -O1 runtime/dt_checkpointer_test.cc -o /tmp/dtck_test && /tmp/dtck_test
# copy estimate and vacuum candidate filter: all checks passed
```

Проверки документации по тестам, которые сошлись:

```
find mysql-test -name "*.test" | wc -l                     # 104
grep -v "^#" mysql-test/duckdb/disabled.def | grep -c .    # 24
grep -l have_debug mysql-test/duckdb/t/*.test              # 5 файлов: 3 включённых + duckdb_kill + закомм. в create_table_column
curl -sL https://raw.githubusercontent.com/duckdb/duckdb/main/CMakeLists.txt | grep -n STANDARD_VECTOR_SIZE   # опция существует
```

Мёртвый код — искал вызовы по всему дереву: `ObserveVacuum`, `VacuumStats`, `vacuum_stats_`, `KeyCount`, `impl_->connection`, `merge_parallel_*`. Нашлись только определения/инкременты, без потребителей (E1, G2, C1).

Правила ревью: PR не менялся, ничего не пушилось и не коммитилось, ветка только читалась; сборка плагина и MTR не запускались (нет MariaDB SDK и времени на DuckDB), поэтому всё, что зависит от рантайма (гонка B2, риск E4, поведение batch-DROP B6), помечено как вывод из кода с указанием, как это воспроизвести.
