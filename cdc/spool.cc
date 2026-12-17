#include "spool.h"
#include "crc32.h"

#include <algorithm>
#include <cerrno>
#include <cstdio>
#include <cstring>
#include <deque>
#include <dirent.h>
#include <fcntl.h>
#include <mutex>
#include <stdexcept>
#include <string_view>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>
#include <utility>
#include <utility>

namespace myduck::cdc
{
namespace
{
constexpr uint64_t HEADER = SPOOL_RECORD_HEADER_BYTES, SEGMENT = 16ULL << 20, MAX_RECORD = 256ULL << 20, READ_RANGE = 4ULL << 20;

void Require(bool ok, const char *message)
{
  if (!ok) throw std::runtime_error(std::string("CDC spool: ") + message);
}

struct Fd
{
  int value;
  explicit Fd(int fd = -1) : value(fd) {}
  ~Fd() { if (value >= 0) close(value); }
  Fd(const Fd &) = delete;
  Fd &operator=(const Fd &) = delete;
  void reset(int fd)
  {
    if (value >= 0) close(value);
    value = fd;
  }
};

void Put(std::string &out, uint64_t value, unsigned bytes = 8)
{
  for (unsigned i = 0; i < bytes; ++i) out.push_back(static_cast<char>(value >> (i * 8)));
}

uint64_t Get(const std::string &in, size_t offset, unsigned bytes = 8)
{
  uint64_t value = 0;
  for (unsigned i = 0; i < bytes; ++i) value |= uint64_t(static_cast<unsigned char>(in[offset + i])) << (i * 8);
  return value;
}

uint64_t GetAt(const char *in, size_t offset, unsigned bytes = 8)
{
  uint64_t value = 0;
  for (unsigned i = 0; i < bytes; ++i) value |= uint64_t(static_cast<unsigned char>(in[offset + i])) << (i * 8);
  return value;
}

void Sync(int fd) { Require(fsync(fd) == 0, "fsync failed"); }

void Write(int fd, const std::string &data)
{
  size_t done = 0;
  while (done < data.size())
  {
    ssize_t n = write(fd, data.data() + done, data.size() - done);
    if (n < 0 && errno == EINTR) continue;
    Require(n > 0, "write failed");
    done += static_cast<size_t>(n);
  }
}

std::string Read(int fd, uint64_t offset, size_t size)
{
  std::string data(size, '\0');
  size_t done = 0;
  while (done < size)
  {
    ssize_t n = pread(fd, &data[done], size - done, static_cast<off_t>(offset + done));
    if (n < 0 && errno == EINTR) continue;
    Require(n > 0, "read failed");
    done += static_cast<size_t>(n);
  }
  return data;
}

void ReadInto(int fd, uint64_t offset, size_t size, std::string &data)
{
  if (data.size() < size) data.resize(size);
  size_t done = 0;
  while (done < size)
  {
    ssize_t n = pread(fd, &data[done], size - done, static_cast<off_t>(offset + done));
    if (n < 0 && errno == EINTR) continue;
    Require(n > 0, "read failed");
    done += static_cast<size_t>(n);
  }
}

uint64_t FileSize(int fd)
{
  struct stat st{};
  Require(fd >= 0 && fstat(fd, &st) == 0, "cannot stat file");
  Require(S_ISREG(st.st_mode) && st.st_uid == geteuid() &&
          (st.st_mode & 07777) == 0600 && st.st_nlink == 1, "unsafe file ownership, type or permissions");
  Require(st.st_size >= 0, "invalid file size");
  return static_cast<uint64_t>(st.st_size);
}

std::string SegmentName(uint64_t sequence)
{
  char name[40];
  std::snprintf(name, sizeof(name), "spool-%020llu.log", static_cast<unsigned long long>(sequence));
  return name;
}

std::vector<std::string> Names(int directory)
{
  DIR *dir = fdopendir(openat(directory, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC));
  Require(dir != nullptr, "cannot list directory");
  std::vector<std::string> names;
  try
  {
    errno = 0;
    while (auto *entry = readdir(dir))
    {
      std::string name(entry->d_name);
      if (name.compare(0, 6, "spool-") == 0)
      {
        Require(name.size() == 30 && name.substr(26) == ".log" &&
                name.find_first_not_of("0123456789", 6) == 26, "unrecognized segment name");
        names.push_back(name);
      }
    }
    Require(errno == 0, "directory read failed");
  }
  catch (...) { closedir(dir); throw; }
  closedir(dir);
  std::sort(names.begin(), names.end());
  return names;
}
}

struct Spool::Impl
{
  struct SegmentInfo { std::string name; uint64_t last, bytes; };
  struct Entry { uint64_t sequence, offset, size; std::string segment; };
  Fd directory, lock, active;
  mutable std::mutex mutex;
  std::mutex append_mutex;
  std::vector<SegmentInfo> segments;
  std::deque<Entry> entries;
  uint64_t bytes = 0, last = 0, limit = 0;
  // Resident bytes of the in-memory index, maintained incrementally: the figure is published
  // with the status variables after every group, so recomputing it by walking the entries would
  // cost a pass over the whole backlog on the append path.
  uint64_t index_bytes = 0;
  bool failed = false;
  bool reuse_read_buffer = false;
  std::string read_buffer;
  uint64_t buffer_reads = 0, buffer_reused = 0, buffer_bytes = 0, buffer_runs = 0, buffer_shrinks = 0;
  size_t buffer_capacity = 0;

