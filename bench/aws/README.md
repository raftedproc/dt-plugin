# bench/aws

Оркестрация кампании замеров на AWS. План и каталог отказов: `docs/bench.md`, §7.

| Файл | Назначение |
|---|---|
| `campaign.sh` | точка входа `campaign.sh s2\|s3\|local ФАЗА`; состояние, gate, метрики, валидация, снос |
| `campaign/<стенд>.conf`, `campaign/<стенд>.steps` | параметры стенда и список шагов |
| `stand.sh` | один стенд: up, provision, placement, bench, harness, resize, down |
| `preflight.sh` | проверка Mac без вызовов AWS |
| `node_probe.sh`, `node_counts.sh` | пробы узла для gate (ключ=значение) |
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
- `валидность`: `rate=N,minpct=P,steal=S,metrics=0|1` или `-`.
- В команде подставляются `{stand}`, `{label}`, `{stand_cmd}`, `{shape}`, `{ws}`, `{out}`.

## Сухой прогон без AWS

Стенд `orch` на локальном docker (порты 23306, 23307, 26033, 26032). Нужна собранная
пара в `local/images/mariadb/duckdb-pair/` (не в git).

```bash
local/up.sh --pair --name orch
ansible-playbook -i ansible/inventories/local/hosts.yml ansible/playbooks/local.yml -e local_stand=orch -e bench_table_size=20000 -e bench_tables=8 -e bench_threads=4
bench/aws/tests/dryrun.sh
```

`tests/fake_stand.sh` и `tests/fake_metrics.sh` реализуют интерфейс `stand.sh` и
`metrics.sh` поверх `docker exec`. Хуки сбоев: `CAMPAIGN_FAIL_AT=ID`,
`CAMPAIGN_FORCE_INVALID=ID`. После прогона остановить стенд: `local/down.sh --volumes`.

Статические проверки без docker: `bench/aws/tests/static.sh`.
