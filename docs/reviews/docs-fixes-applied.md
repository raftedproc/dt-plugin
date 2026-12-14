# Документация: что исправлено по сверке (docs consistency review)

- **Дата:** 2026-12-14, ветка `main` (HEAD на момент правок — `00523a8`).
- **Что сделано:** закрыты расхождения из
  [docs-consistency-review.md](docs-consistency-review.md): 4 блокера, 20 major
  и 7 minor. Правились только документы; код, `Makefile`, `compose.yaml` и
  роли не менялись (замечания к коду — в конце файла, для их владельцев).
- **Как проверено:** `bash scripts/check-repo.sh --only markdown` — PASS
  (63 файла, включая этот отчёт); все 32 относительные ссылки на файлы в
  `*.md` существуют (обход markdown-ссылок, кодовые блоки исключены). Живых
  прогонов не было: Docker/Ansible/AWS не запускались.

## Как читать статусы

- **fixed** — текст документа приведён к коду и проверен по файлам репозитория.
- **fixed (docs)** — документация исправлена, но остаётся код, который надо
  править владельцу (перечислен в конце).
- **wrong review** — замечание ревью не подтвердилось при проверке; вместо
  правки добавлено пояснение.

## Блокеры

| № | Статус | Что сделано |
|---|---|---|
| 1 | fixed | `99-local-source.cnf` и `99-local-replica.cnf` **уже в git** (исключения `!local/config/99-local-*.cnf` в `.gitignore`), поэтому «стенд не поднимается с нуля» снято: `docs/local-stand.md` (шапка и §8) говорит «состояние `main` на 2026-12-14, свежий клон поднимает режим `analytics`», а про `local/images/mariadb/duckdb-pair/` — что это артефакты оператора и в git их нет |
| 2 | fixed (docs) | «ProxySQL матчит digest» заменено на «правило 1 — `match_pattern`, PCRE по сырому тексту; нормализация — только `match_digest` и `digest_text`»: `local/README.md`, `docs/local-stand.md` (таблица симптомов и §5.3, включая заголовок), `ansible/roles/proxysql/README.md`. Комментарий в `ansible/roles/proxysql/defaults/main.yml:42-44` повторяет старую ошибку — это код |
| 3 | fixed | Одна версия и один API: `2.0.1-3;duckdb-api=10`. Доказательство из дерева движка (ветка `cdc-apply-speed`, HEAD `f32fc83` «chore: release 2.0.1-3 for plugin API 10»): `VERSIONS` = `2.0.1-3`, `duckdb_plugin_api.h` = `DUCKDB_PLUGIN_API_VERSION 10U`. Исправлены `local/README.md` (таблица версий и ожидаемый вывод `status.sh`), `docs/local-stand.md` §5.2 (убрано «число API не фиксируется»), `docs/CDC_APPLY_SPEED_AWS_PLAN.md` (API 8 — историческое), `docs/features-local-bench.md` §1.5 п. 6 |
| 4 | fixed | §5 `docs/bench-methodology.md` переписан: сначала таблица соответствия «буква → `bench/run_proxysql.sh` → ручная сборка ролью `bench`» (A: direct; B: proxy без правил; C: proxy + правило + поток отчётов; D: 8 запросов к DuckDB; E: те же запросы к InnoDB), затем семантика харнесса и формулы оверхеда под неё. Явно сказано, что в роли `bench` сценариев A–E нет |

## Major

