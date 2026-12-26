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

  FlushCounters flushed;
  flushed.Submit(3);
  Need(flushed.submitted == 1 && flushed.submitted_batches == 3);
  Need(flushed.flushes == 0 && flushed.batches == 0 && flushed.max_batches == 0);
  flushed.Commit(3);
  Need(flushed.flushes == 1 && flushed.batches == 3 && flushed.max_batches == 3);
  flushed.Submit(1);
  flushed.Commit(1);
  Need(flushed.flushes == 2 && flushed.batches == 4 && flushed.max_batches == 3);
  flushed.Submit(2);
  flushed.Fail();
  Need(flushed.flushes == 2 && flushed.batches == 4 && flushed.max_batches == 3);
  Need(flushed.submitted == 3 && flushed.failed == 1 && flushed.submitted_batches == 6);
  Need(flushed.submitted == flushed.flushes + flushed.failed);
  Need(flushed.submitted_batches == flushed.batches + 2);
  flushed.Submit(9);
  flushed.Fail();
  Need(flushed.max_batches == 3 && flushed.failed == 2 && flushed.submitted_batches == 15);
  flushed.Submit(5);
  flushed.Commit(5);
  Need(flushed.flushes == 3 && flushed.batches == 9 && flushed.max_batches == 5);
  Need(flushed.submitted == 5 && flushed.failed == 2 && flushed.submitted_batches == 20);
  Need(flushed.submitted == flushed.flushes + flushed.failed);
  Need(flushed.submitted_batches == flushed.batches + 2 + 9);

  auto phase= InjectionFromWorkers(1000, 400, {{600, 500}, {900, 700}, {100, 90}});
  Need(phase.wall_us == 1000 && phase.wait_us == 400);
  Need(phase.cpu_us == 1290 && phase.busy_us == 1600 && phase.slowest_us == 900);
  Need(phase.slices == 3);
  Need(phase.wait_us <= phase.wall_us);
  Need(phase.busy_us >= phase.slowest_us);
  auto clamped= InjectionFromWorkers(500, 800, {{400, 300}});
  Need(clamped.wall_us == 500 && clamped.wait_us == 500);
  Need(clamped.wait_us <= clamped.wall_us);
  auto empty= InjectionFromWorkers(0, 0, {});
  Need(empty.wall_us == 0 && empty.wait_us == 0 && empty.cpu_us == 0 &&
       empty.busy_us == 0 && empty.slowest_us == 0 && empty.slices == 0);
  auto io= InjectionFromWorkers(900, 0, {{900, 0}, {800, 0}});
  Need(io.cpu_us == 0 && io.busy_us == 1700 && io.slowest_us == 900);

  {
    using clock= std::chrono::steady_clock;
    const auto start= clock::now();
    const auto ms= [](int n) { return std::chrono::milliseconds(n); };
    auto early= InjectionSpanFromFinish(start, start + ms(100), {start + ms(2)});
    Need(early.wall_us == 2000 && early.wait_us == 0);
    auto parallel= InjectionSpanFromFinish(start, start + ms(10), {start + ms(8), start + ms(30), start + ms(20)});
    Need(parallel.wall_us == 30000 && parallel.wait_us == 20000);
    auto blocked= InjectionSpanFromFinish(start, start, {start + ms(5)});
    Need(blocked.wall_us == 5000 && blocked.wait_us == 5000);
    auto none= InjectionSpanFromFinish(start, start + ms(4), {});
    Need(none.wall_us == 0 && none.wait_us == 0);
  }
  auto serial= InjectionFromWorkers(750, 750, {{740, 600}});
  Need(serial.slices == 1 && serial.wait_us == serial.wall_us);
  VolumeCounters volume;
  RowCounts insert_rows;
  insert_rows.images= 3;
  insert_rows.changes= 3;
  volume.Decode(insert_rows);
  RowCounts update_rows;
  update_rows.images= 4;
  update_rows.changes= 2;
  volume.Decode(update_rows);
  RowCounts unknown_rows;
  unknown_rows.unknown= 2;
  volume.Decode(unknown_rows);
  Need(volume.row_events == 7 && volume.row_changes == 5 && volume.row_events_unknown == 2);
  Need(volume.row_events >= volume.row_changes && volume.row_changes >= 0);
  volume.Receive(100, 148);
  volume.Receive(0, 48);
  Need(volume.transactions == 2 && volume.payload_bytes == 100 && volume.framed_bytes == 196);
  Need(volume.framed_bytes >= volume.payload_bytes);
  volume.Stage(4096);
  Need(volume.staged_statement_bytes == 4096);

  Need(BacklogRecords(10, 4) == 6);
  Need(BacklogRecords(10, 10) == 0);
  Need(BacklogRecords(0, 0) == 0);
  Need(BacklogRecords(4, 10) == 0);
  uint64_t received= 0, applied= 0;
  for (uint64_t i= 0; i < 64; ++i)
  {
    received+= 3;
    const uint64_t backlog= BacklogRecords(received, applied);
    Need(backlog == received - applied && backlog <= received);
    if (i % 2)
      applied+= 2;
    Need(BacklogRecords(received, applied) <= backlog || applied >= received);
  }
  applied= received;
  Need(BacklogRecords(received, applied) == 0);

  StatusEpoch epoch;
  Need(epoch.Value() == 0);
  for (uint64_t i= 1; i < 1000; ++i)
    Need(epoch.Publish() == i && epoch.Value() == i);

  ApplyTimings timings;
  timings.AddInjection(serial);
  Need(StagedBytes(100, 0) == 100 && StagedBytes(100, 2) == 356);
  Need(timings.injection_us == timings.injection_wait_us && timings.injection_us == 750);
  Need(timings.injection_cpu_us == 600 && timings.injection_busy_us == 740);
  Need(timings.injection_slowest_worker_us == 740 && timings.injection_slices == 1);

  timings.AddInjection(phase);
  Need(timings.injection_us == 1750 && timings.injection_wait_us == 1150);
  Need(timings.injection_cpu_us == 1890 && timings.injection_busy_us == 2340);
  Need(timings.injection_slowest_worker_us == 900 && timings.injection_slices == 4);
  Need(timings.injection_wait_us <= timings.injection_us);
  Need(timings.injection_busy_us >= timings.injection_slowest_worker_us);
  timings.AddInjection(InjectionFromWorkers(200, 0, {{180, 170}}));
  Need(timings.injection_us == 1950 && timings.injection_wait_us == 1150);
  Need(timings.injection_slowest_worker_us == 900 && timings.injection_slices == 5);
  timings.AddInjection(InjectionFromWorkers(0, 0, {}));
  Need(timings.injection_us == 1950 && timings.injection_slices == 5);
  return 0;
}
