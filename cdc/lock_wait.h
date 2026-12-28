#pragma once

#include <algorithm>
#include <chrono>
#include <cstdint>
#include <functional>
#include <string>
#include <tuple>

namespace myduck::cdc
{

inline std::chrono::milliseconds ReconnectPause(uint64_t failures)
{
  uint64_t delay = 100;
  for (uint64_t i = 1; i < failures && delay < 5000; ++i) delay *= 2;
  return std::chrono::milliseconds(std::min<uint64_t>(delay, 5000));
}

class ReaderProgress
{
public:
  ReaderProgress(const std::string &file, uint64_t position) : file_(file), position_(position) {}
  void Connected() { advanced_ = false; }
  bool Received(const std::string &file, uint64_t position, bool heartbeat)
  {
    const auto before = std::make_tuple(file_.size(), std::cref(file_), position_);
    const auto now = std::make_tuple(file.size(), std::cref(file), position);
    const bool further = now > before;
    if (!further && !(heartbeat && now == before)) return false;
    if (further) { file_ = file; position_ = position; }
    advanced_ = true;
    const bool recovered = failures_ != 0;
    failures_ = 0;
    return recovered;
  }
  void Failed(std::chrono::steady_clock::time_point now) { if (!failures_++) since_ = now; }
  void Idle(std::chrono::steady_clock::duration waited) { if (failures_) since_ += waited; }
  bool Ended(std::chrono::steady_clock::time_point now)
  {
    if (advanced_) return false;
    Failed(now);
    return true;
  }
  std::chrono::steady_clock::duration Failing(std::chrono::steady_clock::time_point now) const
  {
    return failures_ ? now - since_ : std::chrono::steady_clock::duration::zero();
  }
  uint64_t Failures() const { return failures_; }

private:
  std::string file_;
  uint64_t position_, failures_ = 0;
  bool advanced_ = false;
  std::chrono::steady_clock::time_point since_;
};

inline std::chrono::milliseconds LockWaitBackoff(uint64_t attempts)
{
  uint64_t delay = 250;
  for (uint64_t i = 1; i < attempts && delay < 4000; ++i) delay *= 2;
  return std::chrono::milliseconds(std::min<uint64_t>(delay, 4000));
}

inline bool WaitsTooLong(std::chrono::steady_clock::duration waited) { return waited >= std::chrono::minutes(10); }

class LateWait
{
public:
  bool Turns(std::chrono::steady_clock::duration waited)
  {
    if (late_ || !WaitsTooLong(waited)) return false;
    return late_ = true;
  }
  bool Late() const { return late_; }
  void End() { late_ = false; }

private:
  bool late_ = false;
};

inline std::string JoinReasons(const std::string &source, const std::string &target)
{
  if (source.empty()) return target;
  return target.empty() ? source : source + "; the applier also waits: " + target;
}

}
