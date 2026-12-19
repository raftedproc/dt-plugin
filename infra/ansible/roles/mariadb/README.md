# mariadb

Устанавливает MariaDB 13.2.1, настраивает source или replica, создаёт
пользователей и проверяет binlog/SSL. Конфиг валидируется через
`mariadbd --defaults-file=/etc/mysql/my.cnf --help` до перезапуска.

| Переменная | По умолчанию | Назначение |
|---|---|---|
| `mariadb_mode` | `cdc_node_role` | `source` или `replica` |
| `mariadb_install_packages` | `true` | ставить пакеты |
| `mariadb_manage_service` | `true` | управлять systemd (в Docker `false`) |
| `mariadb_container_name` | `""` | контейнер для restart-handler локального стенда |
| `mariadb_source_profile` | `article_arm` | профиль source (`article_arm`, `fast_x86`) |
| `mariadb_source_tuning` | профиль | buffer pool, log size, IO capacity |
| `mariadb_source_binlog_space_limit` | `150G` | лимит binlog |
| `mariadb_source_max_connections` | `5000` | max_connections |
| `mariadb_prepare_settings_tool` | `/usr/local/sbin/cdc-prepare-settings` | помощник на source: `lower`, `durable`, `flush`, `wait-dirty`, `restore`; плей source вызывает `restore` перед проверками, чтобы оборванный `prepare` не оставил `doublewrite=OFF` |
| `mariadb_replica_buffer_pool_size` | `1G` | buffer pool реплики |
| `mariadb_cdc_user_host` | `%` | host пользователя `duckdb_cdc` (на AWS — private IP реплики) |
| `mariadb_socket` | `/run/mysqld/mysqld.sock` | сокет для ansible.mysql |
| `mariadb_validate_config` | `true` | проверять конфиг перед restart |

Пользователи и пароли задаются в `group_vars/all.yml`/`secrets.yml`; роль
не содержит паролей по умолчанию. Проверка требует 13.2.1, `log_bin=1`,
`ROW`, `FULL`, `CRC32`, `have_ssl=YES`.