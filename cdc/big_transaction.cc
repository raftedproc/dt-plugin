#include "big_transaction.h"

#include <algorithm>
#include <cerrno>
#include <cstring>
#include <dirent.h>
#include <fcntl.h>
#include <stdexcept>
#include <sys/stat.h>
#include <unistd.h>

namespace myduck::cdc
{
namespace
{
constexpr const char *kPrefix = "transaction-", *kPrepared = "prepared-", *kUnfinished = "transaction-unfinished";
constexpr unsigned char kReference = 255;
constexpr size_t kBuffer = 1 << 20;

[[noreturn]] void Fail(const std::string &what)
{
  throw std::runtime_error("DT: cannot " + what + " the file of a big transaction in duckdb_cdc_spool_directory: " +
                           std::strerror(errno));
}

void Little(std::string &out, uint64_t value, unsigned bytes)
{
  for (unsigned i = 0; i < bytes; ++i) out += static_cast<char>(value >> (8 * i) & 255);
}
}

BigTransactionWriter::BigTransactionWriter(int directory, const std::string &start) : directory_(directory)
{
  file_ = openat(directory_, kUnfinished, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC | O_NOFOLLOW, 0600);
  if (file_ < 0) Fail("create");
  for (const auto &event : Events(start)) Add(event);
}

BigTransactionWriter::~BigTransactionWriter()
{
  if (file_ < 0) return;
  close(file_);
  unlinkat(directory_, kUnfinished, 0);
}

void BigTransactionWriter::Flush()
{
  for (size_t done = 0; done < buffer_.size();)
  {
    const ssize_t count = write(file_, buffer_.data() + done, buffer_.size() - done);
    if (count < 0 && errno == EINTR) continue;
    if (count <= 0) Fail("write");
    done += static_cast<size_t>(count);
  }
  written_ += buffer_.size();
  buffer_.clear();
}

void BigTransactionWriter::Add(std::string_view event)
{
  const unsigned type = static_cast<unsigned char>(event[4]);
  if (type == 15) format_ = std::string(event);
  if (type == 162) identifier_ = std::string(event);
  if (type == 2 || type == 16) last_ = std::string(event);
  if (filter_.Keep(event, length_))
  {
    buffer_ += event;
    if (buffer_.size() >= kBuffer) Flush();
    return;
  }
  if (length_ >= written_)
  {
    buffer_.resize(length_ - written_);
    return;
  }
  buffer_.clear();
  if (ftruncate(file_, static_cast<off_t>(length_)) != 0 || lseek(file_, static_cast<off_t>(length_), SEEK_SET) < 0) Fail("shorten");
  written_ = length_;
}

namespace
{
std::string Reference(const std::string &name, uint64_t length, uint32_t timestamp)
{
  std::string out;
  Little(out, timestamp, 4);
  out.resize(19);
  out[4] = static_cast<char>(kReference);
  Little(out, length, 8);
  out += name;
  const uint64_t size = out.size();
  for (unsigned i = 0; i < 4; ++i) out[9 + i] = static_cast<char>(size >> (8 * i) & 255);
  return out;
}
}

void BigTransactionWriter::Store(const std::string &name)
{
  Flush();
  if (fsync(file_) != 0) Fail("write");
  if (renameat(directory_, kUnfinished, directory_, name.c_str()) != 0) Fail("rename");
  close(file_);
  file_ = -1;
  if (fsync(directory_) != 0) Fail("write");
}

namespace
{
std::string PlaceName(const std::string &source_file, uint64_t position)
{
  return kPrefix + source_file.substr(source_file.rfind('/') + 1) + "-" + std::to_string(position);
}

bool After(const std::string &name, const std::string &source_file, uint64_t position)
{
  const size_t start = std::strlen(kPrefix), dash = name.rfind('-');
  if (dash == std::string::npos || dash < start || dash + 1 == name.size() || name.size() - dash > 20 ||
      name.find_first_not_of("0123456789", dash + 1) != std::string::npos) return false;
  const std::string file = name.substr(start, dash - start), base = source_file.substr(source_file.rfind('/') + 1);
  if (file != base) return file.size() != base.size() ? file.size() > base.size() : file > base;
  return std::stoull(name.substr(dash + 1)) > position;
}

std::vector<std::string> Names(int directory, const std::string &prefix)
{
  DIR *list = fdopendir(openat(directory, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC));
  if (!list) Fail("find");
  std::vector<std::string> names;
  while (const auto *entry = readdir(list))
    if (std::string(entry->d_name).compare(0, prefix.size(), prefix) == 0) names.push_back(entry->d_name);
  closedir(list);
  return names;
}
}

std::string BigTransactionWriter::Finish(const std::string &source_file, uint64_t position)
{
  const std::string name = PlaceName(source_file, position);
  Store(name);
  return format_ + identifier_ + last_ + Reference(name, length_, last_.empty() ? 0 : EventLength(last_.data()));
}

void BigTransactionWriter::Prepare(const std::string &name) { Store(name); }

namespace
{
std::string Letters(std::string_view bytes)
{
  static const char letters[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
  std::string out;
  for (size_t i = 0; i < bytes.size(); i += 3)
  {
    uint32_t group = 0;
    for (size_t k = 0; k < 3; ++k) group = group << 8 | (i + k < bytes.size() ? static_cast<unsigned char>(bytes[i + k]) : 0);
    for (int shift = 18; shift >= 0; shift -= 6) out += letters[group >> shift & 63];
  }
  return out;
}
}

XaTransaction ReadXa(std::string_view identifier)
{
  constexpr unsigned group = 2, prepared = 0x40, completed = 0x80;
  XaTransaction out;
  if (identifier.size() < 32) return out;
  const unsigned flags = static_cast<unsigned char>(identifier[31]);
  if (!(flags & (prepared | completed))) return out;
  const size_t at = 32 + (flags & group ? 8 : 0);
  const auto byte = [&](size_t offset) { return size_t(static_cast<unsigned char>(identifier[offset])); };
  if (identifier.size() < at + 6 || identifier.size() < at + 6 + byte(at + 4) + byte(at + 5))
    throw std::runtime_error("DT: malformed XA identifier in the log");
  out.phase = flags & prepared ? XaTransaction::Prepare : XaTransaction::Complete;
  out.file = kPrepared + Letters(identifier.substr(at, 6 + byte(at + 4) + byte(at + 5)));
  return out;
}

std::string QueryText(std::string_view event, bool checksum)
{
  const size_t end = event.size() - (checksum ? 4 : 0);
  if (static_cast<unsigned char>(event[4]) != 2 || event.size() < 36 || end < 32) return {};
  const size_t start = 32 + size_t(static_cast<unsigned char>(event[30])) + (size_t(static_cast<unsigned char>(event[31])) << 8) +
                       static_cast<unsigned char>(event[27]) + 1;
  return start < end ? std::string(event.substr(start, end - start)) : std::string();
}

std::string PreparedTransaction(int directory, const std::string &format, const std::string &identifier, const std::string &file,
                                const std::string &source_file, uint64_t position)
{
  const std::string name = PlaceName(source_file, position);
  struct stat found{};
  if (fstatat(directory, name.c_str(), &found, AT_SYMLINK_NOFOLLOW) == 0) RemoveBigTransaction(directory, file);
  else
  {
    if (renameat(directory, file.c_str(), directory, name.c_str()) != 0)
      throw std::runtime_error("DT: the source committed an XA transaction that was prepared before the data transfer started, so its "
                               "rows are not known; take a new snapshot");
    if (fsync(directory) != 0) Fail("write");
    if (fstatat(directory, name.c_str(), &found, AT_SYMLINK_NOFOLLOW) != 0) Fail("open");
  }
  return format + identifier + Reference(name, static_cast<uint64_t>(found.st_size), EventLength(identifier.data()));
}

BigTransactionReader::BigTransactionReader(int directory, const BigTransaction &transaction) : size_(transaction.size)
{
  file_ = openat(directory, transaction.file.c_str(), O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
  struct stat found{};
  if (file_ < 0 || fstat(file_, &found) != 0) Fail("open");
  if (static_cast<uint64_t>(found.st_size) != size_)
  {
    close(file_);
    file_ = -1;
    throw std::runtime_error("DT: the file " + transaction.file + " of a big transaction is damaged; take a new snapshot");
  }
}

BigTransactionReader::~BigTransactionReader() { if (file_ >= 0) close(file_); }

bool BigTransactionReader::Fill(size_t wanted)
{
  if (buffer_.size() - at_ >= wanted) return true;
  buffer_.erase(0, at_);
  at_ = 0;
  const size_t kept = buffer_.size();
  const size_t size = std::min<uint64_t>(std::max(wanted, kBuffer), kept + (size_ - offset_));
  if (size < wanted) return false;
  buffer_.resize(size);
  for (size_t done = kept; done < size;)
  {
    const ssize_t count = pread(file_, &buffer_[done], size - done, static_cast<off_t>(offset_));
    if (count < 0 && errno == EINTR) continue;
    if (count <= 0) Fail("read");
    done += static_cast<size_t>(count);
    offset_ += static_cast<uint64_t>(count);
  }
  return true;
}

bool BigTransactionReader::Next(std::string_view &event)
{
  if (at_ == buffer_.size() && offset_ == size_) return false;
  const auto damaged = [] { return std::runtime_error("DT: the file of a big transaction is damaged; take a new snapshot"); };
  if (!Fill(19)) throw damaged();
  const size_t length = EventLength(buffer_.data() + at_ + 9);
  if (length < 19 || !Fill(length)) throw damaged();
  event = std::string_view(buffer_).substr(at_, length);
  at_ += length;
  return true;
}

std::optional<BigTransaction> FindBigTransaction(const std::string &payload)
{
  for (size_t offset = 0; offset + 19 <= payload.size();)
  {
    const size_t length = EventLength(payload.data() + offset + 9);
    if (length < 19 || length > payload.size() - offset) return std::nullopt;
    if (static_cast<unsigned char>(payload[offset + 4]) == kReference && length > 27)
    {
      BigTransaction out;
      for (unsigned i = 0; i < 8; ++i) out.size |= uint64_t(static_cast<unsigned char>(payload[offset + 19 + i])) << (8 * i);
      out.file = payload.substr(offset + 27, length - 27);
      return out;
    }
    offset += length;
  }
  return std::nullopt;
}

void RemoveBigTransaction(int directory, const std::string &file)
{
  if (unlinkat(directory, file.c_str(), 0) != 0 && errno != ENOENT) Fail("remove");
}

void RemoveBigTransactions(int directory, const std::set<std::string> &kept, const std::string &source_file, uint64_t position,
                           bool prepared)
{
  for (const auto &name : Names(directory, kPrefix))
    if (!kept.count(name) && !After(name, source_file, position)) RemoveBigTransaction(directory, name);
  if (prepared)
    for (const auto &name : Names(directory, kPrepared)) RemoveBigTransaction(directory, name);
}

uint64_t BigTransactionBytes(int directory)
{
  uint64_t bytes = 0;
  struct stat found{};
  for (const auto &name : Names(directory, kPrefix))
    if (name != kUnfinished && fstatat(directory, name.c_str(), &found, AT_SYMLINK_NOFOLLOW) == 0) bytes += static_cast<uint64_t>(found.st_size);
  return bytes;
}

}
