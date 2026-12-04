#pragma once

#include "plugin.h"

#include <cstdint>
#include <string>

namespace myduck::cdc
{

class EngineStage
{
public:
  static void SetWorker(bool active, unsigned worker, uint64_t base, uint64_t generation)
  {
    EngineApi()->stage_set_worker(active ? 1 : 0, worker, base, generation);
  }
  static void RequestMerge(uint64_t generation) { EngineApi()->stage_request_merge(generation); }
  static bool TakeMerge(uint64_t &generation) { return EngineApi()->stage_take_merge(&generation) != 0; }
  static bool Clear(uint64_t generation, std::string &error)
  {
    char buffer[1024] = {0};
    if (!EngineApi()->stage_clear(generation, buffer, sizeof(buffer))) return false;
    error = buffer;
    return true;
  }
  static bool ClearAll(std::string &error)
  {
    char buffer[1024] = {0};
    if (!EngineApi()->stage_clear_all(buffer, sizeof(buffer))) return false;
    error = buffer;
    return true;
  }
};

}
