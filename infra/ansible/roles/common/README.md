# common

Базовая роль для всех узлов: пакеты, apt-репозиторий MariaDB 13.2.1,
sysctl и TLS-материал. Роль идемпотентна; все команды проверяют результат.

| Переменная | По умолчанию | Назначение |
|---|---|---|
| `common_install_packages` | `true` | ставить пакеты (в local-контейнерах `false`) |
| `common_base_packages` | список | базовые пакеты, sysbench, mariadb-client, python3-pymysql |
| `common_build_packages` | список | cmake/gcc/libmariadb-dev для сборки из исходников |
| `common_install_perf` | `true` | ставить `linux-tools-<kernel>` с fallback на generic |
| `common_install_mariadb_test` | source/replica при `common_tls_mode=mariadb_test` | ставить `mariadb-test` для std_data; при `generate` и `provided` не ставится |
| `common_tls_mode` | `mariadb_test` | `mariadb_test`, `generate`, `provided` |
| `common_tls_dir` | `/etc/mysql/tls` | куда кладутся `ca.pem`, `server-cert.pem`, `server-key.pem` |
| `common_sysctl_settings` | perf/kptr | настройки ядра; в Docker пустой словарь |
| `mariadb_version` | `13.2.1` | версия архива MariaDB |
| `mariadb_package_version` | `1:13.2.1+maria~ubu2404` | точная версия пакета |

Имена хостов: `common_manage_host_aliases` (по умолчанию включено, в `group_vars/local.yml`
выключено) записывает в `/etc/hosts` имена `source`, `replica`,
`proxysql` с приватными адресами, чтобы harness `bench/` находил узлы так же, как в docker.

TLS: `mariadb_test` копирует тестовые сертификаты из `mariadb-test/std_data`;
`generate` создаёт собственный CA и SAN-сертификат; `provided` ожидает готовые
файлы (Docker/CI).