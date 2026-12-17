## Состояние кода: движок и плагин

> **Коротко.**
>
> - Работа лежит в ветках `cdc-apply-speed` двух репозиториев, обе выложены: репозиторий движка DuckDB (`duckdb-engine`) и репозиторий плагина CDC (`dt-plugin`). Отвергнутые изменения лежат в ветках `failed-experiments/cdc-apply-speed`.
> - По умолчанию включены шесть ускорений и три настройки плагина (`native_decode`, `apply_pipeline`, `apply_accumulate`).
> - Не закрыто: пакет движка 2.0.1-3, на который ссылается плагин, не опубликован как релиз; на вершинах веток CI не запускался; полный набор тестов на текущих коммитах не прогнан.

### Что где лежит

| Что | Репозиторий | Ветка | Вершина |
|---|---|---|---|
| Движок DuckDB для MariaDB | репозиторий движка DuckDB (`duckdb-engine`) | `cdc-apply-speed`, 18 коммитов над `foundry` | `0590681` |
| Плагин CDC: применяет изменения источника в DuckDB | репозиторий плагина CDC (`dt-plugin`) | `cdc-apply-speed`, 20 коммитов над `master` | `b01f1be` |
| Отвергнутые изменения движка: `sort_keys`, `key_table_reuse`, `dedup_map`, `int_key`, `stage_clear_batch` | `duckdb-engine` | `failed-experiments/cdc-apply-speed` | `68a69d0` |
| Отвергнутое изменение плагина: `spool_read_buffer` | `dt-plugin` | `failed-experiments/cdc-apply-speed` | `0989ff8` |

<!-- src: git ls-remote origin refs/heads/cdc-apply-speed refs/heads/failed-experiments/cdc-apply-speed в обоих репозиториях; git rev-list --count origin/foundry..origin/cdc-apply-speed (18), origin/master..origin/cdc-apply-speed (20) -->

### Что в ветках

Движок:

- отчёт плагину о времени сброса и слияния стадий применения (API плагина 10);
- исправления: размер копии при очистке (`vacuum`) по живым строкам, сериализация состояния встроенного декодера, удаление промежуточных таблиц по одной, если общее удаление не удалось;
- ускорения «свёртка соседних повторов ключа» (`dedup_batch`) и «общая память для ключей» (`key_arena`), настройка `chunk_rows`;
- необязательный вариант сборки DuckDB с другим размером вектора;
- версия пакета 2.0.1-3.

Плагин:

- счётчики и отчёт о стадиях применения;
- сборка против MariaDB 13.2.1 и пакета движка 2.0.1-3 (API 10);
- ускорения «подсчёт за один проход» (`count_single_pass`), «чтение очереди наперёд» (`read_ahead`), «проверка таблицы один раз» (`known_once`) и «аппаратный CRC32» (`crc32_hw`);
- стенд для замера ускорений и реестр экспериментов `docs/cdc-experiments.md`.

Что даёт каждое ускорение, описано в разделе о разборе накопленной очереди. <!-- src: git log origin/foundry..origin/cdc-apply-speed (duckdb-engine); git log origin/master..origin/cdc-apply-speed (dt-plugin) -->

### Значения по умолчанию

Умолчания и настройки стенда сведены в таблицу раздела «Настройки плагина и их влияние», сборки замеров в таблицу «Сборки и условия» раздела «Как мерили». Строки встроенного декодера при накоплении не входят в предел памяти DuckDB (раздел «Ограничения, найденные при замерах»). <!-- src: dt-plugin cdc/plugin.cc на b01f1be; duckdb-engine ha_duckdb.cc на 0590681; local/artifacts/pair/arm64/BUILD_INFO (engine d34781a, plugin 5dc3957); git diff d34781a origin/cdc-apply-speed и 5dc3957 origin/cdc-apply-speed (только умолчания, docs и тесты) -->

### Движок и плагин собираются парой

Движок, плагин CDC и сервер MariaDB образуют точную тройку версий: версия SDK движка должна совпадать с версией плагина, а серверная версия движка с версией SDK MariaDB; сборка плагина это проверяет.

| MariaDB | Пакет движка | API плагина |
|---|---|---|
| 13.2.1 | 2.0.1-3 | 10 |

Номер API не закрепляет состав отчёта о стадиях применения: в разных коммитах с API 10 этот состав разный. Поэтому движок и плагин собираются из одной ветки `cdc-apply-speed`, а не движок из релиза и плагин из ветки. <!-- src: dt-plugin/engine-release.env; duckdb-engine/VERSIONS; duckdb-engine/duckdb_plugin_api.h (DUCKDB_PLUGIN_API_VERSION 10U); git show d34781a (duckdb-engine), 41b2dee (dt-plugin) -->

### Пакет движка 2.0.1-3 и CI

Плагин скачивает пакет движка по ссылке на релиз `v2.0.1-3`. **Такого релиза в репозитории движка нет**: опубликованы `v2.0.1`, `v2.0.1-duckdb-fork` и `v2.0`. Без него CI плагина не может скачать пакет движка. <!-- src: gh release list (duckdb-engine); dt-plugin/engine-release.env (ENGINE_RELEASE_TAG, ENGINE_DEB_URL); dt-plugin/.github/workflows/build.yml -->

| Репозиторий | Запуски CI на ветке `cdc-apply-speed` | Результат |
|---|---|---|
| `duckdb-engine` | один, на более раннем коммите, без исправления сборки под MariaDB 11.4 | под 11.4 (deb и rpm) ошибка, под 12.3 и 13.2 прошло; на вершине ветки запусков нет |
| `dt-plugin` | нет | — |

CI движка запускается на pull request, вручную, при пуше в `foundry` и на тегах `v*`, поэтому публикация тега `v2.0.1-3` его запустит. CI плагина запускается на pull request и вручную. Пуш в `cdc-apply-speed` CI не запускает, и подтверждения сборки под 11.4 от CI нет. <!-- src: gh run list --branch cdc-apply-speed в обоих репозиториях (движок: 49151440856 на f32fc83, pull_request, failure; исправление 6bbb90a позже; плагин: пусто); .github/workflows/build-foundry.yml (push: foundry, tags v*; pull_request; workflow_dispatch) и build.yml (pull_request, workflow_dispatch) -->

### Тесты

Модульные тесты плагина проходят на текущих коммитах; полный набор (санитайзеры, интеграционные тесты, 64 сценария) на них не прогонялся. Как проверялась правильность данных, сказано в разделе «Как мерили», «Правильность данных». Что нужно для выпуска, перечислено в разделе «Предложения», пункты 1–4. <!-- src: состояние проверок на b01f1be и 0590681 по данным координатора отчёта; dt-plugin mysql-test/duckdb/cdc_plugin_integration.py (--duckdb-cdc-apply-pipeline=OFF --duckdb-cdc-apply-accumulate=OFF --duckdb-cdc-native-decode=OFF) -->