  // deque node overhead plus the entry itself plus the segment name, which is a std::string and
  // therefore owns its characters for names longer than the small-string buffer.
  static uint64_t EntryBytes(const Entry &entry)
  {
    return sizeof(entry) + 32 + entry.segment.capacity() + 1;
  }

  struct Parsed { uint64_t sequence, position, file, payload; uint32_t body_crc; };

  static bool ParseHeader(const char *h, uint64_t available, Parsed &parsed, uint64_t &size)
  {
    size = 0;
    if (available < HEADER) return false;
    std::string_view view(h, HEADER);
    Require(view.substr(0, 8) == "CDCS0001" && GetAt(h, 40, 4) == Crc32(view.substr(0, 40)), "corrupt record header");
    parsed = {GetAt(h, 8), GetAt(h, 16), GetAt(h, 24), GetAt(h, 32), static_cast<uint32_t>(GetAt(h, 44, 4))};
    Require(parsed.file <= MAX_RECORD - HEADER && parsed.payload <= MAX_RECORD - HEADER - parsed.file, "record too large");
    if (HEADER + parsed.file + parsed.payload > available) return false;
    size = HEADER + parsed.file + parsed.payload;
    return true;
  }

  static SpoolRecord Build(const Parsed &parsed, const char *body)
  {
    Require(parsed.body_crc == Crc32(std::string_view(body, parsed.file + parsed.payload)), "record checksum mismatch");
    return {parsed.sequence, std::string(body, parsed.file), parsed.position,
            std::string(body + parsed.file, parsed.payload)};
  }

  SpoolRecord Decode(int fd, uint64_t offset, uint64_t available, uint64_t &size)
  {
    std::string h = Read(fd, offset, available < HEADER ? 0 : HEADER);
    Parsed parsed;
    if (!ParseHeader(h.data(), available, parsed, size)) return {};
    std::string body = Read(fd, offset + HEADER, static_cast<size_t>(parsed.file + parsed.payload));
    return Build(parsed, body.data());
  }

  SpoolRecord DecodeMemory(const char *data, uint64_t available, uint64_t &size)
  {
    Parsed parsed;
    if (!ParseHeader(data, available, parsed, size)) return {};
    return Build(parsed, data + HEADER);
  }

  SpoolRecord Load(const Entry &entry)
  {
    Fd fd(openat(directory.value, entry.segment.c_str(), O_RDONLY | O_CLOEXEC | O_NOFOLLOW));
    return Load(entry, fd.value, FileSize(fd.value));
  }
  SpoolRecord Load(const Entry &entry, int fd_value, uint64_t available)
  {
    struct { int value; } fd{fd_value};
    uint64_t size;
    Require(available >= entry.offset + entry.size, "record disappeared");
    auto record = Decode(fd.value, entry.offset, available - entry.offset, size);
    Require(size == entry.size && record.sequence == entry.sequence, "record changed");
    return record;
  }

