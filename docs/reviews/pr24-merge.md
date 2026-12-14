# PR #24 `cdc-apply-speed` → `foundry`: готовность к мержу и совместимость

Предмет: [drrtuy/duckdb-engine#24](https://github.com/drrtuy/duckdb-engine/pull/24), ветка
`liqlos:cdc-apply-speed`, база `foundry`. Проверка 2026-12-14, только чтение: PR не менялся,
ничего не пушилось и не коммитилось, живой стенд не поднимался. Все ссылки на код даны на
голову PR `f32fc83` и базу `16861160`.

## 0. Поправки к вводным задания

Часть исходных данных не совпадает с фактическим состоянием репозитория — это важно, потому что
от неё зависят выводы о базе и об API.

| В задании | Фактически | Доказательство |
|---|---|---|
| Репозиторий приватный | **Публичный** | `gh repo view drrtuy/duckdb-engine` → `"visibility":"PUBLIC"` |
| PR открыт с сентября | Создан **2026-12-13 19:10:03Z**, вчера; всё ещё **draft** | `pulls/24`: `createdAt 2026-12-13T19:10:03Z`, `draft:true` |
| База — `master` | База — **`foundry`**, дефолтная ветка репозитория | `pulls/24`: `baseRefName:"foundry"`, `baseRefOid 16861160`; `branches/foundry` — default |
| В main «API 8» | В `main`/`master` **вообще нет** `duckdb_plugin_api.h` и символа `DUCKDB_PLUGIN_API_VERSION` | `git grep DUCKDB_PLUGIN_API_VERSION origin/main origin/master` — пусто; `git ls-tree -r origin/main` — файла нет |
| API 10, версия 2.0.1-3 | **Верно** | `VERSIONS` на голове PR: `2.0.1-3`; `duckdb_plugin_api.h:8`: `10U` |

Почему PR выглядит «старым»: работа действительно начата раньше (в `drrtuy/fancy-duckdb-engine`,
ветка `cdc-experiments`, 138 исходных коммитов), но в публичный репозиторий она сведена в PR #24
только 2026-12-13. Все 8 коммитов PR имеют одинаковый авторский штамп `2026-12-13 17:42:49Z` —
это переписанная/сведённая история, а не восьмимесячное ревью.

## TL;DR

**К мержу не готов.** Код merger-able и конфликтов нет, но: (1) CI красный — сборка под
MariaDB 11.4 падает на компиляции из-за нового `#include` в PR; (2) PR — draft, и автор сам
держит его в draft до «performance rechecked»; (3) документация в PR противоречит сама себе по версии и
ABI; (4) выпуск `v2.0.1-3`, на который уже ссылается `dt-plugin`, нельзя создать без
согласования версии сервера (13.2.2 не существует, CI собирает 13.2.1) — иначе парный плагин
упрётся в 404. Разрыв API 9→10 реален, но затрагивает только веточные сборки: ни один релиз
API 9 не выпускался.

## Вердикты по пунктам задания

| # | Вопрос | Вердикт | Severity |
|---|---|---|---|
| 1 | База, дивергенция, конфликты | База — tip `foundry`, PR впереди на 8 коммитов и позади на 0; конфликтов нет. `master` — мёртвая ветка (215 коммитов позади foundry), к PR отношения не имеет | — |
| 2 | Совместимость plugin API | Жёсткий разрыв 9→10: точное сравнение версии+тега+ABI, старый плагин к новому движку не подключается (и наоборот). Ломает только dev-пары, не релизы. | major (контролируемый) |
| 3 | Сборка, зависимости, MariaDB | 12.3 и 13.2 — зелёные (сборка, пакеты, MTR 79+3). **11.4 — красный** (обе задачи): регрессия PR, лечится одной строкой. | **blocker** |
| 4 | Документация в PR | Коммит-сообщения и PR body хороши для ревью; документация в дереве противоречива (2.0.1-2/ABI 9 vs 2.0.1-3/API 10), новые ручки не описаны. | major |
| 5 | Риски, feature flag, миграция | Миграции данных нет; эксперименты за флагами, все off; главный риск — выпуск/связка с `dt-plugin` и сборка 11.4 | major |
| 6 | Вердикт | **Нужны правки** (P1×3, P2×3, P3×6) | — |

## 1. База, дивергенция, конфликты

### 1.1. Что именно мержится

| Параметр | Значение |
|---|---|
| PR | #24, OPEN, **draft**, без ревью и без запрошенных ревьюеров |
| База | `foundry` @ `16861160` (`docs: record the independently reproduced fiber unit baseline failure`, 2026-12-13 07:41:46Z) |
| Голова | `liqlos:cdc-apply-speed` @ `f32fc83` (`chore: release 2.0.1-3 for plugin API 10`, 2026-12-13 18:42:49+01:00) |
| Merge-base | `16861160` — ровно tip базы |
| Дивергенция | ahead 8 / behind 0 |
| Объём | 24 файла, +2261 / −117 |
| GitHub | `mergeable: MERGEABLE`, `mergeStateStatus: UNSTABLE` (2 упавшие проверки), `reviewDecision:` пусто |
| Защита ветки | `branches/foundry` → `protected:false` (required checks/ревью не настроены; 404 на protection API — защиты нет) |

Ветка `cdc-apply-speed` есть только в форке `liqlos/duckdb-engine` (`f32fc83`); в базовом
`drrtuy/duckdb-engine` такой ветки нет — после мержа чистить нужно форк.

### 1.2. Насколько ушёл master (и main)

| Ветка | Tip | Дата | Отношение к PR |
|---|---|---|---|
| `master` | `7f163430` | **2026-04-01** | Полностью в истории головы PR: 223 коммита позади головы, 0 впереди. Формально merge был бы fast-forward на 223 коммита — то есть PR в master не мержится как PR |
| `main` | `0cca5c02` | 2026-11-18 | diverged: голова PR впереди main на 42 и позади на 2; у main два своих коммита — `Align plugin version with DuckDB upstream` (VERSIONS) и `single VERSION file` (VERSIONS/CMakeLists/ha_duckdb) |
| `foundry` | `16861160` | **2026-12-13** | Активная ветка; foundry на 215 коммитов впереди master и на 34 впереди main (2 позади) |

Релизы цепляются к foundry: `v2.0.1` (2026-12-02, `target_commitish: foundry`), `v2.0.1-duckdb-fork`
(2026-11-06), `v2.0` (2026-11-01). Поэтому база PR выбрана правильно: мерж в `master`/на `main` был
бы не «мержем фичи», а переносом полугодового объёма.

### 1.3. Конфликты

**Конфликтов нет.** GitHub отдаёт `MERGEABLE`, merge-base совпадает с tip базы, behind = 0.
Единственное условие: если `foundry` сдвинется до мержа (сейчас tip базы = 2026-12-13 07:41Z),
нужен rebase; на момент проверки (2026-12-14, ~02:20 CET) сдвига не было.

## 2. Совместимость plugin API

### 2.1. Реальная линия версий API

| Линия | Где | `VERSIONS` | API | Комментарий |
|---|---|---|---|---|
| Релиз | тег `v2.0.1` (2026-12-02) | `2.0.1` | **нет** | `duckdb_plugin_api.h` в теге отсутствует (404 в API GitHub); CDC-потребителя в релизе нет |
| База PR | `foundry` @ `16861160` | `2.0.1-2` | **9** | API 9 введён коммитом `ddc6a9a` (`feat(engine): support an independently packaged CDC consumer`, 2026-12-13 07:41Z) — в тот же день, за ~11 часов до PR, и **ни в одном релизе** |
| PR #24 | `f32fc83` | `2.0.1-3` | **10** | + `stage_report()`, +48 полей отчёта, VERSIONS bump |
| Приватное дерево (вне репо) | `~/Downloads/cdc-engine` | `2.0.2` | **15** | Наблюдение для контекста: работа в `fancy-duckdb-engine` ушла дальше; к этому PR не относится |

Ответ на «как это соотносится с main (API 8?)»: **никак — API 8 в этом репозитории не существует.**
`main` и `master` — линии до разделения движка и CDC (`duckdb_plugin_api.h` там нет вообще).
Цифра «8» встречается только в плановых документах стенда (`docs/CDC_APPLY_SPEED_AWS_PLAN.md:45`
говорит «2.0.2, API 8») и к коду отношения не имеет.

### 2.2. Как устроена проверка и что именно ломается

Проверка в `duckdb_plugin_api.h` (строки 169–190 на голове PR) — точная, без «мягкой»
совместимости:

* `strcmp(actual_version, expected_version)` — сравнивается **полная строка версии с тегом**,
  т.е. `2.0.1-3;duckdb-api=10`, а не только число;
* `api->abi_version != DUCKDB_PLUGIN_API_VERSION` — число ABI должно совпасть точно;
* `api->struct_size < sizeof(*api)` — структура не может быть меньше ожидаемой.

`stage_report` добавлен **последним полем** `duckdb_engine_api_v1`; движок пишет не больше
размера, переданного вызывающим (`duckdb_plugin_api.cc:235-242`), и переживает `NULL`-указатель
(комментарий в заголовке: «an engine that does not implement it leaves the pointer NULL»).
Контрактный тест `common/plugin_api_test.cc:47-54` проверяет оба направления отказа
(`;duckdb-api=9` с обеих сторон) и подтверждает, что `NULL stage_report` не мешает подключению.
Локально тест проходит: `plugin API validation tests passed`.

Что происходит при несовпадении на сервере:

1. `duckdb_plugin_api_init()` (`duckdb_plugin_api.cc:386-398`): если CDC-плагин установлен, но
   несовместим, движок пишет `DuckDB: incompatible CDC plugin API; install matching engine and CDC
   packages` и возвращает 1 (отсутствие плагина — не ошибка: `plugin_lock_by_name()` вернёт
   `NULL`, и движок загрузится без CDC);
2. `duckdb_init_func()` (`ha_duckdb.cc:291`) возвращает 1 — **handlerton не инициализируется**,
   движок DuckDB не загружен;
3. сервер при этом стартует, но таблицы `ENGINE=DuckDB` недоступны до установки парного пакета.
   Порчи данных нет; откат — установка совместимой пары.

Обратное направление (плагин API 10 + движок API 9) тоже отказывает: `duckdb_engine_api_get()`
сравнивает версию/ABI/размер структуры и возвращает `NULL`.

### 2.3. Кого это реально ломает

* **Пользователей релизов — не ломает.** `v2.0.1` не содержит ни `duckdb_plugin_api.h`, ни CDC
  (`VERSIONS` тега = `2.0.1`, файла в теге нет), а `ddc6a9a` с API 9 появился только
  2026-12-13 — уже после релиза. То есть «сломать установленную пару 9→10» некому.
* **Ломает веточные сборки** — в первую очередь наш стенд: движок и CDC собираются из веток
  `duckdb-engine@cdc-apply-speed` и `dt-plugin@cdc-apply-speed`. После мержа/пересборки оба модуля
  обязаны быть с одного tip; старый `.so` CDC (API 9) к новому движку не подключится, и наоборот.
  Это не баг, а заявленный контракт («A plugin built against 9 does not attach»), но он требует
  дисциплины «пара собирается и ставится вместе».
* **Требуется точная версия, а не только API**: строка версии сравнивается целиком, поэтому
  движок `2.0.1-3` требует CDC, собранный против `2.0.1-3`; пересборка только одной стороны
  ломает пару.

Замечание по процессу: в ходе ветки структура отчёта росла внутри того же API 10 (коммит
`c5a83d4`: «The stage report grows inside API 10: build the engine and the plugin from the same
tip»). На голове PR это безопасно (проверка `struct_size` закрывает несовпадение отказом), но
собирать движок и плагин с разных промежуточных коммитов ветки нельзя.

## 3. Сборка, CI и версии MariaDB

### 3.1. Что меняется в сборке

| Файл | Изменение |
|---|---|
| `CMakeLists.txt` | при заданном `DUCKDB_EXPERIMENT_VECTOR_SIZE` добавляет `-DSTANDARD_VECTOR_SIZE=N` всему движку |
| `cmake/duckdb.cmake` | то же значение прокидывается в `ExternalProject_Add(duckdb_build)`; по умолчанию не задано — сборка и пин DuckDB не меняются |
| `runtime/CMakeLists.txt` | + `dt_experiments.cc` в `duckdb_runtime`; + цель `dt_checkpointer_test` под `DUCKDB_UNIT_TESTS` |
| `tools/build-duckdb-variant.sh` (новый) | отдельная сборка варианта в свой каталог, `--plan`; по умолчанию `/data/cdc-variants/NAME` |
| `VERSIONS` | `2.0.1-2` → `2.0.1-3` |
| `debian/control` | не менялся; `Depends: mariadb-server (= ${server:Version})` — пакет жёстко привязан к версии сервера |

Новых внешних зависимостей нет: DuckDB по-прежнему из сабмодуля через ExternalProject, HTTPFS и
OpenSSL/libcurl — как в базе. Пин DuckDB (`8d78114e…`, v2.0.1) не менялся.

### 3.2. CI: что гоняется

`.github/workflows/build-foundry.yml` (на foundry и PR):

1. `api-contract` (ubuntu-24.04, ~16 c): `VERSIONS` → `-DPLUGIN_VERSION`; компиляция
   `common/plugin_api_test.cc`, `runtime/dt_stage_name_test.cc`, `python3 -B common/plugin_release_test.py`,
   C11-`-fsyntax-only` заголовка SDK.
2. `build` через reusable `lefred/mariadb-plugin-ci/.github/workflows/build-plugin-new.yml@v1`:
   матрица MariaDB **11.4 / 12.3 / 13.2**, форматы **deb / rpm / tgz**, AlmaLinux 10,
   `test_suites: duckdb`, `parallel: 4`, `allow_partial_release: true`.
   После установки пакета гоняется MTR-сьют `duckdb`.
3. `Publish GitHub Release` — **только на push тега `v*`** (в reusable workflow условие
   `startsWith(github.ref, 'refs/tags/v')`), на PR — `skipped`.

### 3.3. Результат на голове PR (run [49151440856](https://github.com/drrtuy/duckdb-engine/actions/runs/49151440856))

| Job | Результат |
|---|---|
| api-contract | **pass** (16 s) |
| build / versions | pass (3 s) |
| build / deb/tgz — MariaDB 12.3 | **pass** (32m20s), MTR: `All 79 tests were successful`, 3 skipped (debug-only) |
| build / deb/tgz — MariaDB 13.2 | **pass** (31m44s), MTR: 79/3 |
| build / rpm — MariaDB 12.3 | pass (18m7s) |
| build / rpm — MariaDB 13.2 | pass (23m3s) |
| build / deb/tgz — **MariaDB 11.4** | **fail** (15m39s), [job 151199150401](https://github.com/drrtuy/duckdb-engine/actions/runs/49151440856/job/151199150401) |
| build / rpm (el10) — **MariaDB 11.4** | **fail** (15m28s), [job 151199150369](https://github.com/drrtuy/duckdb-engine/actions/runs/49151440856/job/151199150369) |
| Publish GitHub Release | skipped (не тег) |

Пакеты на 12.3/13.2 собрались: `mariadb-plugin-duckdb-12.3.4-2.0.1-3+maria~ubu2404_amd64.deb`,
`mariadb-plugin-duckdb-13.2.1-2.0.1-3+maria~ubu2404_amd64.deb`.

### 3.4. Причина падения 11.4 — регрессия PR, а не флак

Обе задачи 11.4 падают на компиляции одного и того же translation unit:

```
In file included from /usr/include/mariadb/server/private/mysqld.h:20,
                 from .../field.h:28,
                 from .../runtime/delta_appender.h:25,
                 from .../runtime/duckdb_context.h:26,
                 from .../runtime/dt_native_stage.cc:4:
/usr/include/mariadb/server/private/sql_basic_types.h:23:9: error: 'ulonglong' does not name a type
```

`runtime/dt_native_stage.cc` в этом PR получил новый `#include "duckdb_context.h"` (строка 4)
**до** `<my_global.h>`. На 11.4 `field.h`/`mysqld.h` не самодостаточны: `ulonglong`/`int64`
объявлены в `my_global.h`, и без него `sql_basic_types.h` разваливается. На 12.3/13.2 их
заголовки самодостаточны, поэтому тот же TU собирается.

Почему это регрессия, а не среда: baseline-прогон foundry `16861160`
([run 49083139402](https://github.com/drrtuy/duckdb-engine/actions/runs/49083139402)) полностью
зелёный, включая 11.4: [job 150982515928](https://github.com/drrtuy/duckdb-engine/actions/runs/49083139402/job/150982515928)
собрал `mariadb-plugin-duckdb-11.4.14-2.0.1-2` и прогнал MTR 79/3. Тот же workflow, тот же
раннер, та же 11.4.14.

Фикс локален и очевиден: все остальные TU, включающие `duckdb_context.h`, ставят `<my_global.h>`
первым (`duckdb_plugin_api.cc:1`, `runtime/delta_appender.cc:22`, `runtime/duckdb_context.cc:21`,
`ha_duckdb_pushdown.cc:21`). Достаточно добавить `#include <my_global.h>` перед
`duckdb_context.h` в `dt_native_stage.cc` (или не тянуть `duckdb_context.h` в этот TU, вынеся
счётчики в отдельный лёгкий заголовок). После фикса — перезапустить workflow целиком: за первым
TU могли пойти следующие.

### 3.5. Чего CI не проверяет

* `dt_checkpointer_test` (391 строка, новый) **не собирается и не запускается в CI**:
  `DUCKDB_UNIT_TESTS` включается только `build.sh -u`, а workflow его не передаёт. Я собрал и
  прогнал его локально — `copy estimate and vacuum candidate filter: all checks passed`; тест не
  требует MariaDB-заголовков и без проблем встал бы в `api-contract`.
* CDC-интеграция (64 staged scenarios, о которых пишет PR body) живёт в `raftedproc/dt-plugin` и в
  CI этого репозитория не запускается — здесь проверяется только API-контракт и MTR движка.
* Санитайзеры, ARM, macOS — не гоняются.

### 3.6. Поддерживаемые MariaDB

Фактическая матрица — **11.4, 12.3, 13.2** (deb/rpm/tgz, AlmaLinux 10). На голове PR 11.4
красная, то есть **заявленная поддержка 11.4 сейчас не подтверждена**. Отдельно: `allow_partial_release: true`
означает, что если тег поставить при красной 11.4, релиз всё равно опубликуется — **без 11.4-пакетов**
(условие release-джобы допускает частичный релиз). Это тихая потеря пакетов, а не падение.

## 4. Документация в PR

### 4.1. Что есть

* **PR body** (17 строк): назначение, API 9→10 и `VERSIONS 2.0.1-3`, два фикса (vacuum sizing,
  native decoder), эксперименты за `duckdb_cdc_exp_*` (все off), multi-connection merge только в
  `DUCKDB_CDC_TEST_HOOKS`, опциональный vector-size вариант, локальные проверки (13.2.1, API
  contract, unit, MTR 79/3, CDC 64 сценария), статус draft до перепроверки производительности.
* **Commit messages** — очень подробные: каждый коммит перечисляет свёрнутые тексты, включая
  отменённые попытки и причины отмены, с замерами. Для ревью это сильнее, чем body.
* **В дереве**: `docs/architecture.md` (+3/−2), `CLAUDE.md` (+3/−3), `docs/disabled-tests-plan.md`,
  `docs/mariadb-duckdb-incompatibilities.md`, `VERSIONS`.

### 4.2. Чего не хватает для мержа

| Проблема | Детали |
|---|---|
| **Противоречие по версии/ABI** | `docs/architecture.md:64-66`: «The current release is `2.0.1-2`, with ABI 9… The `cdc-apply-speed` branch raises the ABI to 10… so it needs a new release version before it ships». В том же PR `VERSIONS` уже `2.0.1-3` — текст описывает ветку, а не результат мержа |
| **Второе противоречие** | `CLAUDE.md:131`: «The release in `VERSIONS` is `2.0.1-3` (plugin API 10)», а следом `CLAUDE.md:135`: «The C ABI is 9» — обе строки в одном PR |
| **Нет upgrade-note** | Нигде, кроме commit message, не сказано пользователю: движок и CDC ставятся только парой, при несовпадении движок не загрузится с конкретным сообщением. Для релиза это главное, что нужно написать |
| **Новые ручки не документированы** | 9 sysvar `duckdb_cdc_exp_*`, статус `Duckdb_cdc_stage_experiments`, `DUCKDB_CDC_TEST_HOOKS`, `DUCKDB_CDC_MERGE_WORKERS` (test-only), `tools/build-duckdb-variant.sh`, `DUCKDB_EXPERIMENT_VECTOR_SIZE` — только help-строки sysvar и usage скрипта; в `docs/`/README нет |
| **README не тронут** | В README вообще нет раздела про CDC/plugin API — для мержа это терпимо, но upgrade-note придётся дать в release notes |
| **CHANGELOG отсутствует** | В репозитории нет changelog; release notes генерируются автоматически (`--generate-notes` в reusable workflow) и разрыв API 9→10 сами не упомянут |
| **Мелочь** | Коммит `804140e` в тексте говорит «105 `*.test` files», в дереве — **104** (пересчёт `find mysql-test -name '*.test'`), и `CLAUDE.md:57`/disabled-tests-plan уже исправлены на 104. Текст коммита на единицу врёт |
| **Мелочь** | PR body называет «two fixes», включая «serialized native decoder state», но финальный текст коммита `b965de7` честно пишет, что гонка сегодня недостижима и лок поставлен «на всякий случай». Формулировку body стоит смягчить |

Вывод: для инженерного ревью документации достаточно (commit messages + body), **для мержа и
релиза — нет**: нужен один непротиворечивый upgrade-note и правка двух противоречий.

## 5. Риски, feature flag, миграция

### 5.1. Что сломается у пользователей

| Риск | Severity | Кого задевает | Митигация |
|---|---|---|---|
| Несовпадение пары engine/CDC (API 9↔10) | major | только веточные сборки и стенд; релизов API 9 нет | собирать/ставить парой; сообщение в логе уже есть; upgrade-note |
| Сборка под MariaDB 11.4 | **blocker** | всех, кто ставит 11.4-пакет | фикс include; зелёный CI |
| Релиз без 11.4 из-за `allow_partial_release` | major | релиз `v2.0.1-3` | не тегировать при красной 11.4; проверить assets после релиза |
| Связка релиза с `dt-plugin` | major | пару engine+CDC нельзя собрать | см. 5.3 |
| Смена поведения vacuum | minor/major | пользователи с компакцией | это фикс (оценка копии по live-строкам, ошибки не прячутся); гейт «двойной свободный объём» сохранён; данные не мигрируют |
| Dormant-код экспериментов в продукте | minor | оператор, включивший `SET GLOBAL duckdb_cdc_exp_*` | все флаги по умолчанию off; часть механизмов меняет merge, помечать как экспериментальные/неподдерживаемые |
| `RUSAGE_THREAD` в `duckdb_context.h` | nit | не-Linux сборки | `RUSAGE_THREAD` нет в macOS; CI только Linux, build.sh перечисляет osx-цели — если macOS-сборка поддерживается, это сломается; иначе — просто пометить |
| Лицензионные заголовки | nit | репозиторий | `runtime/dt_experiments.{cc,h}`, `runtime/dt_checkpointer_test.cc`, `tools/build-duckdb-variant.sh` без GPL-шапки, тогда как все существующие файлы её имеют |
| `tools/build-duckdb-variant.sh` | nit | автор варианта | usage обещает «engine and a CDC module», собирает только движок; default `/data/cdc-variants` без предупреждения о правах |

### 5.2. Нужен ли feature flag

* Для **экспериментов** — флаги уже есть: 9 sysvar `cdc_exp_*` (все `FALSE` по умолчанию),
  multi-connection merge вообще вырезан из продукта (`DUCKDB_CDC_TEST_HOOKS`), `int_key` —
  startup-only. С этой точки зрения PR безопасен: по умолчанию меняются только два фикса.
* Для **API 10** флаг невозможен и не нужен: это контракт пары, а не runtime-переключатель.
  Раскатка — только «парный релиз/парная установка». Рекомендация: не бэкпортить API 10 в
  релизную ветку отдельно от CDC-релиза.
* Отдельно стоит подумать о флаге/пометке для `duckdb_cdc_exp_*`: сейчас любой оператор может
  включить недозревший механизм через `SET GLOBAL`. Достаточно (а) документации «не для
  продакшена», (б) префикса/варнинга в логе при включении.

### 5.3. Миграция данных

**Не нужна.** В диффе нет изменений формата хранения, каталога или пина DuckDB; `third_parties/duckdb`
не менялся; новые поля — только счётчики в памяти и отчёт. Данные, записанные 2.0.1-2, читаются
2.0.1-3 без конвертации.

«Миграция» здесь другая — **смена пары**:
1. движок и CDC пересобираются/переставляются вместе (точная версия `2.0.1-3`);
2. `dt-plugin` уже требует `ENGINE_VERSION=2.0.1-3` и `ENGINE_RELEASE_TAG=v2.0.1-3`;
3. **но** `engine-release.env` в `dt-plugin@cdc-apply-speed` требует
   `ENGINE_SERVER_VERSION=13.2.2` и качает
   `…/download/v2.0.1-3/mariadb-plugin-duckdb-13.2.2-2.0.1-3+maria~ubu2404_amd64.deb`.
   CI движка на 2026-12-13 собирает пакеты **против 13.2.1** (`mariadb-plugin-duckdb-13.2.1-2.0.1-3…`),
   а 13.2.2 не существует — это же записано в нашем стенде
   (`ansible/group_vars/all.yml:7-11`: «13.2.2 does not exist», `mariadb_version: 13.2.1`).
   Плюс `debian/control:3`: `Depends: mariadb-server (= ${server:Version})`.
   Итог: **если смержить и поставить тег сейчас, `dt-plugin` не сможет скачать/собрать пару** —
   либо 404 по `ENGINE_DEB_URL`, либо `FATAL_ERROR` в его CMake
   (`DUCKDB_ENGINE_SERVER_VERSION != SERVER_VERSION`).
   Это надо чинить в `dt-plugin` (13.2.2 → 13.2.1) **или** ждать релиза 13.2.2 и только тогда
   тегировать движок. Проверить после тега: asset `…-13.2.1-2.0.1-3+maria~ubu2404_amd64.deb`
   существует и `ENGINE_DEB_URL` на него указывает.

## 6. Вердикт

**К мержу не готов — нужны правки.** Код сам по себе аккуратный, конфликтов нет, миграции нет,
эксперименты инертны; блокируют процесс и CI.

### P1 — до мержа

1. **Починить сборку 11.4** (`runtime/dt_native_stage.cc`: `<my_global.h>` перед
   `duckdb_context.h`), перезапустить workflow, добиться зелёных обеих 11.4-задач. Без этого
   мерж кладёт поддерживаемую серию и создаёт риск частичного релиза.
2. **Закрыть draft-гейт автора:** «performance rechecked». Либо приложить замеры и снять draft,
   либо явно решить, что инструментация мержится до выводов по производительности (тогда это
   фиксируется в PR/релиз-ноуте). Сейчас PR формально нельзя мержить: он draft.
3. **Согласовать релизную тройку** engine/CDC/server: исправить `ENGINE_SERVER_VERSION` в
   `dt-plugin` на 13.2.1 (или дождаться 13.2.2), проверить `ENGINE_DEB_URL`, и только после
   зелёного CI ставить тег `v2.0.1-3` (не при `allow_partial_release` с красной 11.4).

### P2 — до или сразу после мержа

4. **Документация:** `docs/architecture.md:64-66` переписать на «release 2.0.1-3, ABI 10»;
   `CLAUDE.md:135` — «The C ABI is 9» → 10; добавить в PR body/release notes абзац upgrade-note
   (пара ставится вместе; при несовпадении движок не загрузится).
5. **Описать новые ручки** (`duckdb_cdc_exp_*`, статус, test-hooks, vector-size вариант) или
   явно объявить их внутренними/неподдерживаемыми — иначе оператор включит их «вслепую».
6. **CI-покрытие:** добавить `dt_checkpointer_test` в `api-contract` (он безсерверный и уже
   проходит локально); желательно — отдельную job с `build.sh -u`, чтобы юнит-тесты вообще
   запускались.

### P3 — по возможности

7. GPL-шапки в четырёх новых файлах.
8. Поправить «105» → 104 в тексте коммита (историю не переписывать — достаточно упомянуть в PR).
9. Смягчить в PR body формулировку про «race fix» (лок защитный, гонка не воспроизведена).
10. `RUSAGE_THREAD` — либо `#ifdef`, либо явно записать, что сборка поддерживается только Linux.
11. `build-duckdb-variant.sh`: usage обещает CDC-модуль, собирает только движок; `/data` по
    умолчанию.
12. `plugin_release_test.py` хардкодит `2.0.1-2` — тест не поймает расхождение `VERSIONS` с
    реальным релизом (не блокер, но ложное чувство защиты).

## Чек-лист «до мержа»

- [ ] `dt_native_stage.cc`: `<my_global.h>` перед `duckdb_context.h`; локально/в CI 11.4 собирается
- [ ] Полный workflow на голове PR зелёный: `api-contract`, `versions`, 6 build-задач (11.4/12.3/13.2 × deb/rpm)
- [ ] MTR 79+3 на всех трёх сериях (11.4 в том числе)
- [ ] `dt_checkpointer_test` собирается и проходит (лучше — в CI)
- [ ] Performance recheck выполнен или явно отложен решением мейнтейнера; draft снят
- [ ] `docs/architecture.md` и `CLAUDE.md` не противоречат `VERSIONS 2.0.1-3` / ABI 10
- [ ] Upgrade-note (пара engine+CDC, поведение при несовпадении) — в PR body и/или release notes
- [ ] Новые `cdc_exp_*`/test-hooks/vector-size описаны или помечены внутренними
- [ ] `dt-plugin@cdc-apply-speed`: `ENGINE_SERVER_VERSION` = реально существующая версия (13.2.1) либо ждём 13.2.2
- [ ] Ветка всё ещё на tip `foundry` (`behind 0`), иначе rebase; `mergeable=MERGEABLE`
- [ ] Ревью мейнтейнера получено (сейчас `reviewDecision` пуст), draft снят
- [ ] Решено, как мержить: merge/rebase, чтобы сохранить подробные commit messages; squash их потеряет

## Чек-лист «после мержа»

- [ ] Поставить тег `v2.0.1-3` на merge-коммит; workflow соберёт пакеты и опубликует release
- [ ] Проверить assets: `…-11.4.14-2.0.1-3…`, `…-12.3.4-2.0.1-3…`, `…-13.2.1-2.0.1-3…` (все три серии, deb/rpm/tgz + sha256)
- [ ] Собрать `dt-plugin@cdc-apply-speed` против выпущенного SDK; прогнать его CI и 64 сценария
- [ ] Проверить, что `engine-release.env` указывает на существующий asset и совпадающую версию сервера
- [ ] Обновить стенд: `ansible/group_vars/all.yml` (`cdc_plugin_version` 2.0.2 → 2.0.1-3, пакет движка, API 10), `docs/measurements-local.md`/`local-stand.md`
- [ ] Пересобрать пару, записать sha256 в `local/artifacts`/`duckdb-pair`, поднять `up.sh --pair`
- [ ] Проверить на живом сервере: `information_schema.PLUGINS` = `2.0.1-3;duckdb-api=10`; в логе нет `incompatible CDC plugin API`
- [ ] Удалить ветки `cdc-apply-speed` (форк и базовый репозиторий) после мержа; задачу закрыть
- [ ] Не смешивать с приватным деревом `fancy-duckdb-engine` (там API 15/2.0.2) — это отдельная линия

## Что проверено и чего нет

Проверено (чтение + локальные прогоны на голове PR):

* `gh`: PR #24, коммиты, файлы, checks, runs/jobs, релизы, ветки, сравнения `master/main/foundry`;
  `dt-plugin@cdc-apply-speed` (`VERSIONS`, `engine-release.env`, `CMakeLists.txt`, `build.yml`).
* `git`: диff `16861160…f32fc83` (24 файла), история `duckdb_plugin_api.h`, теги/релизы,
  отсутствие API в `main`/`master`, `git diff --check` — чисто.
* Локально прогнаны шаги `api-contract`: `plugin_api_test` (`plugin API validation tests passed`),
  `dt_stage_name_test` (`stage table names are unique (120)`), C11-`-fsyntax-only` заголовка,
  `plugin_release_test.py` (2 теста OK).
* Локально собраны и запущены `runtime/dt_checkpointer_test.cc` — `all checks passed` (391 строка).
* Логи CI: упавшие 11.4 (обе), зелёные 12.3/13.2/13.2-rpm, baseline foundry 11.4.

Не проверялось: полная сборка 11.4 локально (нет SDK 11.4 на macOS), живой стенд, CDC-интеграция
(64 сценария), замеры производительности, MTR локально, сборка vector-size варианта.
