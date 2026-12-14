# cdc-bench-infra

Инфраструктура и стенды для замеров MariaDB + плагина DuckDB + CDC-плагина: локально на homelab и на AWS.

Всё, что можно автоматизировать, автоматизировано: Terraform поднимает машины, Ansible настраивает серверы, `local/` даёт тот же стенд в контейнерах. Bash остался только там, где он уместен — обёртки запуска и legacy-скрипты в `deploy/`.

## Что здесь есть

| Каталог | Что внутри |
|---|---|
| `terraform/` | модуль `bench-cluster` + формы кластеров (`envs/arm-article`, `fast-x86`, `one-node`, `build`); состояние и бэкенд настраиваются, никаких чужих путей |
| `ansible/` | роли `common`, `mariadb`, `duckdb_engine`, `cdc_plugin`, `proxysql`, `bench`, `collect`; плейбуки `site.yml` (AWS), `local.yml` (homelab), `engine.yml`, `cdc.yml`, `bench.yml`, `teardown.yml`. Подробности — [ansible/README.md](ansible/README.md) |
| `local/` | docker compose для локального стенда: source, replica с движком DuckDB, ProxySQL, клиент; `up.sh`/`down.sh`/`reset.sh`/`status.sh`/`check-routing.sh`. Подробности — [local/README.md](local/README.md) |
| `bench/` | харнессы замеров: `run_cdc_apply.sh` (live / drain / paced), `run_proxysql.sh` (сценарии A–E), `run_queries.sh`, `branching/` (бранчинг-копии); сэмплер статусов, `summarize.py`. Подробности — [bench/README.md](bench/README.md) |
| `scripts/` | `check-secrets.sh` (утечки ключей и паролей), `check-repo.sh` (fmt, syntax, yaml, compose) |
| `tests/` | смоук-набор: `tests/smoke.sh` проверяет terraform, ansible, yaml, compose и секреты за минуту |
| `deploy/`, `measure/` | legacy-скрипты прошлых замеров; сохраняются как источник логики, в работу не идут |
| `docs/` | `bench.md` (методика, статистика, результаты, тогглы, план AWS), `stand.md` (стенд и ревизия legacy), `branching.md` (бранчинг: план и первые результаты, Btrfs и XFS), `demo-contract.md` (договорённости демо), `pr24.md` (PR движка), `reviews.md` (архив независимых ревью), `patches/` |

## Документы: правило

Новый `.md` не заводится под задачу. Всё, что относится к методике, статистике, результатам, тогглам и плану AWS-замеров, идёт в `docs/bench.md` (§1 «Методика», §2 «Статистика», §5 «Результаты», §6 «Замер тогглов», §7 «План замеров на AWS»); стенд и legacy-инфраструктура — в `docs/stand.md` (§1 — стенд, §2 — ревизия legacy); бранчинг — в `docs/branching.md`; PR движка — в `docs/pr24.md`. Отдельные файлы остаются только там, где они уже есть: отчёты ревью в `docs/reviews.md` (это архив с доказательствами) и `demo-contract.md` (внешний документ для Александра).

Причина: каждый лишний файл — это ещё одно место, где числа и версии расходятся с кодом. Проверка ссылок и `scripts/check-repo.sh --only markdown` не ловят смысловые расхождения. Внутри `docs/` ссылайтесь на раздел, а не на строку: `bench.md` §5.2, а не `bench.md:123-140` — номера строк после слияний и перестроек не сопоставить. Номера строк допустимы только для внешних артефактов (документы в дереве движка, код).



## Быстрый старт

```bash
make help          # список целей
make check         # секреты + локальные линтеры + смоук

# локальный стенд на homelab
make local-up      # поднимет source, replica с DuckDB, ProxySQL, client
make local-down
make local-reset   # снести вместе с данными

# AWS: сначала план, потом apply (нужен TF_WORKSPACE и свой IP)
make plan  ENV=arm-article TF_WORKSPACE=htap-cdc4
make apply ENV=arm-article TF_WORKSPACE=htap-cdc4
make destroy ENV=arm-article TF_WORKSPACE=htap-cdc4
```

