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

inline bool WaitsTooLong(std::chrono::steady_clock::duration waited) { return waited >= std::chrono::minutes(10); }

inline std::chrono::milliseconds ReconnectPause(uint64_t failures)
{
  uint64_t delay = 100;
  for (uint64_t i = 1; i < failures && delay < 5000; ++i) delay *= 2;
  return std::chrono::milliseconds(std::min<uint64_t>(delay, 5000));
}

}