| № | Статус | Что сделано |
|---|---|---|
| 5 | fixed (docs) | `bench/README.md` уже документировал оба набора имён (HEAD `b29d130`); добавлено в `docs/bench-methodology.md` §9: `pending_records` (2.0.1-2) и `backlog_records` (2.0.1-3) — одна метрика, харнесс выбирает по данным, `--check` печатает выбор. Роли по-прежнему используют старые имена — см. «Осталось» |
| 6 | fixed | `local/README.md`: строка `proxysql` — «16033 → 6033, 16032 → 6032», у source/replica — `127.0.0.1:13306/13307`. `docs/local-stand.md` §1.1: порты с `127.0.0.1`, абзац «порты без адреса слушают все интерфейсы» заменён на `${LOCAL_BIND_ADDR:-127.0.0.1}` (compose уже приведён к loopback) |
| 7 | fixed | Разделены два drain: `docs/bench-methodology.md` §3 получил врезку «это drain роли, а не харнесса», а пункт «В Docker стенд drain в текущем виде не проходит» заменён на «drain роли не проходит (systemctl/drop_caches), локальные drain/paced делает `bench/run_cdc_apply.sh` через `apply_hold` — так и получены числа». `docs/local-stand.md` §6 — то же |
| 8 | fixed | Та же врезка в §3 закрывает и это: копия datadir — свойство сценария роли, у харнесса другой механизм и ссылка на него |
| 9 | fixed | `docs/measurements-local.md` §1: «часть прогонов §3 шла на меньшей фикстуре — §4b»; `docs/local-stand.md` §6: локальный `local.yml` задаёт 100k, но прогоны в measurements сняты в том числе на `--table-size 1000000`, поэтому сверять `table_size_requested`/`table_size_measured` в `meta.json`; `docs/bench-methodology.md` §8 и `docs/features-local-bench.md` §2.2 — «8×1M (часть на меньшей)» |
| 10 | fixed | `docs/measurements-local.md` §2: абзац «строки не перемножаются» с арифметикой (276 389 / 3,91 = 70 688 против 74 139; 74 139 × 3,91 = 289 883) и причиной (`backlog_at_release` ≠ `Δapplied` за окно, см. §4b); в §4a-до — то же для calib-1..3. Пересчитать сами числа нельзя: артефактов `local/artifacts/` в дереве нет |
| 11 | fixed | §5 `docs/measurements-local.md` переписан: CDC §2 — один прогон на сценарий, но в §3 три прогона (CV 2,4/3,1/2,1 %) и в §4a десять (CV 8,6 %); порог один — `T = max(10 % × med(A), 2 × IQR)` из `features-local-bench.md` §3.3, «3–5 раз» отнесено к больному харнессу до починки |
| 12 | fixed | Из списка документов `README.md` убран `docs/gpu-analytica-bench.md` (файла нет); GPU-работа — в приватном `liqlos/duckdb-gpu-bench` |
| 13 | fixed | В `README.md` добавлена строка `bench/` и в список `docs/` — `branching-bench-plan.md`, `branching-results-local.md`, `pre-run-gate.md`, `demo-contract.md`. `bench/README.md` говорит про три набора (CDC, ProxySQL, `branching/`) и ссылается на `branching/README.md` |
| 14 | fixed | `README.md`: раздел «CI и локальные проверки» — `make check` = секреты + локальные линтеры + `tests/smoke.sh`; CI = права/shellcheck по `scripts/*.sh`, `check-secrets.sh`, `check-repo.sh`, офлайн-смоук, смоук харнесса и тесты статистики; отмечено, что наборы не совпадают и что `make lint-md` — заглушка без `scripts/check-md.py` (markdown линтует `check-repo.sh --only markdown`) |
| 15 | fixed | `README.md`: в таблице «Стенд» появилась строка `proxysql` (3.0.13, 16033/16032), у `client` убрано «и ProxySQL» (это отдельный сервис в compose); добавлен абзац про `LOCAL_BIND_ADDR` |
| 16 | fixed | `docs/local-stand.md`: убран абзац про «незакоммиченные изменения»; документ описывает `main` на 2026-12-14, цель `analytics-pair` и `.cnf` в git, а `duckdb-pair/` — артефакты оператора |
| 17 | fixed | `bench/README.md` «Что осталось»: CDC прогнан (live/drain/paced, числа в measurements §2), осталось повторить paced, снять 3–5 прогонов и пересобрать числа на AWS |
| 18 | fixed | `bench/README.md` про paced: `reader_max_tps` ставится **до** заливки, `pace_before_fill=1` в `meta.json`; объяснено, почему старый порядок давал 69k (это был drain), и что числа §2 сняты до правки |
| 19 | fixed | `docs/local-stand.md` §3.3: `have_ssl=YES` привязано к entrypoint (права `root:mysql`, cert 0644, key 0640) и помечено, что в Ansible-роли `common/tasks/tls.yml` ключ до сих пор `0600 root:root` (A2 из pre-bench-review — открыт) |
| 20 | fixed (docs) | `ansible/README.md`: убрано «в `--check` prompts пропускаются»; написано, что `vars_prompt` вычисляется и в check mode (проверено на ansible-core 2.20.5; при неинтерактивном stdin подставляется пустой default), поэтому секреты передаются `-e @ansible/secrets.yml`. Комментарий в `ansible/playbooks/_secrets.yml:9-10` ещё утверждает обратное — это код |
| 21 | wrong review | Проверено `ansible-playbook … local.yml --list-tags`: теги `common,mariadb,engine,cdc,bench` (плюс `tls`/`snapshot`/`verify`) стоят на задачах ролей, поэтому `--tags cdc` отрабатывает; отсутствуют теги только на плейях. Строку таблицы оставил, добавил абзац-пояснение и команду проверки |
| 22 | fixed | `docs/CDC_APPLY_SPEED_AWS_PLAN.md`: шапка-баннер — план от 2026-12-06, ветка ушла вперёд; `docs/cdc-speed-plan.md` и `docs/cdc-apply-speed-changes.md` — документы дерева движка (`~/fancy-duckdb-engine/docs/`), в этом репозитории их нет; «версия 2.0.2, API 8» помечено историческим |
| 23 | fixed | Матрица сведена: пакет из архива MariaDB — есть arm64 (локальный стенд проверен на macOS/arm64, `ansible/README.md`), релизный `.deb` движка из GitHub release — только amd64, пара `.so` — под архитектуру сборки (homelab через `--context`). Правки в `ansible/README.md` и `docs/local-stand.md` §6 |
| 24 | fixed | В `docs/reviews/2026-12-13-pre-bench-review.md` и `docs/reviews/bench-harness-review.md` добавлены баннеры «статус на 2026-12-14»: fixed (A1, L1, H1, Q1/Q3, оба набора имён счётчиков), open (A2, A11, M1–M3, числа measurements) |

