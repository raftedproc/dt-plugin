#include "server_build.h"

#include <cstring>

namespace myduck::cdc
{

static bool HasToken(const char *suffix, const char *token)
{
  size_t length= strlen(token);
  for (const char *p= suffix; (p= strchr(p, '-')); p++)
    if (!strncmp(p + 1, token, length) && (p[1 + length] == '-' || !p[1 + length]))
      return true;
  return false;
}

const char *BuildMismatch(const char *server_version, const char *plugin_version,
                          const BuildFlavour &plugin, void *(*lookup)(const char *))
{
  size_t length= strlen(plugin_version);
  if (strncmp(server_version, plugin_version, length) ||
      (server_version[length] && server_version[length] != '-'))
    return "version";
  const char *suffix= server_version + length;
  if ((lookup("_db_enter_") || HasToken(suffix, "debug")) != plugin.debug)
    return "debug";
  if ((lookup("safe_mutex_lock") != nullptr) != plugin.safe_mutex)
    return "safe mutex";
  if ((lookup("__asan_init") || HasToken(suffix, "asan")) != plugin.asan)
    return "asan";
  if (HasToken(suffix, "valgrind") != plugin.valgrind)
    return "valgrind";
  if (HasToken(suffix, "embedded"))
    return "embedded";
  return nullptr;
}

}
