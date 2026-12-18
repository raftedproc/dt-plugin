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
| `pull_artifacts.sh` | копирует артефакты стенда с управляющего Mac; `bench.env` с паролями стенда не копируется |
| `tests/` | статические проверки, сухой прогон, подмены `stand.sh` и `metrics.sh` |

## Учётная запись AWS

`CDC_BENCH_AWS_ACCOUNT` (12 цифр) обязательна для каждой команды, которая обращается к AWS или terraform либо запускает сторож. Без неё `stand.sh` отказывает в `up`, `inventory`, `resize`, `instances`, `leftovers`, `quota`, `awscheck`, `count`, `credcheck`, `ensure`, `grace`, `rearm`, `watchdog`, `sweep`, `down`, а `demo.sh` — во всём, кроме `status`, `url`, `tunnel` и `help`. Terraform получает её как `allowed_account_ids`, вызовы aws cli сначала сверяют учётную запись через `sts`; при несовпадении ничего не запрашивается и не меняется. `status`, `types`, `estimate` и сухой прогон работают без неё. Бакет набора данных демо обязан называться `htap-demo-data-<учётная запись>`.

`TF_VAR_grafana_cidrs` и `TF_VAR_iam_instance_profile`, заданные при `up` (их передаёт `demo.sh up`), записываются в `stand.env` и подставляются в каждый следующий вызов terraform этого стенда (`resize`, `down`, повторный `up`). Новое значение в окружении заменяет записанное; после сноса записи сбрасываются.

## Чем заканчивается фаза

Стенд никогда не остаётся работать без срока.

- `all` при успехе и `run`, после которого не осталось невыполненных шагов, сносят стенд и архивируют состояние.
- Любой другой исход фаз `up`, `provision`, `metrics`, `run`, `all` при поднятом стенде (фаза выполнена, `run` с `--to` или `--only`, сбой, `stop`, сигнал) оставляет стенд на льготный срок `FAIL_GRACE_MIN` (180 мин): сторож и таймеры выключения узлов переставляются на этот срок. Следующая фаза возвращает полный срок `MAX_HOURS`. Исключение: сигнал во время `all` сразу сносит стенд, как и раньше.
- Неудавшийся `up`, после которого льготный срок поставить не удалось, сносит созданное.
- `--keep` отменяет и снос, и льготный срок для этого запуска: стенд живёт до `MAX_HOURS`.
- Файл `campaign/attention` называет точную команду продолжения (`campaign.sh СТЕНД start ФАЗА`), его показывает `status`.
- Шаги со статусом invalid повторяются только после `reset ID`; `run`, которому нечего выполнять, сносит стенд.
- `stand.sh resize` перед применением плана помечает узлы как невооружённые, а после него заново ставит таймеры выключения под действующий срок сторожа, в том числе при сбое; срок жизни стенда при этом не меняется. Если сторожа нет, он запускается на полный срок. Если поставить таймеры не удалось, команда сообщает об этом, оставляет файл `unarmed-alarm` (виден в `status`) и завершается ошибкой; повторить вручную — `stand.sh ФОРМА WORKSPACE rearm`.

## Кампании на одном workspace

`s2`, `s2f`, `s2q` и другие делят workspace `htap-cdc4` и идентификаторы шагов. Состояние хранит имя кампании, которая его начала; другая кампания получает отказ во всех командах, кроме `estimate`, `attach` и `down`. Выходы: довести первую кампанию до конца, снести стенд (`campaign.sh ИМЯ down`, работает из любой кампании workspace и освобождает его) или отложить состояние (`campaign.sh ВЛАДЕЛЕЦ archive`, стенд не трогается). Состояние, записанное старой версией без имени, закрепляется командой `adopt`.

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

Статические проверки без docker: `bench/aws/tests/static.sh`. Он запускает в том числе `tests/stand_test.sh` (настоящий `stand.sh` с подменами terraform, aws, ansible и ssh: привязка к учётной записи, таймеры после `resize`, опознание сторожа, сохранение переменных terraform) и `tests/campaign_test.sh` (настоящий `campaign.sh` с подменой стенда на bash: окончания фаз, владелец состояния, повторные пробы gate, порядок проверки бюджета времени). Оба можно запускать отдельно.

`demo.sh data-destroy` удаляет все версии объектов и маркеры удаления бакета набора данных (на бакете включено версионирование), пачками до 1000, и только после проверки тега `cluster`; учётной записи нужны права `s3:ListBucketVersions` и `s3:DeleteObjectVersion`. `preflight.sh` требует terraform не старше 1.9.0.
