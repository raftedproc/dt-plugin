#define MYSQL_SERVER 1
#include <my_global.h>
#include "sql_class.h"
#include <mysql/plugin.h>
#include "plugin.h"

namespace myduck::cdc
{
duckdb_cdc_api_v1 daemon= {MYSQL_DAEMON_INTERFACE_VERSION,
                          DUCKDB_PLUGIN_API_VERSION,
                          sizeof(duckdb_cdc_api_v1), Shutdown};
}

maria_declare_plugin(duckdb_cdc)
{
    MYSQL_DAEMON_PLUGIN,
    &myduck::cdc::daemon,
    "DUCKDB_CDC",
    "MariaDB Foundation",
    "Batched binlog CDC into DuckDB",
    PLUGIN_LICENSE_GPL,
    myduck::cdc::Init,
    myduck::cdc::Deinit,
    PLUGIN_HEX_VERSION,
    myduck::cdc::status,
    myduck::cdc::variables,
    PLUGIN_VERSION DUCKDB_PLUGIN_API_TAG,
    MariaDB_PLUGIN_MATURITY_GAMMA
}
maria_declare_plugin_end;
