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
constexpr const char *kPrefix = "transaction-", *kUnfinished = "transaction-unfinished";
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
  bool keep = true;
  try
  {
    if (!refused_) keep = filter_.Keep(event, length_);
    else length_ += event.size();
  }
  catch (const std::runtime_error &)
  {
    refused_ = std::current_exception();
    length_ += event.size();
  }
  if (keep)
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

namespace
{
std::string PlaceName(const std::string &source_file, uint64_t position)
{
  return kPrefix + source_file.substr(source_file.rfind('/') + 1) + "-" + std::to_string(position);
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
  if (refused_ && QueryText(last_, ChecksumsOn(format_)) != "ROLLBACK") std::rethrow_exception(refused_);
  const std::string name = PlaceName(source_file, position);
  Flush();
  if (fsync(file_) != 0) Fail("write");
  if (renameat(directory_, kUnfinished, directory_, name.c_str()) != 0) Fail("rename");
  close(file_);
  file_ = -1;
  if (fsync(directory_) != 0) Fail("write");
  return format_ + identifier_ + last_ + Reference(name, length_, last_.empty() ? 0 : EventLength(last_.data()));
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

void RemoveBigTransactions(int directory, const std::set<std::string> &kept)
{
  for (const auto &name : Names(directory, kPrefix))
    if (!kept.count(name)) RemoveBigTransaction(directory, name);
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