  void Init(std::string path, const std::string &identity, uint64_t next, uint64_t max_bytes)
  {
    while (path.size() > 1 && path.back() == '/') path.pop_back();
    Require(next > 0 && !identity.empty() && identity.size() <= 65536, "invalid initial sequence or identity");
    last = next - 1;
    limit = max_bytes;
    bool made_directory = mkdir(path.c_str(), 0700) == 0;
    Require(made_directory || errno == EEXIST, "cannot create directory");
    if (made_directory)
    {
      auto slash = path.find_last_of('/');
      std::string parent = slash == std::string::npos ? "." : (slash == 0 ? "/" : path.substr(0, slash));
      Fd fd(open(parent.c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW));
      Require(fd.value >= 0, "cannot open parent directory");
      Sync(fd.value);
    }
    directory.value = open(path.c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    Require(directory.value >= 0, "cannot open directory");
    struct stat st{};
    Require(fstat(directory.value, &st) == 0 && st.st_uid == geteuid() && (st.st_mode & 0022) == 0, "unsafe directory");
    auto names = Names(directory.value);
    bool created = false;
    lock.value = openat(directory.value, "identity", O_RDWR | O_CLOEXEC | O_NOFOLLOW);
    if (lock.value < 0 && errno == ENOENT)
    {
      Require(names.empty(), "identity missing for existing segments");
      lock.value = openat(directory.value, "identity", O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0600);
      created = true;
    }
    uint64_t identity_size = FileSize(lock.value);
    Require(flock(lock.value, LOCK_EX | LOCK_NB) == 0, "directory already in use");
    std::string expected = "CDCI0001" + identity;
    Put(expected, Crc32(expected), 4);
    if (created) { Write(lock.value, expected); Sync(lock.value); Sync(directory.value); }
    else Require(identity_size == expected.size() && Read(lock.value, 0, identity_size) == expected, "identity mismatch or corruption");
    names = Names(directory.value);
    bool have_record = false;
    for (size_t i = 0; i < names.size(); ++i)
    {
      Fd fd(openat(directory.value, names[i].c_str(), O_RDWR | O_CLOEXEC | O_NOFOLLOW));
      uint64_t length = FileSize(fd.value), offset = 0;
      segments.push_back({names[i], 0, 0});
      while (offset < length)
      {
        uint64_t size;
        auto record = Decode(fd.value, offset, length - offset, size);
        if (!size)
        {
          Require(i + 1 == names.size(), "incomplete nonfinal segment");
          Require(ftruncate(fd.value, static_cast<off_t>(offset)) == 0, "tail truncation failed");
          break;
        }
        Require(record.sequence > 0 && (!have_record || (last != UINT64_MAX && record.sequence == last + 1)), "nonmonotonic sequence");
        Require(offset != 0 || names[i] == SegmentName(record.sequence), "segment sequence mismatch");
        entries.push_back({record.sequence, offset, size, names[i]});
        index_bytes+= EntryBytes(entries.back());
        have_record = true;
        last = segments.back().last = record.sequence;
        offset += size;
      }
      Require(offset != 0 || (i + 1 == names.size() && last != UINT64_MAX && names[i] == SegmentName(last + 1)), "invalid empty segment");
      segments.back().bytes = offset;
      bytes += offset;
      Sync(fd.value);
    }
    Sync(directory.value);
    if (!segments.empty())
    {
      active.value = openat(directory.value, segments.back().name.c_str(), O_WRONLY | O_APPEND | O_CLOEXEC | O_NOFOLLOW);
      FileSize(active.value);
    }
  }
};

Spool::Spool(const std::string &directory, const std::string &identity,
             uint64_t next_sequence, uint64_t max_bytes) : impl_(new Impl)
{
  impl_->Init(directory, identity, next_sequence, max_bytes);
}
Spool::~Spool() = default;

uint64_t Spool::Append(const std::string &file, uint64_t pos, const std::string &payload)
{
  std::vector<SpoolRecord> records;
  records.push_back({0, file, pos, payload});
  return AppendBatch(records);
}

uint64_t Spool::AppendBatch(const std::vector<SpoolRecord> &records)
{
  auto &s = *impl_;
  std::lock_guard<std::mutex> appender(s.append_mutex);
  uint64_t bytes, last;
  std::vector<Impl::SegmentInfo> segments;
  {
    std::lock_guard<std::mutex> guard(s.mutex);
    Require(!s.failed, "previous I/O failure requires restart");
    if (records.empty()) return s.last;
    Require(records.size() <= UINT64_MAX - s.last, "sequence exhausted");
    Require(records.size() <= s.entries.max_size() - s.entries.size(), "too many records");
    bytes = s.bytes;
    last = s.last;
    if (!s.segments.empty()) segments.push_back(s.segments.back());
  }
  const bool had_segment = !segments.empty();
  const uint64_t start_bytes = bytes;
  for (const auto &record : records)
  {
    Require(record.source_file.size() <= MAX_RECORD - HEADER &&
            record.payload.size() <= MAX_RECORD - HEADER - record.source_file.size(), "record too large");
    uint64_t size = HEADER + record.source_file.size() + record.payload.size();
    Require(bytes <= s.limit && size <= s.limit - bytes, "capacity exceeded");
    bytes += size;
  }
  std::vector<Impl::Entry> entries;
  entries.reserve(records.size());
  uint64_t sequence = last;
  std::string buffer;
  try
  {
    auto flush = [&] {
      if (buffer.empty()) return;
      Write(s.active.value, buffer);
      buffer.clear();
    };
    for (const auto &record : records)
    {
      ++sequence;
      uint64_t size = HEADER + record.source_file.size() + record.payload.size();
      if (segments.empty() || (segments.back().bytes && segments.back().bytes + size > SEGMENT))
      {
        if (s.active.value >= 0) { flush(); Sync(s.active.value); }
        std::string name = SegmentName(sequence);
        Fd fd(openat(s.directory.value, name.c_str(), O_WRONLY | O_APPEND | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0600));
        FileSize(fd.value);
        Sync(s.directory.value);
        segments.push_back({name, 0, 0});
        if (s.active.value >= 0) close(s.active.value);
        s.active.value = fd.value; fd.value = -1;
      }
      auto &segment = segments.back();
      size_t start = buffer.size();
      buffer.resize(start + HEADER);
      buffer += record.source_file;
      buffer += record.payload;
      std::string header = "CDCS0001";
      Put(header, sequence); Put(header, record.source_position);
      Put(header, record.source_file.size()); Put(header, record.payload.size());
      Put(header, Crc32(header), 4);
      Put(header, Crc32(std::string_view(buffer).substr(start + HEADER)), 4);
      std::memcpy(&buffer[start], header.data(), HEADER);
      entries.push_back({sequence, segment.bytes, size, segment.name});
      segment.bytes += size; segment.last = sequence;
    }
    flush();
    Sync(s.active.value);
    {
      std::lock_guard<std::mutex> guard(s.mutex);
      for (auto &entry : entries)
      {
        s.index_bytes+= Impl::EntryBytes(entry);
        s.entries.push_back(std::move(entry));
      }
      size_t first_new = 0;
      if (had_segment) { s.segments.back() = segments.front(); first_new = 1; }
      for (size_t i = first_new; i < segments.size(); ++i) s.segments.push_back(std::move(segments[i]));
      s.bytes += bytes - start_bytes;
      s.last = sequence;
    }
    return sequence;
  }
  catch (...)
  {
    std::lock_guard<std::mutex> guard(s.mutex);
    s.failed = true;
    throw;
  }
}

std::vector<SpoolRecord> Spool::ReadAfter(uint64_t sequence, uint64_t max_bytes, bool *full)
{
  auto &s = *impl_;
  std::vector<SpoolRecord> result;
  if (full) *full = false;
  uint64_t used = 0;
  std::vector<Impl::Entry> selected;
  {
    std::lock_guard<std::mutex> guard(s.mutex);
    Require(!s.failed, "previous I/O failure requires restart");
    auto entry = std::partition_point(s.entries.begin(), s.entries.end(),
        [&](const Impl::Entry &candidate) { return candidate.sequence <= sequence; });
    for (; entry != s.entries.end(); ++entry)
    {
      if (max_bytes == 0 || (!selected.empty() && entry->size > max_bytes - std::min(used, max_bytes)))
      {
        if (full) *full = !selected.empty();
        break;
      }
      selected.push_back(*entry);
      used += entry->size;
    }
  }
  if (full && !selected.empty() && used >= max_bytes) *full = true;
  result.reserve(selected.size());
  Fd segment;
  uint64_t segment_size = 0;
  const std::string *open_name = nullptr;
  std::string local_range;
  std::string &range = s.reuse_read_buffer ? s.read_buffer : local_range;
  size_t range_size = 0;
  for (size_t i = 0; i < selected.size();)
  {
    const auto &first = selected[i];
    if (!open_name || *open_name != first.segment)
    {
      segment.reset(openat(s.directory.value, first.segment.c_str(), O_RDONLY | O_CLOEXEC | O_NOFOLLOW));
      segment_size = FileSize(segment.value);
      open_name = &first.segment;
    }
    size_t end = i + 1;
    uint64_t length = first.size;
    while (end < selected.size() && selected[end].segment == first.segment &&
           selected[end].offset == first.offset + length && length + selected[end].size <= READ_RANGE)
      length += selected[end++].size;
    Require(segment_size >= first.offset + length, "record disappeared");
    const bool reuse= s.reuse_read_buffer;
    const bool grew= reuse && s.read_buffer.size() < length;
    if (reuse)
      ReadInto(segment.value, first.offset, static_cast<size_t>(length), range);
    else
      range = Read(segment.value, first.offset, static_cast<size_t>(length));
    range_size = static_cast<size_t>(length);
    if (reuse)
    {
      ++s.buffer_reads;
      if (!grew) ++s.buffer_reused;
      s.buffer_bytes+= length;
      if (s.read_buffer.size() > s.buffer_capacity) s.buffer_capacity= s.read_buffer.size();
    }
    for (; i < end; ++i)
    {
      const auto &entry = selected[i];
      uint64_t size;
      auto record = s.DecodeMemory(range.data() + (entry.offset - first.offset), range_size - (entry.offset - first.offset), size);
      Require(size == entry.size && record.sequence == entry.sequence, "record changed");
      result.push_back(std::move(record));
    }
  }
  if (s.reuse_read_buffer)
  {
    ++s.buffer_runs;
    if (s.read_buffer.size() > READ_RANGE)
    {
      std::string().swap(s.read_buffer);
      ++s.buffer_shrinks;
    }
  }
  return result;
}

uint64_t Spool::IndexBytes() const
{
  auto &s = *impl_;
  std::lock_guard<std::mutex> guard(s.mutex);
  return s.index_bytes;
}

void Spool::ReuseReadBuffer(bool reuse)
{
  impl_->reuse_read_buffer = reuse;
}

void Spool::ReadBufferStats(uint64_t &reads, uint64_t &reused, uint64_t &bytes)
{
  reads= impl_->buffer_reads;
  reused= impl_->buffer_reused;
  bytes= impl_->buffer_bytes;
}

size_t Spool::ReadBufferCapacity()
{
  return impl_->buffer_capacity;
}

uint64_t Spool::ReadBufferRuns() const
{
  return impl_->buffer_runs;
}

uint64_t Spool::ReadBufferShrinks() const
{
  return impl_->buffer_shrinks;
}

size_t Spool::ReadBufferHeld() const
{
  return impl_->read_buffer.capacity();
}

uint64_t Spool::Records() const
{
  auto &s = *impl_;
  std::lock_guard<std::mutex> guard(s.mutex);
  return s.entries.size();
}

uint64_t Spool::PendingBytes(uint64_t sequence, uint64_t max_bytes, bool *full) const
{
  auto &s = *impl_;
  std::lock_guard<std::mutex> guard(s.mutex);
  Require(!s.failed, "previous I/O failure requires restart");
  if (full) *full = false;
  uint64_t used = 0;
  bool any = false;
  auto first = std::partition_point(s.entries.begin(), s.entries.end(),
      [&](const Impl::Entry &entry) { return entry.sequence <= sequence; });
  for (; first != s.entries.end(); ++first)
  {
    if (max_bytes == 0 || (any && first->size > max_bytes - std::min(used, max_bytes)))
    {
      if (full) *full = any;
      return used;
    }
    used += first->size;
    any = true;
  }
  if (full && any && used >= max_bytes) *full = true;
  return used;
}

void Spool::DiscardThrough(uint64_t sequence)
{
  auto &s = *impl_;
  std::vector<Impl::SegmentInfo> dropped;
  {
    std::lock_guard<std::mutex> guard(s.mutex);
    Require(!s.failed, "previous I/O failure requires restart");
    while (s.segments.size() > 1 && s.segments.front().last <= sequence)
    {
      const auto segment = s.segments.front();
      s.bytes -= segment.bytes;
      auto last = std::find_if(s.entries.begin(), s.entries.end(),
          [&](const Impl::Entry &entry) { return entry.segment != segment.name; });
      for (auto entry = s.entries.begin(); entry != last; ++entry)
        s.index_bytes-= Impl::EntryBytes(*entry);
      s.entries.erase(s.entries.begin(), last);
      s.segments.erase(s.segments.begin());
      dropped.push_back(segment);
    }
  }
  if (dropped.empty()) return;
  try
  {
    for (const auto &segment : dropped)
    {
      Require(unlinkat(s.directory.value, segment.name.c_str(), 0) == 0, "segment deletion failed");
      Sync(s.directory.value);
    }
  }
  catch (...)
  {
    std::lock_guard<std::mutex> guard(s.mutex);
    s.failed = true;
    throw;
  }
}

uint64_t Spool::Bytes() const
{
  std::lock_guard<std::mutex> guard(impl_->mutex);
  return impl_->bytes;
}
uint64_t Spool::LastSequence() const
{
  std::lock_guard<std::mutex> guard(impl_->mutex);
  return impl_->last;
}
SpoolRecord Spool::Last() const
{
  Impl::Entry entry;
  {
    std::lock_guard<std::mutex> guard(impl_->mutex);
    Require(!impl_->failed, "previous I/O failure requires restart");
    if (impl_->entries.empty()) return {};
    entry = impl_->entries.back();
  }
  return impl_->Load(entry);
}

}
