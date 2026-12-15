# collect

Окно прогона поверх постоянного сбора метрик (роль `metrics`). Роль ничего
не сэмплирует сама: она ставит на metrics-сервере (клиент или первый хост
группы `metrics`) отметки `bench_run{label=...}` и строит отчёт по окну.

| Действие `collect_action` | Что делает |
|---|---|
| `start` | `cdc-metrics check` (ворота, если `collect_gate`), затем отметка `start` |
| `stop` | отметка `end` |
| `fetch` | `cdc-metrics report <label>`, файлы `.md` и `.csv` попадают в `results/<label>/metrics/` |

Если `/usr/local/bin/cdc-metrics` на сервере не установлен (локальный
docker-стенд), роль печатает сообщение и ничего не делает.

| Переменная | По умолчанию | Назначение |
|---|---|---|
| `collect_run_label` | `manual` | метка окна |
| `collect_gate` | `true` | не открывать окно, если сбор нездоров |
| `collect_metrics_host` | `groups.metrics[0]` или `groups.client[0]` | где лежит VictoriaMetrics |
| `collect_controller_results` | `local/artifacts/aws/<cluster>/results` | куда складывать отчёт |

Длительность окна не задаётся: оно кончается отметкой `end`, поэтому
короткие `collect_seconds` больше не обрезают paced-прогоны.