## Minor

| № | Статус | Что сделано |
|---|---|---|
| 25 | fixed | `bench/README.md` на HEAD уже писал «индекс `k_1`»; проверено — в таблице запросов «лёгкая сортировка по `k` (индекс `k_1`) с LIMIT 20», слова «неиндексированный» нет |
| 26 | fixed | `docs/local-stand.md` §4.1 перечисляет фактический вывод `status.sh`: `state`, `source_connected`, `applied`, `received`, `pending_records` (на 2.0.1-3 — `<unset>`, там `backlog_records`), `apply_lag_seconds`, `error`, `duckdb_cdc_enabled`; добавлено «печатает, но не валидирует» |
| 27 | fixed | `docs/features-local-bench.md` §2.2: ссылка на 120k ведёт в `docs/infra-review.md:32`, остальные числа — в §8 methodology; битый указатель на `bench-methodology.md:347` убран |
| 28 | fixed | `docs/reviews/bench-harness-review.md`: `release-pair.json` как артефакт репозитория убран, вместо него — раздел «Какие версии должны совпадать» в `local/README.md` |
| 29 | fixed | `docs/branching-bench-plan.md`: вместо хэша `f4dc73a` — дата и `git log -1`; ссылка на measurements переформулирована («парный дизайн, минимум 5 пар, медиана разностей», плюс CV 8,6 % после починки) |
| 30 | fixed | `bench/README.md`: сеть `cdc-bench-net` (ключ в compose — `cdc-bench`) |
| 31 | fixed | `docs/features-local-bench.md`: ссылки на строки `bench/run_cdc_apply.sh:398-444` и др. заменены на имена функций (`run_drain`, `fill_backlog`, `run_paced`, `run_live`, `run_checks`, `record_status`) — они не ломаются при правках |

## Дополнительно (не из отчёта)

- `ansible/roles/proxysql/README.md` переписан по фактическому коду:
  `proxysql_threads` (4), `proxysql_max_connections` (4000),
  `proxysql_monitor_history` (600000), `proxysql_config_group` (`proxysql`,
  `0640`); `/etc/proxysql.cnf` читается только при пустом datadir, поэтому
  авторитетный путь — `apply.sql.j2` + проверка `runtime_global_variables`;
  `mysql-threads` не динамическая (рестарт в `apply.yml`), старт — в
  `configure.yml`; поправлено и утверждение про digest.
- `ansible/roles/bench/README.md`: добавлены `bench_drain_received_ratio`
  (0.99), `bench_drain_hold_ratio` (0.05), остальные `bench_drain_*` и
  `bench_paced_*`; `bench_table_size` исправлен на фактический дефолт
  `10000000`; drain описан на **дельте** `Duckdb_cdc_received`
  (`--target-records` — дельта, а не накопительный порог). То же
  синхронизировано в `docs/bench-methodology.md` §3 («где он врёт»).
- `ansible/README.md`: `teardown.yml` документирован полностью — удаляет
  `99-cdc-source.cnf`, `97-replica-base.cnf`, `z90-duckdb-cdc.cnf`,
  `99-duckdb-tuning.cnf`, `duckdb.cnf` и `50-duckdb.cnf`, `source-ca.pem`,
  каталог спула CDC; `98-duckdb.cnf` из списка убран (его никто не пишет).