## Стенд

Три машины, как в статье DBTrail:

```
  sysbench ──► source (MariaDB 13.2.1)  ──binlog──►  replica (MariaDB 13.2.1 + DuckDB)  ◄── отчёты
                    │                                          ▲
                    └──────────►  ProxySQL  ◄───────────────────┘   клиент решает, куда идти
```

| Роль | Локально | AWS (`arm-article`) |
|---|---|---|
| source | `mariadb:13.2.1`, `127.0.0.1:13306` | `m7g.2xlarge`, gp3 3000/125 |
| replica | `mariadb:13.2.1` + движок DuckDB, `127.0.0.1:13307` | `m7g.2xlarge`, gp3 3000/125 |
| proxysql | `proxysql:3.0.13`, `127.0.0.1:16033` (MySQL) и `127.0.0.1:16032` (admin) | ставится на `client` ролью `proxysql` |
| client | контейнер с sysbench 1.0.20, mariadb-client и Python; ProxySQL — отдельный сервис | `m7g.xlarge` |

Локальный стенд собирается из `ubuntu:24.04` и репозитория `archive.mariadb.org/mariadb-13.2.1`, а не из официального образа: официальный `mariadb:13.2.1` — это RC на Ubuntu 26.04, а движок и прошлые замеры привязаны к пакетам 24.04. Порты по умолчанию публикуются только на `127.0.0.1`; `LOCAL_BIND_ADDR=0.0.0.0` открывает их в LAN вместе с admin-портом ProxySQL — подробности в [local/README.md](local/README.md).

## Порядок работы

1. `local/up.sh` — поднять локальный стенд.
2. `ansible-playbook -i ansible/inventories/local/hosts.yml ansible/playbooks/local.yml` — настроить его теми же ролями, что и AWS.
3. Прогон на локальном стенде (быстрая проверка гипотез).
4. `terraform apply` + `site.yml` — то же на AWS, чтобы числа были сравнимы с прошлыми.
5. `docs/` — результаты; сырые данные в `local/artifacts` (в git не попадают).

## Правила

- **Секретов в репозитории нет.** Пароли генерируются на хосте (`openssl rand`), файлы `secrets.yml`, `client_env.sh`, `*.env`, `*.pem`, `*.tfstate` закрыты в `.gitignore`. Проверка: `make secrets` (в CI тоже).
- **Идемпотентность обязательна.** Повторный прогон Ansible и повторный `local/up.sh` не должны ничего менять.
- **Одна версия.** Сервер — MariaDB 13.2.1 везде: локально, на AWS, в документации.
- **Ничего не висит.** После AWS-прогона `make destroy`; стенд не держим постоянно.
- **Проверки перед коммитом:** `make check`.

## CI и локальные проверки

`make check` — это `secrets lint test`: `scripts/check-secrets.sh`, локальные
линтеры (yaml, shellcheck по всему дереву, `terraform fmt -check`) и
`tests/smoke.sh`. Markdown проверяется так же, как в CI, —
`bash scripts/check-repo.sh --only markdown`; цель `make lint-md` — заглушка,
пока в дереве нет `scripts/check-md.py` (она печатает `SKIP`).

`.github/workflows/ci.yml` гоняет свой набор: права и синтаксис
`scripts/*.sh`, shellcheck для `scripts/*.sh`, `check-secrets.sh`,
`check-repo.sh`, офлайн-смоук `tests/smoke.sh`, смоук харнесса
`bench/tests/smoke.sh` и юнит-тесты статистики. Наборы с `make check`
пересекаются, но не совпадают: `make check` не запускает смоук харнесса и
statistics-тесты, а CI проверяет не все файлы, которые видит `make lint`.
AWS-кредов и `apply` в CI нет — он только читает.

## Legacy

`deploy/` (41 bash-скрипт, 5 python, 2 lua) и `measure/` — скрипты прошлых замеров без идемпотентности и с захардкоженными путями. Они сохранены как источник логики для ролей; разбор по каждому файлу — в [docs/stand.md](docs/stand.md). Новый код туда не добавляем.
