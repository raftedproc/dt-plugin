#include "applier.h"
#include "lock_wait.h"

#include <stdexcept>
#include <string>

using namespace myduck::cdc;

static void Need(bool value, const char *what)
{
  if (!value) throw std::runtime_error(std::string("lock wait test failed: ") + what);
}

int main()
{
  Need(IsLockConflict(1205), "1205 is a lock conflict");
  Need(IsLockConflict(1213), "1213 is a lock conflict");
  Need(!IsLockConflict(1296), "1296 is not a lock conflict");
  Need(!IsLockConflict(1180), "1180 is not a lock conflict");
  Need(!IsLockConflict(0), "0 is not a lock conflict");
  Need(LockWaitBackoff(0).count() == 250, "backoff before the first attempt");
  Need(ReconnectPause(0).count() == 100 && ReconnectPause(1).count() == 100 && ReconnectPause(3).count() == 400 &&
       ReconnectPause(50).count() == 5000, "the pause before a new connection grows");
  {
    const auto start = std::chrono::steady_clock::time_point();
    const auto at = [&](int seconds) { return start + std::chrono::seconds(seconds); };
    ReaderProgress progress("log.000001", 100);
    progress.Failed(at(0));
    Need(!progress.Received("log.000001", 100, false) && progress.Failures() == 1, "the first event of a connection is no progress");
    Need(progress.Received("log.000001", 100, true) && !progress.Failures(), "a heartbeat of an idle source ends the failures");
    progress.Failed(at(0));
    Need(progress.Received("log.000001", 300, false), "a transaction that arrives is progress before it ends");
    progress.Failed(at(10));
    Need(!progress.Received("log.000001", 200, false) && !progress.Received("log.000001", 300, false) &&
         !progress.Received("log.000001", 200, true), "the same part received again is no progress");
    progress.Failed(at(400));
    Need(!WaitsTooLong(progress.Failing(at(609))) && WaitsTooLong(progress.Failing(at(610))),
         "the time is counted from the first failure after the last progress");
    progress.Idle(std::chrono::seconds(100));
    Need(!WaitsTooLong(progress.Failing(at(709))) && WaitsTooLong(progress.Failing(at(710))),
         "time without attempts does not count");
    Need(progress.Received("log.000002", 4, false) && progress.Received("log.999999", 4, false) == false &&
         progress.Failing(at(1000)) == std::chrono::steady_clock::duration::zero(), "a later file is progress");
    progress.Connected();
    Need(progress.Ended(at(0)) && progress.Failures() == 1, "a stream that ends without progress is a failure");
    progress.Connected();
    progress.Received("log.1000000", 4, false);
    Need(!progress.Ended(at(1)) && !progress.Failures(), "a stream that ends after progress is not");
  }
  Need(LockWaitBackoff(1).count() == 250, "first backoff");
  Need(LockWaitBackoff(2).count() == 500, "second backoff");
  Need(LockWaitBackoff(3).count() == 1000, "third backoff");
  Need(LockWaitBackoff(4).count() == 2000, "fourth backoff");
  Need(LockWaitBackoff(5).count() == 4000, "fifth backoff reaches the cap");
  Need(LockWaitBackoff(6).count() == 4000, "backoff stays at the cap");
  Need(LockWaitBackoff(1000000).count() == 4000, "backoff after many attempts");

  const std::string leak = "INSERT INTO `d`.`t` VALUES ('secret literal')";
  const std::string described = SqlFailureMessage(1062, leak, "d.t");
  Need(described.find("secret") == std::string::npos && described.find("VALUES") == std::string::npos,
       "a failure message carries no SQL text");
  Need(described == "CDC applier: local SQL failed (errno 1062, INSERT) on d.t", "a failure message keeps the errno, the operation and the tables");
  Need(SqlFailureMessage(1205, "  alter table x add y", "") == "CDC applier: local SQL failed (errno 1205, ALTER)",
       "a failure message without tables");
  Need(SqlFailureMessage(1, "'x", "") == "CDC applier: local SQL failed (errno 1)", "a failure message without a keyword");

  int runs = 0, waits = 0;
  RetryLockConflicts([&](const std::string &) { ++waits; return true; }, [&] {
    if (++runs < 3) throw LockConflict(1205, "journal update timed out");
  });
  Need(runs == 3 && waits == 2, "a lock conflict is retried in place until the step succeeds");

  runs = 0, waits = 0;
  bool stopped = false;
  try
  {
    RetryLockConflicts([&](const std::string &) { return ++waits < 2; }, [&] {
      ++runs;
      throw LockConflict(1213, "deadlock");
    });
  }
  catch (const LockConflict &error)
  {
    stopped = error.code == 1213;
  }
  Need(stopped && runs == 2 && waits == 2, "a stopped wait rethrows the lock conflict");

  runs = 0, waits = 0;
  bool failed = false;
  try
  {
    RetryLockConflicts([&](const std::string &) { ++waits; return true; }, [&] {
      ++runs;
      throw std::runtime_error("not a lock");
    });
  }
  catch (const LockConflict &) {}
  catch (const std::runtime_error &) { failed = true; }
  Need(failed && runs == 1 && waits == 0, "other errors are not retried");

  runs = 0;
  stopped = false;
  try
  {
    RetryLockConflicts(LockRetry(), [&] { ++runs; throw LockConflict(1205, "no wait"); });
  }
  catch (const LockConflict &) { stopped = true; }
  Need(stopped && runs == 1, "without a wait the lock conflict propagates");
  return 0;
}
