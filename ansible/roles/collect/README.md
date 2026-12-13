# collect

Собирает метрики узлов (mpstat/iostat/vmstat/sar/pidstat/RSS) и статус CDC,
затем забирает архив на control-хост.

| Переменная | По умолчанию | Назначение |
|---|---|---|
| `collect_action` | `start` | `start`, `stop`, `fetch` |
| `collect_run_label` | `bench_run_label` | метка прогона |
| `collect_seconds` | `bench_seconds + 120` | длительность сбора |
| `collect_interval` | `1` | интервал сэмплов |
| `collect_role` | `cdc_node_role` | source/replica/client |
| `collect_root` | `/srv/cdc-bench/collect` | каталог на узле |
| `collect_controller_results` | `artifacts/collect` | куда распаковывать локально |

Архивы снимаются модулем `community.general.archive`, распаковываются
`ansible.builtin.unarchive`; tar-команд в роли нет.