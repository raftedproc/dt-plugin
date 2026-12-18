# Проверки репозитория

Два локальных скрипта и CI-обвязка, которые ловят утечки секретов и дешёвые
дефекты до того, как они попадут в `main`. Всё работает офлайн: ни AWS,
ни `terraform apply`, ни сети (кроме загрузки самих GitHub Actions).

| Файл | Назначение |
| --- | --- |
| `scripts/check-secrets.sh` | поиск секретов в рабочем дереве и в индексе git |
| `scripts/check-repo.sh` | terraform fmt, ansible syntax-check, разбор YAML, compose config, парность backticks в markdown |
| `.github/workflows/infra.yml` | те же проверки на push и pull request |
| `.pre-commit-config.yaml` | те же проверки локально перед коммитом |

## Быстрый старт

```bash
./scripts/check-secrets.sh     # 0 — чисто, 1 — есть находки
./scripts/check-repo.sh        # 0 — всё прошло или пропущено
```

Оба скрипта сами находят корень репозитория (`git rev-parse --show-toplevel`),
запускать можно из любого каталога. Нужны `bash` (3.2 или новее) и `git`.
Остальные инструменты опциональны.

## check-secrets.sh

### Что ищет

| Проверка | Что попадает | Уровень |
| --- | --- | --- |
| `pem_private_key` | заголовок PEM-ключа (`BEGIN … PRIVATE KEY` в броне) | CRIT |
| `ssh_private_key` | бронированный SSH-ключ (OpenSSH, RSA, DSA, EC) | CRIT |
| `putty_private_key` | файл PuTTY (`PuTTY-User-Key-File-…`) | CRIT |
| `key_phrase` | заголовок ключа без брони (частый след копипасты) | WARN |
| `aws_access_key_id` | идентификатор ключа AWS (AKIA/ASIA/… + 16 символов) | CRIT |
| `aws_secret_access_key_value` | значение `aws_secret_access_key` с непустым секретом | CRIT |
| `password_literal` | литерал после `PASSWORD=` в скрипте или шаблоне | CRIT |
| `identified_by_literal` | `IDENTIFIED BY` с паролем-литералом в SQL | CRIT |
| `yaml_password_literal` | паролеподобное значение в YAML (`db_password: ...`) | WARN |
| `secret_file_*` | файлы по маскам: `*.pem`, `*.key`, `*.p12`, `*.pfx`, `*.jks`, `*.ppk`, `id_rsa*`, `id_ed25519*`, `*.tfstate`, `*.env`, `secrets.yml`, `client_env.sh` | CRIT |

### Где ищет

* рабочее дерево: все файлы из индекса плюс неотслеживаемые, которые не
  исключены `.gitignore`;
* индекс git: содержимое подготовленных к коммиту блобов (ловит случай
  «добавил, потом удалил из рабочего дерева»);
* файлы, исключённые `.gitignore`, содержимым не сканируются — они и должны
  хранить локальные пароли. Но если такой файл существует, печатается
  предупреждение: он не должен попасть в индекс.

Файлы больше 2 МиБ пропускаются, бинарники игнорируются.

### Вывод

```text
CRIT  local/secrets.yml  [secret_file_committed] secret file in the git index: …
CRIT  deploy/app.sh:12  [password_literal] password literal in code or template: DB_PASSWORD=<redacted>
== check-secrets: 293 file(s) scanned, 1 critical, 0 warning(s) ==
FAIL: 1 critical finding(s)
```

Длинные последовательности символов в найденной строке заменяются на
`<redacted>`, чтобы секрет не уехал в лог CI целиком.

### Флаги

| Флаг | Действие |
| --- | --- |
| `--fix-hint` | печатать подсказки по устранению всегда, даже при чистом прогоне |
| `--strict` | предупреждения считать провалом |
| `--quiet` | только находки и итог |
| `--tree-only` | не смотреть индекс |
| `--index-only` | не смотреть рабочее дерево |
| `--include-ignored` | сканировать и то, что исключено `.gitignore` |
| `--max-bytes N` | порог размера файла |
| `--path DIR` | проверить другой каталог (например, чужой репозиторий) |

### Коды выхода

| Код | Значение |
| --- | --- |
| 0 | критичных находок нет (предупреждения допустимы, если не `--strict`) |
| 1 | есть критичные находки (или любые при `--strict`) |
| 2 | ошибка аргументов или окружения |

### Ложное срабатывание

Добавьте в строку маркер `secret-scan: allow` (по-английски, как и весь код)
и объясните причину в сообщении коммита:

```bash
# secret-scan: allow — пример в документации, не ключ
```

Заготовки (`REPLACE_ME`, `CHANGEME`, `xxx`, `__PLACEHOLDER__`, `example`) и
подстановки (`$VAR`, `${VAR}`, `{{ jinja }}`) не считаются находками.