- `bench/README.md` «Состав» дополнен новыми файлами (`toggle_series.sh`,
  `paired_ab.py`, `prerun_gate.sh`, `analyze_stages.py`, `branching/`).

## Осталось (код и другие владельцы)

1. `ansible/roles/proxysql/defaults/main.yml:42-44` — комментарий «ProxySQL
   матчит digest_text, пробелы после запятых убираются». Значение паттерна
   верное, объяснение — нет (правило 1 использует `match_pattern`).
2. `ansible/playbooks/_secrets.yml:9-10` — «Check mode skips prompts too».
   Проверено на ansible-core 2.20.5: prompts вычисляются и в `--check`.
3. `ansible/roles/common/tasks/tls.yml` — ключ `0600 root:root` (A2
   pre-bench-review): `mariadbd` под `mysql` его не прочитает, на AWS
   `have_ssl=YES` под вопросом. Документация это теперь оговаривает.
4. Имена счётчиков: роли (`live.yml`, `drain.yml`, `paced.yml`,
   `summarize.py`) ждут `pending_records`/`received`, а сборка 2.0.1-3
   отдаёт `backlog_records`/`src_transactions`. `bench/` понимает оба
   набора, `local/status.sh` — только `pending_records` (на 2.0.1-3 печатает
   `<unset>`, это описано в `local-stand.md` §4.1).
5. `Makefile` — цель `lint-md` вызывает отсутствующий `scripts/check-md.py`
   и молча печатает SKIP (в `README.md` это описано как заглушка).
6. `local/.gitignore` — каталог `local/images/mariadb/duckdb-pair/` не
   закрыт: `.so` и конфиг с паролем легко закоммитить.
7. Числа `docs/measurements-local.md` §2 и §4a-до не пересчитаны: сырых
   артефактов в дереве нет, а расхождение `backlog_at_release`/`Δapplied`
   задокументировано. После правок харнесса серию надо переснять.

## Раунд 2: local-стенд после `fix-local2`

Документация приведена к новому коду (коммит `local: readiness probes, atomic
secrets, project scoping and reset --full`):

- `local/README.md`: `--name`/`--force`/`--purge`/`--full` в блоке запуска;
  `COMPOSE_PROJECT_NAME` как идентичность стенда (контейнеры `<project>-*`,
  сеть `<project>-net`, тома `<project>_*`); `STAND_ROOT` и nonce-проверка
  `runtime/.stand-probe` для `--context` (bind-mount'ы разрешает демон, build
  context передаёт CLI); новые разделы «Два клона на одном демоне» и «reset:
  что сохраняется и что сбрасывается»; шаги `up.sh` переписаны под readiness,
  атомарный `.env` + `ALTER USER`, `secrets.yml` до гейта, переприменение
  runtime-SQL; `.dockerignore` описан без «в контексте только `images/`»;
  `down --purge` снимает оба тега (`-duckdb` и `-pair`); в Ansible-раздел
  добавлено, что инвентарь адресует дефолтные `cdc-bench-*` и что для
  `--name` нужен свой инвентарь.
- `docs/local-stand.md` §1.1: readiness-пробы (MariaDB `healthcheck.sh`,
  ProxySQL `proxysql-healthcheck.sh`, `depends_on: service_healthy`), тома
  `<project>_*`, имена для дефолтного и именованного проекта; §1.3: лок вне
  клона, атомарный `.env`, `ALTER USER`, `secrets.yml` до гейта, шаги 1–10;
  §1.4: `--context`/`STAND_ROOT`/`--name`/`--force`; §4.2: `secrets.yml`
  теперь пишется раньше гейта; §7: `reset` сохраняет `.env`/TLS, «с нуля» —
  только `--full`.
- `docs/features-local-bench.md` §5.5/приложение: сброс фикстуры
  `./local/reset.sh` (данные пересоздаются, `.env`/TLS сохраняются; полный
  сброс — `--full`).
- `bench/README.md`: `cdc-bench-*` — имена дефолтного проекта; для `--name`
  харнессу передаются `BENCH_*_CONTAINER`; это же учтено в описании лока.
- `ansible/README.md`: локальный инвентарь адресует дефолтные
  `cdc-bench-*`; для `--name` нужен свой инвентарь; после выкатки новых
  `local/images/*` образы надо пересобрать: проба MariaDB (`healthcheck.sh`)
  запекается в образ, а проба ProxySQL монтируется из `local/config/`.

Проверка та же: `bash scripts/check-repo.sh --only markdown` — PASS,
32/32 относительные ссылки существуют.
