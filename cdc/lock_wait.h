#pragma once

#include <algorithm>
#include <chrono>
#include <cstdint>

namespace myduck::cdc
{

inline std::chrono::milliseconds LockWaitBackoff(uint64_t attempts)
{
  uint64_t delay = 250;
  for (uint64_t i = 1; i < attempts && delay < 4000; ++i) delay *= 2;
  return std::chrono::milliseconds(std::min<uint64_t>(delay, 4000));
}

}
