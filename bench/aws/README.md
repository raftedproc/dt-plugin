# bench/aws

Оркестрация кампании замеров на AWS. План и каталог отказов: `docs/bench.md`, §7.

| Файл | Назначение |
|---|---|
| `campaign.sh` | точка входа `campaign.sh s2\|s3\|local ФАЗА`; состояние, gate, метрики, валидация, снос |
| `campaign/<стенд>.conf`, `campaign/<стенд>.steps` | параметры стенда и список шагов |
| `stand.sh` | один стенд: up, provision, placement, bench, harness, resize, down |
| `preflight.sh` | проверка Mac без вызовов AWS |
| `node_probe.sh`, `node_counts.sh` | пробы узла для gate (ключ=значение) |
| `node_drain_heal.sh` | heal на реплике: останавливает `drain_node.py` по SIGTERM и ждёт его, перезапускает MariaDB, убирает снимок, staging и резервную копию datadir |
| `validate_run.py` | вердикт прогона: valid, invalid, ceiling |
| `compact_big.sh`, `compact_probe.sh`, `compact_sampler_start.sh` | компакция большой таблицы |
| `prices.tsv` | цены on-demand для оценки стоимости |
| `metrics.sh` | метрики узлов (отдельная сессия) |
| `tests/` | статические проверки, сухой прогон, подмены `stand.sh` и `metrics.sh` |

## Формат файла шагов

Одна строка на шаг, поля через `|`:

`id|оценка_мин|повтор|gate|валидность|команда`

- `повтор`: 1 — invalid-прогон повторяется с новой меткой `<id>-a<N>`.
- `gate`: `run` (с marks и проверкой), `plain` (с gate, без проверки tps), `none` (без gate).
- `валидность`: `rate=N,minpct=P,steal=S,client=ПОРОГ_CPU,metrics=0|1,files=ШАБЛОН,siblings=1,timeout=МИН` или `-`; `files` — результат шага роли обязан существовать, `siblings=1` — искать прогоны в `bench/<метка>-*` (toggle); вердикты `valid|ceiling|not_flat|invalid`; `timeout` — потолок шага (по умолчанию `2×оценка+15` мин).
- В команде подставляются `{stand}`, `{metrics}` (вызов `metrics.sh` с нужным инвентарём), `{label}`, `{stand_cmd}`, `{shape}`, `{ws}`, `{out}`.
- Шаги роли `bench` обязаны нести `--skip-tags collect`: окно метрик открывает кампания, роль не должна открывать то же окно второй раз. Смена размещения ProxySQL обязана идти с `&& {metrics} install`: цели сбора привязаны к узлу ProxySQL. Обе проверки есть в `tests/static.sh`.

## Сухой прогон без AWS

Стенд `orch` на локальном docker (порты 23306, 23307, 26033, 26032, чтобы не пересекаться со стендом `cdc-bench`). Нужна собранная пара в `local/images/mariadb/duckdb-pair/` (не в git).

```bash
LOCAL_SOURCE_PORT=23306 LOCAL_REPLICA_PORT=23307 LOCAL_PROXY_PORT=26033 LOCAL_PROXY_ADMIN_PORT=26032 local/up.sh --pair --name orch
ansible-playbook -i ansible/inventories/local/hosts.yml ansible/playbooks/local.yml -e local_stand=orch -e bench_table_size=20000 -e bench_tables=8 -e bench_threads=4
bench/aws/tests/dryrun.sh
```

`tests/fake_stand.sh` и `tests/fake_metrics.sh` реализуют интерфейс `stand.sh` и
`metrics.sh` поверх `docker exec`. Дополнительные сценарии: `local-ceiling.steps` (ставка выше потолка → вердикт `ceiling`), `stop` и `all` с невалидным шагом (стенд живёт льготный срок). Хуки сбоев: `CAMPAIGN_FAIL_AT=ID`,
`CAMPAIGN_FORCE_INVALID=ID`; `CAMPAIGN_STEPS_FILE` подменяет файл шагов (отрицательные сценарии `local-collide.steps` и `local-stale.steps`). Сухой прогон проверяет в том числе: шаг роли `bench` с собственным окном метрик падает, смена размещения без `metrics install` останавливает следующий gate, `all` после сбоя оставляет стенд на льготный срок и продолжается повторным запуском. После прогона остановить стенд: `local/down.sh --volumes`.

Статические проверки без docker: `bench/aws/tests/static.sh`.
