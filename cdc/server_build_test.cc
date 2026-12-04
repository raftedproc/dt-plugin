#include "server_build.h"

#include <cstring>
#include <iostream>
#include <stdexcept>
#include <string>

namespace
{
const char *present;

void *Lookup(const char *name)
{
  return present && !strcmp(name, present) ? const_cast<char *>(name) : nullptr;
}

void Check(const char *server, const myduck::cdc::BuildFlavour &plugin, const char *symbol, const char *expected)
{
  present= symbol;
  const char *got= myduck::cdc::BuildMismatch(server, "11.4.14-MariaDB", plugin, Lookup);
  if (expected ? !got || strcmp(got, expected) : got != nullptr)
    throw std::runtime_error(std::string("server build check for ") + server + ": expected " +
                             (expected ? expected : "match") + ", got " + (got ? got : "match"));
}
}

int main()
{
  const myduck::cdc::BuildFlavour release{false, false, false, false};
  const myduck::cdc::BuildFlavour debug{true, true, false, false};
  Check("11.4.14-MariaDB", release, nullptr, nullptr);
  Check("11.4.14-MariaDB-ubu2404-log", release, nullptr, nullptr);
  Check("11.4.14-MariaDB-debugger", release, nullptr, nullptr);
  Check("11.4.15-MariaDB", release, nullptr, "version");
  Check("11.4.14-MariaDBx", release, nullptr, "version");
  Check("11.4.14-MariaDB-ubu2404-debug-log", release, nullptr, "debug");
  Check("11.4.14-MariaDB-ubu2404", release, "_db_enter_", "debug");
  Check("11.4.14-MariaDB-ubu2404", release, "safe_mutex_lock", "safe mutex");
  Check("11.4.14-MariaDB-asan", release, nullptr, "asan");
  Check("11.4.14-MariaDB", release, "__asan_init", "asan");
  Check("11.4.14-MariaDB-valgrind", release, nullptr, "valgrind");
  Check("11.4.14-MariaDB-embedded", release, nullptr, "embedded");
  Check("11.4.14-MariaDB-debug", debug, "_db_enter_", "safe mutex");
  Check("11.4.14-MariaDB", debug, nullptr, "debug");
  std::cout << "server build tests passed\n";
  return 0;
}
