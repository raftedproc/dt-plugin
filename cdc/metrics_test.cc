#include "metrics.h"
#include "applier.h"

#include <stdexcept>
#include <vector>

using namespace myduck::cdc;

static void Need(bool ok)
{
  if (!ok)
    throw std::runtime_error("CDC metrics test failed");
}

static std::string Event(unsigned type, uint32_t timestamp)
{
  std::string event(19, 0);
  event[4]= type;
  event[9]= 19;
  for (unsigned i= 0; i < 4; ++i)
    event[i]= (timestamp >> (8 * i)) & 255;
  return event;
}

int main()
{
  auto format= Event(15, 4000000000U);
  auto rotate= Event(4, 4000000001U);
  Need(PayloadTimes(format).oldest == 0);
  Need(PayloadTimes(format + rotate).commit == 0);
  auto payload= format + Event(162, 100) + Event(2, 101) + Event(23, 102) + Event(16, 103);
  auto times= PayloadTimes(payload);
  Need(times.oldest == 100 && times.commit == 103);
  auto ddl= PayloadTimes(format + Event(162, 110) + Event(2, 111));
  Need(ddl.oldest == 110 && ddl.commit == 111);
  Need(PayloadTimes(format + Event(23, 120)).commit == 0);
  Need(PayloadTimes(format + Event(16, 0)).oldest == 0);
  Need(PayloadTimes(format + Event(16, 0)).commit == 0);
  auto backwards= PayloadTimes(format + Event(162, 500) + Event(16, 400));
  Need(backwards.oldest == 400 && backwards.commit == 400);
  Need(PayloadTimes(Event(16, 0xabcdef12)).commit == 0xabcdef12);
  bool rejected= false;
  try { PayloadTimes(std::string(18, 0)); }
  catch (const std::runtime_error &) { rejected= true; }
  Need(rejected);
  rejected= false;
  try { auto bad= Event(16, 1); bad[9]= 20; PayloadTimes(bad); }
  catch (const std::runtime_error &) { rejected= true; }
  Need(rejected);

  Need(PendingAge(0, 100, 500) == "0");
  Need(PendingAge(1, 100, 500) == "400");
  Need(PendingAge(1, 0, 500) == "UNKNOWN");
  Need(PendingAge(1, 600, 500) == "0");
  Need(PendingAge(1, 100, 0) == "0");
  Need(ApplyLag(false, 0, 0, 500) == "UNKNOWN");
  Need(ApplyLag(false, 1, 100, 500) == "UNKNOWN");
  Need(ApplyLag(true, 0, 0, 500) == "0");
  Need(ApplyLag(true, 1, 0, 500) == "UNKNOWN");
  Need(ApplyLag(true, 1, 100, 500) == "400");

  PendingMetrics pending;
  pending.Add(41, format.size(), PayloadTimes(format));
  pending.Add(42, payload.size(), times);
  pending.Add(43, 77, ddl);
  Need(pending.Records() == 3);
  Need(pending.Bytes() == format.size() + payload.size() + 77);
  Need(pending.Oldest() == 100);
  Need(pending.AppliedThrough(41) == 0);
  Need(pending.Records() == 2 && pending.Oldest() == 100);
  Need(pending.AppliedThrough(42) == 103);
  Need(pending.Records() == 1 && pending.Bytes() == 77 && pending.Oldest() == 110);
  pending.Add(44, 99, {90, 95});
  Need(pending.Oldest() == 90);
  Need(pending.AppliedThrough(43) == 111);
  Need(pending.Oldest() == 90 && pending.Bytes() == 99);
  pending.Add(45, format.size(), {});
  Need(pending.AppliedThrough(45) == 95);
  Need(pending.Records() == 0 && pending.Bytes() == 0 && pending.Oldest() == 0);
  Need(pending.AppliedThrough(45) == 0);
  pending.Add(46, 1, {80, 81});
  pending.Add(47, 2, {80, 82});
  Need(pending.AppliedThrough(46) == 81 && pending.Oldest() == 80);
  Need(pending.AppliedThrough(47) == 82 && pending.Oldest() == 0);
  for (uint64_t i= 48; i < 10048; ++i)
    pending.Add(i, 3, {i, i});
  Need(pending.AppliedThrough(10046) == 10046);
  Need(pending.Oldest() == 10047 && pending.Bytes() == 3);
  Need(pending.AppliedThrough(10047) == 10047);
  Need(PendingAge(pending.Records(), pending.Oldest(), 20000) == "0");

  // A flush is one unit of work only after its COMMIT returned. The committed figures never move
  // on a launch, and a failed flush is counted once and apart.
  FlushCounters flushed;
  flushed.Submit(3);
  Need(flushed.submitted == 1 && flushed.submitted_batches == 3);
  Need(flushed.flushes == 0 && flushed.batches == 0 && flushed.max_batches == 0);
  flushed.Commit(3);
  Need(flushed.flushes == 1 && flushed.batches == 3 && flushed.max_batches == 3);
  flushed.Submit(1);
  flushed.Commit(1);
  Need(flushed.flushes == 2 && flushed.batches == 4 && flushed.max_batches == 3);
  // A flush of two batches whose COMMIT failed is sent but not committed, and it is counted once.
  flushed.Submit(2);
  flushed.Fail();
  Need(flushed.flushes == 2 && flushed.batches == 4 && flushed.max_batches == 3);
  Need(flushed.submitted == 3 && flushed.failed == 1 && flushed.submitted_batches == 6);
  // Every submitted flush is committed, failed or still in flight, and its batches follow it.
  Need(flushed.submitted == flushed.flushes + flushed.failed);
  Need(flushed.submitted_batches == flushed.batches + 2);
  // A failed flush of nine batches leaves the maximum of the committed flushes alone.
  flushed.Submit(9);
  flushed.Fail();
  Need(flushed.max_batches == 3 && flushed.failed == 2 && flushed.submitted_batches == 15);
  flushed.Submit(5);
  flushed.Commit(5);
  Need(flushed.flushes == 3 && flushed.batches == 9 && flushed.max_batches == 5);
  Need(flushed.submitted == 5 && flushed.failed == 2 && flushed.submitted_batches == 20);
  Need(flushed.submitted == flushed.flushes + flushed.failed);
  Need(flushed.submitted_batches == flushed.batches + 2 + 9);

  // The injection phase contains the applying thread's wait, so the wait can never exceed it, and
  // the workers' durations are a sum whose maximum is one of them.
  auto phase= InjectionFromWorkers(1000, 400, {{600, 500}, {900, 700}, {100, 90}});
  Need(phase.wall_us == 1000 && phase.wait_us == 400);
  Need(phase.cpu_us == 1290 && phase.busy_us == 1600 && phase.slowest_us == 900);
  Need(phase.slices == 3);
  Need(phase.wait_us <= phase.wall_us);
  Need(phase.busy_us >= phase.slowest_us);
  // A wait longer than the phase is a clock artefact: it is clamped instead of published.
  auto clamped= InjectionFromWorkers(500, 800, {{400, 300}});
  Need(clamped.wall_us == 500 && clamped.wait_us == 500);
  Need(clamped.wait_us <= clamped.wall_us);
  // An empty phase publishes zeros: no slices, no CPU time, no slowest worker.
  auto empty= InjectionFromWorkers(0, 0, {});
  Need(empty.wall_us == 0 && empty.wait_us == 0 && empty.cpu_us == 0 &&
       empty.busy_us == 0 && empty.slowest_us == 0 && empty.slices == 0);
  // A worker may burn no CPU time of its own while its slice still takes time: the sum is not a
  // lower bound of the phase.
  auto io= InjectionFromWorkers(900, 0, {{900, 0}, {800, 0}});
  Need(io.cpu_us == 0 && io.busy_us == 1700 && io.slowest_us == 900);

  // One slice without the pipeline gives the applying thread nothing else to do, so its wait is
  // the whole phase rather than a fraction of it.
  auto serial= InjectionFromWorkers(750, 750, {{740, 600}});
  Need(serial.slices == 1 && serial.wait_us == serial.wall_us);
  ApplyTimings timings;
  timings.AddInjection(serial);
  Need(timings.injection_us == timings.injection_wait_us && timings.injection_us == 750);
  Need(timings.injection_cpu_us == 600 && timings.injection_busy_us == 740);
  Need(timings.injection_slowest_worker_us == 740 && timings.injection_slices == 1);

  // Several phases accumulate, keep the slowest worker as a maximum and keep the wait inside the
  // phase total.
  timings.AddInjection(phase);
  Need(timings.injection_us == 1750 && timings.injection_wait_us == 1150);
  Need(timings.injection_cpu_us == 1890 && timings.injection_busy_us == 2340);
  Need(timings.injection_slowest_worker_us == 900 && timings.injection_slices == 4);
  Need(timings.injection_wait_us <= timings.injection_us);
  Need(timings.injection_busy_us >= timings.injection_slowest_worker_us);
  // A phase that never blocked the applying thread adds wall time without adding wait time.
  timings.AddInjection(InjectionFromWorkers(200, 0, {{180, 170}}));
  Need(timings.injection_us == 1950 && timings.injection_wait_us == 1150);
  Need(timings.injection_slowest_worker_us == 900 && timings.injection_slices == 5);
  // The published deltas are read once and cleared by the applier; adding a zero phase changes
  // nothing, so an idle pass cannot invent work.
  timings.AddInjection(InjectionFromWorkers(0, 0, {}));
  Need(timings.injection_us == 1950 && timings.injection_slices == 5);
  return 0;
}
