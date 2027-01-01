#pragma once

#include "duckdb_plugin_api.h"

#include <string>
struct st_mysql_sys_var;
struct st_mysql_show_var;

namespace myduck
{
namespace cdc
{

int Init(void *);
int Deinit(void *);
void Shutdown();
void WarnPositionCompaction(const char *error);
void NoteSkippedDdl(const std::string &statement, bool changes_queries);
void NoteForeignKeys(const std::string &message, bool warning);
bool CompactionRuns();
void WarnDdlMarker(const char *directory);
void WarnDdlMarkerClear(const char *error);
void WarnSourceDefinition(const std::string &table, const char *error);
const duckdb_engine_api_v1 *EngineApi();
extern duckdb_cdc_api_v1 daemon;
extern st_mysql_sys_var *variables[];
extern st_mysql_show_var status[];

}
}