## check-repo.sh

| Проверка | Команда | Пропуск (SKIP) |
| --- | --- | --- |
| `fmt` | `terraform fmt -check -recursive terraform` | нет `terraform` или нет `*.tf` |
| `ansible` | `ansible-playbook --syntax-check` по всем `ansible/playbooks/*.yml` (кроме `_*.yml`), запуск из `ansible/`, чтобы подхватился `ansible.cfg` | нет `ansible-playbook` или не установлены коллекции (`community.docker` и т. п.) |
| `yaml` | `yaml.load` (PyYAML) по всем `*.yml` / `*.yaml`, с терпимостью к тегам Ansible (`!vault`) | нет интерпретатора с PyYAML |
| `compose` | `docker compose config -q` по `local/compose*.y*ml` (или по YAML с ключом `services:`) | нет docker compose или нет compose-файла |
| `markdown` | парность backticks вне блоков кода и закрытость блоков в `*.md` | нет `*.md` |

```bash
./scripts/check-repo.sh                  # все проверки
./scripts/check-repo.sh --only yaml,fmt  # только выбранные
./scripts/check-repo.sh --quiet          # только провалы и итог
./scripts/check-repo.sh --only yaml local/compose.yaml  # файлы для yaml-проверки
```

`SKIP` означает «здесь не проверено», а не «чисто»: на машине без terraform
форматирование не проверяется, и это видно в выводе.

Коды выхода: `0` — всё прошло или пропущено, `1` — хотя бы одна проверка
упала, `2` — ошибка аргументов.

## CI

`.github/workflows/infra.yml` запускается на `push` в любую ветку, на
`pull_request` и вручную (`workflow_dispatch`). Один job, шаги:

1. `scripts/*.sh` должны быть исполняемыми — иначе шаг падает;
2. shellcheck (если есть в образе; на `ubuntu-latest` есть);
3. `scripts/check-secrets.sh`;
4. `scripts/check-repo.sh`.

AWS-креды не нужны и не запрашиваются: `permissions: contents: read`, никаких
`terraform apply`. Terraform ставится шагом `hashicorp/setup-terraform`,
PyYAML — по возможности, ansible в CI не ставится, поэтому `ansible`-проверка
там обычно печатает `SKIP` (локально она работает).

## pre-commit

```bash
pip install pre-commit
pre-commit install          # один раз на клон
pre-commit run --all-files  # прогнать по всему дереву вручную
```

| Хук | Что делает |
| --- | --- |
| `check-secrets` | `scripts/check-secrets.sh` по всему репозиторию |
| `terraform-fmt` | `terraform fmt` по изменённым `*.tf` / `*.tfvars` (без terraform — тихо пропускается) |
| `yaml-parse` | `scripts/check-repo.sh --only yaml` по изменённым YAML-файлам |
| `end-of-file-fixer` | завершающий перевод строки в конце файла |
| `trailing-whitespace` | убирает пробелы в конце строк |

Последние два хука переписывают файлы. На исторических `deploy/` и `measure/`
первый прогон `--all-files` может затронуть много строк: это ожидаемо,
смотрите diff или запускайте `pre-commit run --files <path>`.

## Если проверка сработала

1. Считать секрет скомпрометированным и **сначала** отозвать/сменить его:
   перевыпустить ключ AWS, сменить пароль БД, обновить SSH-ключ.
2. Убрать значение из репозитория: `git rm --cached <path>`, литерал заменить
   на переменную окружения, Ansible Vault или игнорируемый файл с `-e @…`.
3. Добавить маску в `.gitignore` (`.pem`, `.key`, `*.tfstate`, `secrets.env`, …).
4. Вычистить историю после ротации: `git filter-repo --path <path> --invert-paths`,
   затем force-push и предупредить всех, у кого есть клон.

Флаг `--fix-hint` печатает эту же памятку вместе с находками.

## Чего скрипты не делают

* не проверяют историю git — для этого нужен отдельный прогон `gitleaks` или
  `trufflehog` (регулярки ловят только текущее состояние);
* не ищут секреты по энтропии, поэтому случайный пароль без ключевого слова
  может проскочить;
* не проверяют `terraform validate` (нужен `init` и провайдеры) и не трогают
  AWS;
* не являются заменой ревью: чисто — это «не нашли известных шаблонов».

## Что уже учтено в этом репозитории

`local/secrets.yml`, `ansible/secrets.yml`, `local/.env`, `*.cnf` и
`inventories/aws/hosts.yml` исключены через `.gitignore` — локально для них
печатается предупреждение, но прогон остаётся зелёным. Как только такой файл
попадает в индекс, проверка становится красной.
