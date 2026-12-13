# cdc-bench-infra

Инфраструктура и стенды для замеров MariaDB + плагина DuckDB + CDC-плагина: локально на homelab и на AWS.

Всё, что можно автоматизировать, автоматизировано: Terraform поднимает машины, Ansible настраивает серверы, `local/` даёт тот же стенд в контейнерах. Bash остался только там, где он уместен — обёртки запуска и legacy-скрипты в `deploy/`.

## Что здесь есть

| Каталог | Что внутри |
|---|---|
| `terraform/` | модуль `bench-cluster` + формы кластеров (`envs/arm-article`, `fast-x86`, `one-node`, `build`); состояние и бэкенд настраиваются, никаких чужих путей |
| `ansible/` | роли `common`, `mariadb`, `duckdb_engine`, `cdc_plugin`, `proxysql`, `bench`, `collect`; плейбуки `site.yml` (AWS), `local.yml` (homelab), `engine.yml`, `cdc.yml`, `bench.yml`, `teardown.yml`. Подробности — [ansible/README.md](ansible/README.md) |
| `local/` | docker compose для локального стенда: source, replica с движком DuckDB, ProxySQL, клиент; `up.sh`/`down.sh`/`reset.sh`/`status.sh`/`check-routing.sh`. Подробности — [local/README.md](local/README.md) |
| `scripts/` | `check-secrets.sh` (утечки ключей и паролей), `check-repo.sh` (fmt, syntax, yaml, compose) |
| `tests/` | смоук-набор: `tests/smoke.sh` проверяет terraform, ansible, yaml, compose и секреты за минуту |
| `deploy/`, `measure/` | legacy-скрипты прошлых замеров; сохраняются как источник логики, в работу не идут |
| `docs/` | `local-stand.md` (стенд с нуля), `bench-methodology.md` (методика замеров), `measurements-local.md` (результаты локальных прогонов), `features-local-bench.md` (план замера тогглов), `proxysql-routing.md` (как ProxySQL выбирает hostgroup), `gpu-analytica-bench.md` (план GPU-замера, переезжает в `liqlos/duckdb-gpu-bench`), `infra-review.md` (ревизия legacy), `CDC_APPLY_SPEED_AWS_PLAN.md` (план замеров на AWS), `reviews/` (независимые ревью) |

## Быстрый старт

```bash
make help          # список целей
make check         # секреты + линтеры + смоук (то же, что в CI)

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
| source | `mariadb:13.2.1`, порт 13306 | `m7g.2xlarge`, gp3 3000/125 |
| replica | `mariadb:13.2.1` + движок DuckDB, порт 13307 | `m7g.2xlarge`, gp3 3000/125 |
| client | контейнер с sysbench и ProxySQL | `m7g.xlarge` |

Локальный стенд собирается из `ubuntu:24.04` и репозитория `archive.mariadb.org/mariadb-13.2.1`, а не из официального образа: официальный `mariadb:13.2.1` — это RC на Ubuntu 26.04, а движок и прошлые замеры привязаны к пакетам 24.04.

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

## CI

`.github/workflows/ci.yml`: проверка прав на скриптах, shellcheck, `check-secrets.sh`, `check-repo.sh`. Никаких AWS-кредов и `apply` — CI только читает.

## Legacy

`deploy/` (41 bash-скрипт, 5 python, 2 lua) и `measure/` — скрипты прошлых замеров без идемпотентности и с захардкоженными путями. Они сохранены как источник логики для ролей; разбор по каждому файлу — в [docs/infra-review.md](docs/infra-review.md). Новый код туда не добавляем.
