# Ревью гигиены коммитов PR #24 (`cdc-apply-speed`)

Предмет: PR [drrtuy/duckdb-engine#24](https://github.com/drrtuy/duckdb-engine/pull/24),
ветка `cdc-apply-speed` (форк `liqlos/duckdb-engine`, head `f32fc83`), база `foundry`
(merge-base `1686116`), 8 коммитов, 24 файла, +2261/−117. Состояние на 2026-12-14 02:30:
`OPEN`, `isDraft: true`, `mergeable: MERGEABLE`, `mergeStateStatus: UNSTABLE`, 9 checks,
из них 2 FAILURE — обе MariaDB 11.4 (`build / deb/tgz - MariaDB 11.4` и
`build / rpm (el10) - MariaDB 11.4`).

Ревью независимое: PR не менялся, ничего не пушилось, не коммитилось и не мержилось.
Источники: `gh pr view 24`, `gh pr diff 24`, `gh api .../pulls/24/commits`; клон
`liqlos/duckdb-engine@cdc-apply-speed`; архив оригинала
`drrtuy/fancy-duckdb-engine@archive/cdc-experiments`; ветка `cdc-apply-speed` в
`raftedproc/dt-plugin` (`engine-release.env`, `release-pair.json`).

## 0. Три расхождения с вводной

1. **PR создан не в сентябре.** По GitHub `createdAt = 2026-12-13T19:10:03Z`,
   `updatedAt` тот же. В репозитории #24 — самый новый PR (2026-12-13), #23 — 2026-12-12,
   #22 — 2026-12-01. На момент проверки PR живёт меньше суток.
2. **Ветки `cdc-apply-speed` в `drrtuy/duckdb-engine` нет.** Она в форке
   `liqlos/duckdb-engine`: `git clone --branch cdc-apply-speed` из drrtuy даёт
   `Remote branch not found`, `gh api repos/drrtuy/duckdb-engine/branches/cdc-apply-speed`
   → 404. Тянуть надо форк или `refs/pull/24/head`.
3. **У всех 8 коммитов одинаковые `author date` и `commit date` — 2026-12-13 18:42:49 +0100.**
   История пересобрана одним проходом непосредственно перед открытием PR: `git log` не даёт
   хронологии работы, а исходные даты живут только в архиве.

## Вердикт

По форме гигиена хорошая: 8 коммитов в conventional-commit стиле, без WIP/fixup,
линейная история, нет merge-коммитов и нет верхнеуровневого коммита, откатывающего
предыдущий; артефактов, бинарников и секретов нет.

Мешает мержу:

1. Сообщения — вложенный changelog на 54 текста и ~44 KB, с 7 ссылками на файлы,
   которых в репозитории нет, устаревшим именем `cdc_native_stage.cc` и API 12,
   которого в PR нет.
2. Четыре сообщения расходятся с диффом: `804140e` (105/81/four против 104/80/three),
   `1431f3e` (гонка, которую сам коммит объявляет недостижимой), `00af3c4`
   (row change/image счётчиков в движке нет), `c5a83d4` (API 10 против API 12).
3. `VERSIONS` = `2.0.1-2` на четырёх коммитах с API 10; `docs/architecture.md`
   на HEAD всё ещё описывает 2.0.1-2/ABI 9. Релизный бамп стоит последним и это не чинит.
4. Три заголовка длиннее 72: 84, 87, 78.
5. Описание PR не сходится с коммитами: 138 против 54 задокументированных; 79/3 против
   104/80/3 в диффе; docs-коммит не упомянут.
6. Docs-коммит `804140e` не по теме PR.

Предложение: **8 → 6 коммитов** в PR, docs — отдельным PR; готовые тексты — в разделе 4.

## 1. Инвентарь

| # | коммит | заголовок | длина | файлов | +/− | сообщение | свёрнуто |
|---|---|---|---|---|---|---|---|
| 1 | `804140e` | docs: fix the debug-test count and drop a link to a missing design page | 71 | 3 | +4/−4 | 1.6 KB | 2 |
| 2 | `6b1d5c3` | fix(engine): size the vacuum copy from the live rows that are persisted | 71 | 4 | +847/−31 | 11.0 KB | 9 |
| 3 | `1431f3e` | fix(engine): serialize the native decoder state | 47 | 1 | +12/−0 | 2.0 KB | 2 |
| 4 | `00af3c4` | feat(engine): report the stage flush and merge to the CDC plugin, plugin API 9 -> 10 | **84** | 9 | +258/−11 | 5.7 KB | 4 |
| 5 | `b45c238` | feat(engine): per-table merge dispatch for test builds, and merge path and CPU counters | **87** | 4 | +187/−38 | 3.8 KB | 7 |
| 6 | `c5a83d4` | feat(engine): merge-path speed experiments behind switches, all off by default | **78** | 10 | +874/−37 | 18.2 KB | 28 |
| 7 | `967943a` | build: optional DuckDB vector-size variant | 42 | 3 | +83/−0 | 1.4 KB | 2 |
| 8 | `f32fc83` | chore: release 2.0.1-3 for plugin API 10 | 40 | 2 | +2/−2 | 0.3 KB | 0 |

Сумма по коммитам +2267/−123 больше итогового диффа (+2261/−117) на 6/6 строк — это
переписывание строк между коммитами (см. 2.2).

### 1.1. Что с сообщениями

Формально всё хорошо: 8/8 в conventional-commit стиле (`docs:`, `fix(engine):`,
`feat(engine):`, `build:`, `chore:`), ни одного WIP/fixup/squash!, ни одного сообщения
вида «fix»/«update»/«asdf» (у всех есть область и тело),
ни одного merge-коммита, линейная история (`git rev-list --merges` = 0, ahead 8 / behind 0).
Сообщения не пустые: самое короткое — 272 байта (релизное), у остальных есть тело.
Автор у всех — `Aleksei Bukhalov <33004359+liqlos@users.noreply.github.com>`, трейлеров
(`Signed-off-by`, `Co-authored-by`) нет; подписей нет (`%G?` = `N`).

Проблемы:

1. **Три заголовка длиннее 72**: 84 (`00af3c4`), 87 (`b45c238`), 78 (`c5a83d4`).
2. **Сообщения — это вложенный changelog, а не описание изменения.** В них 54 текста
   исходных коммитов (2/9/2/4/7/28/2/0), всего ~44 KB; максимум 773 символа в строке
   (`c5a83d4`), у `6b1d5c3` 112 строк длиннее 72. Читатель не видит дифф за текстом;
   для мержа это сообщение на 18 KB про 874 добавленные строки.
3. **Вложенные тексты ссылаются на файлы, которых в этом репозитории нет.** В `00af3c4`
   7 из 9 путей отсутствуют: `cdc/applier.cc`, `cdc/plugin.cc`, `cdc/events.cc`,
   `cdc/row_counts_test.cc`, `cdc/metrics_test.cc`, `./tools/gate.sh`,
   `runtime/cdc_native_stage.cc`. В `1431f3e` — `runtime/cdc_native_stage.cc`: файл
   в базовом коммите `1686116` переименован в `runtime/dt_native_stage.cc`. Это следствие
   склейки двух репозиториев (движок + плагин) и переименования в базе; проверяющий
   не может сходить по этим путям.
4. **Четыре сообщения расходятся с собственным диффом** (таблица 1.2).

### 1.2. Расхождения «сообщение против диффа»

| коммит | сообщение утверждает | в диффе |
|---|---|---|
| `804140e` | «105 `*.test` files», «81 enabled», «four enabled tests are skipped» (`create_table_column`, `create_table_column_timestamp`, `create_table_constraint`, `cross_engine_scan_error`) | 104 `*.test`, 24 в `disabled.def` → 80 enabled, три debug-only теста; `create_table_column` исключён (его include закомментирован). Сам же вложенный текст ниже говорит «three of the enabled ones» — 4 и 3 в одном сообщении |
| `1431f3e` | «Two threads inside `std::map` without a lock is a data race on the tree»; `Prepare()` пересекается с `Inject()`, `Describe()` пишет `meta` во время батча | Вложенный `b965de7` в том же сообщении: «Neither is reachable today», `ApplyStaged()` сначала делает `FinishInject()`; комментарий в коде на HEAD: «nothing races here … the members are protected rather than left to that discipline». Гонка не воспроизведена, TSan не запускался; это защитный лок, а не фикс |
| `00af3c4` | «flush and merge timers, **row change, image** and staged-row counters»; правки в `cdc/applier.cc`, `cdc/plugin.cc`, `cdc/events.cc` и тестах плагина | В структуре `duckdb_cdc_stage_report` на этом коммите 11 полей `uint64_t`: `flush_only_us`, `merge_us`, `last_*`, `stage_rows`, `rows_deleted`, `rows_inserted`, `rows_deleted_unknown`, `flush_keys`, `flush_keys_total`, `flush_stage_rows`. Счётчиков row change/image в движке нет — это статусы плагина в другом репозитории. 7 путей из сообщения отсутствуют |
| `c5a83d4` | «The stage report grows inside API 10» | Вложенный `cbaf38b` в том же сообщении: «the plugin API moves to version **12** for the two new report fields». Фактический API на HEAD — 10, версии 12 в PR нет |

Плюс отдельно: `f32fc83` («release 2.0.1-3 для plugin API 10») стоит последним, а до него
четыре коммита (`00af3c4`, `b45c238`, `c5a83d4`, `967943a`) несут `DUCKDB_PLUGIN_API_VERSION 10`
при `VERSIONS = 2.0.1-2`. `docs/architecture.md:63-66` на HEAD всё ещё говорит «release is
`2.0.1-2`, with ABI 9 … needs a new release version», хотя `VERSIONS:1` уже `2.0.1-3`,
а `CLAUDE.md:131` уже обновлён релизным коммитом. Формально API-контракт на каждом коммите
не сходится: тег `;duckdb-api=10` есть, а релизного номера под него нет 4 коммита из 8.

### 1.3. Авторство

Верхние 8 коммитов — один автор. Среди 54 свёрнутых: 35 `liqlos`, 12 `Leeklass`,
2 `cdc-tracing` (у всех троих один и тот же GitHub noreply-адрес), 5 —
`fde <fde@homelab.local>`; все 5 попали в `b45c238`, `Co-authored-by` в нём нет.
Если `fde` — другой человек, авторство потеряно; если это локальная конфигурация того же
автора, ок, но локальный адрес остался в архиве (в самом PR его нет).

## 2. Логическая структура

### 2.1. Пересечения по файлам

| файл | коммиты |
|---|---|
| `runtime/delta_appender.cc` | `00af3c4`, `b45c238`, `c5a83d4` |
| `duckdb_plugin_api.h` | `00af3c4`, `b45c238`, `c5a83d4` |
| `duckdb_plugin_api.cc` | `00af3c4`, `b45c238`, `c5a83d4` |
| `runtime/duckdb_context.h` | `00af3c4`, `b45c238`, `c5a83d4` |
| `runtime/dt_native_stage.cc` | `1431f3e`, `00af3c4`, `c5a83d4` |
| `CLAUDE.md` | `804140e`, `f32fc83` |
| `runtime/CMakeLists.txt` | `6b1d5c3`, `c5a83d4` |

`duckdb_cdc_stage_report` растёт в трёх коммитах подряд: 11 полей в `00af3c4`, +6 в
`b45c238`, +31 в `c5a83d4` (48 на HEAD). ABI-изменение нельзя оценить в одном месте:
рецензент видит три разных среза одной структуры. Это главный кандидат на сквош, но не
все три в один: получится ~1300 строк и 48 полей в одном коммите.

### 2.2. Откаты и переделки

На верхнем уровне откатывающих коммитов нет: скрипт, который ищет удалённые строки,
ранее добавленные внутри PR, находит всего 11 строк (7 в `b45c238`/`delta_appender.cc`,
3 в `c5a83d4`/`delta_appender.cc`, 1 в `c5a83d4`/`dt_native_stage.cc`) — это переделка
одного и того же места, а не revert.

Откаты есть **внутри** вложенных текстов (они уже свёрнуты в один верхний коммит):

- прямой revert: `0fa4eac` «release the winner map when the merge stops reading it» →
  `988fc2e` «keep the winner map between merges» (снимает две строки, включая
  `winners= WinnerMap{}`); оба текста остались в сообщении `c5a83d4`;
- add/remove/add: `226d013` (распараллелить merge) → `ae31dea` (убрать, «3.6 times slower»)
  → `42e81e4` (вернуть, off by default) → `85520ef`/`cabc703` (спрятать в test hooks) —
  всё в `b45c238`;
- цепочка из 9 исправлений одной оценки в `6b1d5c3`: `77e18bb` → `c250f69` → `ba90bac` →
  `3dfaaf5` → `f660abd` → `bf21d61` → `20eaece` → `e720f3d` → `96a7cae`;
- `0587c84` (вариант vector size) → `67706f6` (движок компилировался с дефолтным размером) —
  в `967943a`.

Это честная история попыток, но для merge-коммита она не нужна: она объясняет, почему
сообщения такие длинные, и почему в них остались числа, которые уже неверны.
Переписывать её не надо — она есть в `archive/cdc-experiments`; в PR нужен короткий
итог «что и зачем».

### 2.3. Тесты по коммитам

| коммит | тесты в диффе |
|---|---|
| `804140e` | нет (docs) |
| `6b1d5c3` | `runtime/dt_checkpointer_test.cc` (+391), CMake-цель |
| `1431f3e` | нет; TSan в сообщении признан отсутствующим |
| `00af3c4` | `common/plugin_api_test.cc` (+11): NULL `stage_report`, отказ API 9, fake engine |
| `b45c238` | нет; `DUCKDB_CDC_MERGE_WORKERS` во всём репозитории не выставляет ни один тест — путь живёт только в коде |
| `c5a83d4` | нет; 874 строки, 9 sysvar, проверка — внешняя матрица |
| `967943a` | нет |
| `f32fc83` | нет (версия) |

`c5a83d4` и `b45c238` — самые большие коммиты и оба без тестов в этом репозитории.
Для экспериментов, которые «all off by default», это допустимо, но в сообщении стоит
прямо сказать, где они проверяются (это уже сделано в `c5a83d4`: «validated by the external
matrix»; в `b45c238` сказано про сценарии dt-plugin — но их в PR нет).

## 3. План сквоша

Цель: 6 коммитов в PR (+1 docs отдельным PR). Ничего не теряем по содержанию, кроме
дублирующих changelog-текстов; провенанс остаётся одной строкой со ссылкой на архив.

| текущий | заголовок | действие | итоговый |
|---|---|---|---|
| `804140e` | docs: fix the debug-test count… | **вынести в отдельный PR** (не по теме), числа исправить | — |
| `6b1d5c3` | fix(engine): size the vacuum copy… | **оставить, переписать** сообщение | 1 |
| `1431f3e` | fix(engine): serialize the native decoder state | **оставить, переписать** (или удалить, если защитный лок не нужен) | 2 |
| `00af3c4` | feat(engine): report the stage flush and merge… | **переписать + влить `f32fc83`**, добавить правку `docs/architecture.md`, убрать `.gitignore` | 3 |
| `b45c238` | feat(engine): per-table merge dispatch… | **оставить, переписать**; сюда перенести `.gitignore` (build-hooks) | 4 |
| `c5a83d4` | feat(engine): merge-path speed experiments… | **оставить, переписать** (сократить, убрать API 12) | 5 |
| `967943a` | build: optional DuckDB vector-size variant | **оставить** (сообщение можно не трогать) | 6 |
| `f32fc83` | chore: release 2.0.1-3… | **сквош в `00af3c4`** | → 3 |

### 3.1. Итоговые коммиты и файлы

**1. `fix(engine): size the vacuum copy from the live persisted rows`**
`runtime/CMakeLists.txt`, `runtime/dt_checkpointer.cc`, `runtime/dt_checkpointer.h`,
`runtime/dt_checkpointer_test.cc`.

**2. `fix(engine): guard the native stage maps with a shared_mutex`**
`runtime/dt_native_stage.cc`.

**3. `feat(engine): stage report for the CDC plugin, plugin API 10`**
`CLAUDE.md`, `VERSIONS`, `docs/architecture.md`, `common/plugin_api_fake_engine.cc`,
`common/plugin_api_test.cc`, `duckdb_plugin_api.cc`, `duckdb_plugin_api.h`,
`runtime/delta_appender.cc`, `runtime/dt_native_stage.cc`, `runtime/duckdb_context.h`.

**4. `feat(engine): merge-path counters and test-build dispatch`**
`.gitignore`, `duckdb_plugin_api.cc`, `duckdb_plugin_api.h`, `runtime/delta_appender.cc`,
`runtime/duckdb_context.h`.

**5. `feat(engine): merge-path experiments behind cdc_exp_* switches`**
`duckdb_plugin_api.cc`, `duckdb_plugin_api.h`, `ha_duckdb.cc`, `runtime/CMakeLists.txt`,
`runtime/delta_appender.cc`, `runtime/dt_experiments.cc`, `runtime/dt_experiments.h`,
`runtime/dt_native_stage.cc`, `runtime/dt_stage_rows.h`, `runtime/duckdb_context.h`.

**6. `build: optional DuckDB vector-size variant`**
`CMakeLists.txt`, `cmake/duckdb.cmake`, `tools/build-duckdb-variant.sh`.

**Отдельный PR (docs):** `CLAUDE.md`, `docs/disabled-tests-plan.md`,
`docs/mariadb-duckdb-incompatibilities.md`.

### 3.2. Механика

1. Сначала вынести docs-коммит на отдельную ветку: `git branch docs-mtr-counts 804140e`
   (открыть отдельный PR). Затем интерактивный rebase от `1686116`: `pick 6b1d5c3` (reword), `pick 1431f3e` (reword),
   `pick 00af3c4` (edit: влить `f32fc83`, поправить `VERSIONS`, `CLAUDE.md`,
   `docs/architecture.md`), `pick b45c238` (reword, перенести `.gitignore`),
   `pick c5a83d4` (reword), `pick 967943a`, `fixup f32fc83`, `drop 804140e`.
2. В коммите 3 поправить `docs/architecture.md:63-66`: сейчас там «release is `2.0.1-2`,
   with ABI 9 … branch raises the ABI to 10 … needs a new release version»; должно быть
   «release `2.0.1-3`, ABI 10 (`;duckdb-api=10`, adding `stage_report`)», как в `VERSIONS`
   и `CLAUDE.md:131`.
3. В сообщениях удалить блоки «Folded from these commits…»: готовые тексты в разделе 4
   уже содержат одну строку провенанса. Если хочется сохранить 54 текста для аудита —
   вынести их в docs/ или в описание PR, но не в сообщения коммитов.
4. Обновить описание PR (см. раздел 6): 54 вместо 138, 104/80/3 вместо 79/3, упомянуть
   docs-коммит или его отсутствие, указать, что dispatch/эксперименты проверяются в dt-plugin.
5. Force-push в форк. Ветка в `drrtuy/duckdb-engine` не лежит, так что PR просто покажет
   force-push; ссылки на старые SHA в обсуждении станут неактуальными.

### 3.3. Альтернатива на 5 коммитов

Если ревью хочет меньше коммитов: влить `b45c238` в `00af3c4` (тогда report + counters +
dispatch в одном, ~450 строк) или в `c5a83d4` (тогда «merge-path experiments and the
test-build dispatch» — один коммит на ~1050 строк). Первый вариант логичнее по смыслу
(всё про отчёт), второй — по теме (всё про merge, всё off/test-only). Рекомендация — 6
коммитов: dispatch меняет границу транзакции flush и заслуживает отдельного взгляда.

## 4. Готовые сообщения

### 4.1. Коммит 1 — vacuum

`fix(engine): size the vacuum copy from the live persisted rows` (62)

```text
The compaction copy estimate no longer borrows the WAL threshold. A
table with no persisted block is charged the declared width of its
columns per live row; a table with blocks is scaled by the live share of
its rows, and the rows that are committed but still outside the blocks
are charged the declared width, bounded by the segments
pragma_storage_info reports without a block. The candidate filter
compares duckdb_cdc_vacuum_max_table_rows with the live rows, not the
stored ones, so a table with a deep dead history stays a candidate. An
unreadable column list, block size or block count is an error, not a
cheap table.

Why: the old figure came from a WAL threshold (64 GiB of WAL demanded
128 GiB free, so the table was never compacted) and then from stored
rows (which refused exactly the churned tables compaction exists for).
The width query is scoped to current_database(), and the 4096-byte cap
is gone because the cap threw away widths that are known exactly.

Tests: runtime/dt_checkpointer_test.cc covers EstimateCopy(),
DecideVacuumCandidate() and DecideVacuumAffordable() over the
(persisted, deleted, inserted, live) matrix, monotonicity, and the five
skip reasons.

Folded from 9 commits of cdc-experiments; the originals, including
reverted attempts and their reasons, are on archive/cdc-experiments in
drrtuy/fancy-duckdb-engine.
```

### 4.2. Коммит 2 — decoder lock

`fix(engine): guard the native stage maps with a shared_mutex` (60)

```text
NativeBatch::Impl keeps the table metadata, the prepared plans and the
checksum flag in plain members, and Inject() runs on several workers.
Readers now take a shared lock; Describe(), Forget() and Prepare() take
it exclusively.

This is a defensive lock, not a reproduced race. Today every write stays
on the applier thread and ApplyStaged() joins the inject workers before
the only Prepare() call, so Prepare() does not overlap Inject() and
Describe() does not run while a batch is applied. The invariant that
keeps the writers apart is not written down anywhere, and a
ThreadSanitizer run is still missing.

Folded from 2 commits of cdc-experiments; the originals, including
reverted attempts and their reasons, are on archive/cdc-experiments in
drrtuy/fancy-duckdb-engine.
```

### 4.3. Коммит 3 — stage report + release

`feat(engine): stage report for the CDC plugin, plugin API 10` (60)

```text
stage_report() is appended to duckdb_engine_api_v1: flush-only and merge
timers, stage rows, target rows deleted and inserted,
deletion-count-unknown merges, and the flush key gauges. The plugin
cannot time these itself: flush_appenders() runs flush_all and
CdcStage::Merge() inside the COMMIT, and the plugin owns neither call,
so the engine reports both halves and the plugin subtracts them from its
own COMMIT.

The call takes the caller's block size and writes at most that many
bytes, so an engine and a plugin built from different points of the
branch cannot write past each other's report. A NULL stage_report still
attaches and reports nothing.

The structure grew, so the API version and tag move 9 -> 10 and VERSIONS
to 2.0.1-3: a plugin built against 2.0.1-2/API 9 must not attach, and
this build must not carry the release number of API 9.
docs/architecture.md says the same mapping. common/plugin_api_test.cc
checks the NULL field and the API 9 refusal; the fake engine fills the
field like every other one.

Cost: two clock readings per flush_all and per Merge; no clock and no
counter on the row path.

Folded from 4 commits of cdc-experiments; the originals, including
reverted attempts and their reasons, are on archive/cdc-experiments in
drrtuy/fancy-duckdb-engine.
```

### 4.4. Коммит 4 — counters + dispatch

`feat(engine): merge-path counters and test-build dispatch` (57)

```text
The per-table merge is extracted from the flush, and
DUCKDB_CDC_MERGE_WORKERS can spread its tables over connections in
DUCKDB_CDC_TEST_HOOKS builds (default 1). Product builds always merge on
one connection: spreading the writes of one flush over connections
breaks the single transaction (a table commits separately from the
position update), and it measured slower too, 191.6 ms per flush against
53.1 over three interleaved pairs.

The stage report grows merge_rows_targets and merge_table_targets (which
path a flush took), merge_parallel_runs/_tables, and merge_cpu_us /
last_merge_cpu_us, the processor time around the merge: 45.7 ms of CPU
inside 91.5 ms of wall at load 47.8, which says the merge is work rather
than waiting.

No test in this repository sets DUCKDB_CDC_MERGE_WORKERS; the staged
scenarios in the dt-plugin branch exercise the test-hook path.

Folded from 7 commits of cdc-experiments; the originals, including
reverted attempts and their reasons, are on archive/cdc-experiments in
drrtuy/fancy-duckdb-engine.
```

### 4.5. Коммит 5 — эксперименты

`feat(engine): merge-path experiments behind cdc_exp_* switches` (62)

```text
Nine sysvars, all inactive by default: cdc_exp_key_table_reuse
(+_limit), cdc_exp_sort_keys, cdc_exp_dedup_map, cdc_exp_key_arena,
cdc_exp_int_key (read-only, settled at startup), cdc_exp_dedup_batch,
cdc_exp_chunk_rows and cdc_exp_stage_clear_batch. The settings and their
readers live in runtime/dt_experiments.cc, so duckdb_runtime does not
depend on ha_duckdb.cc; the merge reads the settings directly, which is
what makes a command-line value visible to the first merge (a
callback-fed atomic copy was still at its default there). Each mechanism
has a counter in the stage report and in Duckdb_cdc_stage_experiments,
so a run can prove the path ran. With every switch off the merge is the
code of the previous commit.

The report grows inside API 10, so build the engine and the plugin from
the same tip. The mechanisms are validated by the external matrix; this
commit adds no unit test.

Folded from 28 commits of cdc-experiments; the originals, including
reverted attempts and their reasons, are on archive/cdc-experiments in
drrtuy/fancy-duckdb-engine.
```

### 4.6. Коммит 6 — vector-size variant

`build: optional DuckDB vector-size variant` (42)

```text
With DUCKDB_EXPERIMENT_VECTOR_SIZE set, CMake forwards
STANDARD_VECTOR_SIZE to the DuckDB ExternalProject and defines it for
the engine build as well: passing it to DuckDB alone gave an engine
compiled for the default width, a mismatch that does not fail at link
time. tools/build-duckdb-variant.sh configures such a build into an
output directory of its own and prints the engine module path; the
default build, the pinned DuckDB checkout and the default data directory
are untouched. A variant needs its own data directory, because a module
built against a different DuckDB is not a drop-in replacement for the
files of the default build.

Folded from 2 commits of cdc-experiments; the originals, including
reverted attempts and their reasons, are on archive/cdc-experiments in
drrtuy/fancy-duckdb-engine.
```

### 4.7. Отдельный PR — docs

`docs: correct the MTR counts and drop a dead design link` (56)

```text
CLAUDE.md said one test requires a debug build. The suite now holds 104
*.test files, 24 of them in disabled.def, and three enabled tests
include have_debug.inc and are skipped on a RelWithDebInfo server:
create_table_column_timestamp, create_table_constraint and
cross_engine_scan_error. The two other users of have_debug.inc are
duckdb_kill (disabled) and the commented-out include in
create_table_column, so they do not add to the count. The 57-run figure
from 2026-11-10 is labelled historic.

Three pages pointed at docs/mariadb-peg-dialect-migration-design.md for
scope, parser-count evidence, measurements and open release gates. The
file is not in the repository and does not appear in its history, so the
pages now say that the measurements and the gates are not written up
here.

Files: CLAUDE.md, docs/disabled-tests-plan.md,
docs/mariadb-duckdb-incompatibilities.md.
```

## 5. Артефакты, бинарники, секреты

**Чисто.** Проверено:

- 24 изменённых пути, все текстовые; `git diff --numstat` не содержит `-` (признак
  бинарника); нет ни одного `.so/.o/.a/.zip/.tar/.db/.duckdb/.parquet/.env/.pem/.key`,
  `build/`, `__pycache__`, `.DS_Store`, `*.orig/rej/bak`;
- добавлены только 4 файла: `runtime/dt_checkpointer_test.cc` (текст),
  `runtime/dt_experiments.cc`, `runtime/dt_experiments.h`, `tools/build-duckdb-variant.sh`
  (100755);
- самый большой blob в диапазоне — 72,629 байт (изменённый существующий файл), новых
  больших файлов нет;
- в 2261 добавленной строке нет совпадений с AWS/GitHub/private-key/Slack/OpenAI
  шаблонами, нет `password=`, `token=`, `api_key=`, нет высокоэнтропийных строк >32
  символов; в текстах сообщений нет `/git/`, `homelab`, `fde@`;
- `.gitignore` добавляет `build-hooks/` — это каталог локальной сборки с test hooks, не
  артефакт; правило уместнее в коммите 4 (test hooks), чем в API-коммите;
- в `tools/build-duckdb-variant.sh` дефолт `/data/cdc-variants/NAME` — единственный
  абсолютный путь, он документирован и не секрет;
- локальный адрес `fde@homelab.local` есть только в архиве (автор 5 свёрнутых коммитов),
  в метаданных PR — noreply-адрес.

## 6. Описание PR против коммитов

Описание (1.4 KB) в целом покрывает верхний уровень:

| пункт описания | коммиты | вердикт |
|---|---|---|
| stage report, API 9 → 10, `VERSIONS` 2.0.1-3 | `00af3c4` + `f32fc83` | да |
| «Two fixes: vacuum copy sizing, and serialized native decoder state» | `6b1d5c3`, `1431f3e` | да, но формулировка про гонку неверна (1.2) |
| эксперименты `duckdb_cdc_exp_*`, всё off, multi-connection только в test hooks | `c5a83d4`, `b45c238` | да |
| optional vector-size variant | `967943a` | да |
| «The original 138 commits were squashed into these few» | 54 текста в сообщениях | **нет** |
| «Each commit message lists the texts of the commits it folds» | 7 из 8 | почти: у `f32fc83` текстов нет |
| «MTR (79 pass, 3 debug-only skipped)» | docs говорят 104/80/3 | **нет** |
| «Left as a draft until performance is rechecked» | `isDraft` | да |
| plugin часть на `cdc-apply-speed` в `raftedproc/dt-plugin` | ветка есть, `ENGINE_VERSION=2.0.1-3` | да |

Детали расхождений:

1. **138 против 54.** В сообщениях задокументировано 54 исходных коммита (2+9+2+4+7+28+2+0),
   все 54 SHA находятся в `archive/cdc-experiments`. В архиве от merge-base `d10f94a` до
   tip — 192 коммита; 138 из них не названы ни в одном сообщении. Число 138 в описании
   совпадает ровно с 192 − 54, то есть с числом **не**задокументированных коммитов; как
   «original 138 commits squashed» оно не сходится ни с 192, ни с 54. Нужно либо назвать
   базу и дать точное число, либо написать «54 коммита свёрнуты, 138 — работа плагина/стенда,
   которая в этот PR не входит» (среди 138: 44 только `cdc/`, 24 только `docs/`, 24 только
   `mysql-test/`, 12 смешанных, 34 задевают engine-пути — часть из них уже в foundry под
   другими SHA).
2. **79/3 против 104/80/3.** В диффе ветки 104 `*.test`, 24 в `disabled.def` (80 включённых)
   и 3 debug-only; так написано и в `804140e`/`CLAUDE.md`. Числа «79 pass, 3 debug-only,
   24 disabled» лежат в `release-pair.json` ветки плагина — но там `release: 2.0.1-2`,
   `abi: 9`, то есть это проверка предыдущей пары, а не этого движка. Описание стоит либо
   пересчитать на 2.0.1-3/API 10, либо явно пометить, откуда цифры.
3. **Docs-коммит не упомянут.** `804140e` меняет `CLAUDE.md` и две docs-страницы, не
   относится к CDC apply speed и не назван в описании. Это отдельный PR (или отдельный
   абзац описания).
4. **`docs/architecture.md` устарел на HEAD.** Строки 63-66 всё ещё описывают 2.0.1-2/ABI 9
   как текущий релиз и «branch raises ABI to 10 … needs a new release version», хотя
   `VERSIONS` уже 2.0.1-3. Релизный коммит поправил `CLAUDE.md:131`, но не architecture.md.
5. **«API contract on every commit»** не проверяемо статически и косвенно противоречит
   четырём коммитам с API 10 и версией 2.0.1-2; CI-джоба `api-contract` гоняется на head,
   а не на каждом коммите.
6. **`release-pair.json` плагина** (не дефект этого PR, но контекст): на ветке
   `cdc-apply-speed` он всё ещё `2.0.1-2`/`abi 9`, хотя `engine-release.env` уже
   `ENGINE_VERSION=2.0.1-3`. Если пара собирается этим PR, запись нужно обновить в
   plugin-репозитории, иначе релизный аудит увидит старую пару.

## 7. Что проверено

- `gh pr view 24 --json ...`: 8 коммитов, 24 файла, +2261/−117, draft, mergeable, checks;
  `gh pr list --state all`: #24 создан 2026-12-13, ветки в drrtuy нет;
- `gh api repos/drrtuy/duckdb-engine/pulls/24`: head repo `liqlos/duckdb-engine`, head SHA
  `f32fc83`, base `foundry`; `branches/cdc-apply-speed` в drrtuy → 404; в форке → `f32fc83`;
- клон `liqlos/duckdb-engine@cdc-apply-speed`: merge-base с `upstream/foundry` = `1686116`,
  `git rev-list --merges` = 0, ahead 8 / behind 0; все 8 `author/committer date` совпадают;
- по коммитам: `git show --numstat`, `--name-only`, `git diff --check`, размеры сообщений,
  длины строк, `%G?`, `%(trailers)`, `git show <c>:VERSIONS` и номер API;
- пересечения и churn: скрипт по `git show --unified=0` (11 удалённых строк, добавленных
  ранее внутри PR);
- архив: клон `drrtuy/fancy-duckdb-engine@archive/cdc-experiments`, merge-base с foundry
  = `d10f94a`, 192 коммита, 54 folded SHA найдены все, авторство 35/12/5/2, категории 44/24/24/12/34;
- артефакты/секреты: `git diff --numstat` (нет бинарников), размеры blob, regex-скан
  2261 добавленной строки, high-entropy скан, список добавленных файлов, режимы;
- docs: `git ls-tree` — 104 `*.test`, 24 строки в `disabled.def`; `CLAUDE.md`,
  `docs/disabled-tests-plan.md`, `docs/architecture.md` на HEAD;
- плагин: `engine-release.env` и `release-pair.json` ветки `cdc-apply-speed`.

Ограничения: сборка и тесты не запускались (стенд и нагрузка — вне объёма этого ревью),
TSan не запускался; сравнение содержимого архива с PR частичное (blobless-клон отдавал
не все blob по запросу), поэтому выводы о полноте переноса кода не делаются — только о
текстах и метаданных.

## 8. Рекомендации

**P0 (до ревью):**

1. Переписать сообщения `804140e`, `1431f3e`, `00af3c4`, `c5a83d4` по текстам из раздела 4
   (числа, пути, API 12, гонка).
2. Влить `f32fc83` в `00af3c4` и поправить `docs/architecture.md` — иначе 4 коммита с
   API 10 и версией 2.0.1-2.
3. Исправить описание PR: 54/192 вместо 138; 104/80/3 вместо 79/3; назвать docs-коммит
   или вынести его.

**P1:**

4. Сократить заголовки `00af3c4`/`b45c238`/`c5a83d4` до ≤72.
5. Заменить 54 вложенных текста одной строкой провенанса; детали оставить в архиве.
6. Вынести `804140e` в отдельный PR.
7. Перенести `.gitignore` (build-hooks) в коммит 4.

**P2:**

8. Проверить, нужен ли `b45c238` с test-hook dispatch в product-репозитории: ни один тест
   здесь не выставляет `DUCKDB_CDC_MERGE_WORKERS`; если оставляем — добавить сценарий или
   сослаться на dt-plugin в сообщении.
9. Добавить `Co-authored-by` для `fde`, если это отдельный человек.
10. Указать в сообщении `c5a83d4` (874 строки), что это самый крупный коммит без
    unit-теста, и где он проверяется.

---

Отчёт подготовлен 2026-12-14, база сравнения — `f32fc83` (head PR) и `1686116` (foundry).
PR не изменялся; все команды — только чтение.