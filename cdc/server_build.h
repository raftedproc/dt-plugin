#pragma once

namespace myduck::cdc
{

struct BuildFlavour
{
  bool debug;
  bool safe_mutex;
  bool asan;
  bool valgrind;
};

const char *BuildMismatch(const char *server_version, const char *plugin_version,
                          const BuildFlavour &plugin, void *(*lookup)(const char *));

}
