# cdc_switch

Заглушка для `tests/ansible.sh`: коллекция `ansible.mysql` с модулями
`mysql_query` и `mysql_variables`, которые вместо сервера читают и пишут
JSON-файл (его путь передаётся как `login_unix_socket`). Файл задаёт, как
«сервер» меняет `Duckdb_cdc_state` после `duckdb_cdc_enabled=ON/OFF`. На ней
задачи роли `cdc_plugin` (`enable.yml`, `stop.yml`, `resume.yml`) выполняются
без MariaDB. Каталог нужен, пока есть эти проверки в `tests/ansible.sh`.
