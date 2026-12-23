#pragma once

#include "events.h"

#include <cstdint>
#include <optional>
#include <set>
#include <string>
#include <string_view>

namespace myduck::cdc
{

struct BigTransaction
{
  std::string file;
  uint64_t size = 0;
};

class BigTransactionWriter
{
public:
  BigTransactionWriter(int directory, const std::string &start);
  ~BigTransactionWriter();
  BigTransactionWriter(const BigTransactionWriter &) = delete;
  BigTransactionWriter &operator=(const BigTransactionWriter &) = delete;
  void Add(std::string_view event);
  std::string Finish(const std::string &source_file, uint64_t position);
  void Prepare(const std::string &name);
  uint64_t Size() const { return length_; }

private:
  void Flush();
  void Store(const std::string &name);
  const int directory_;
  int file_ = -1;
  SavepointFilter filter_;
  uint64_t length_ = 0, written_ = 0;
  std::string buffer_, format_, identifier_, last_;
};

class BigTransactionReader
{
public:
  BigTransactionReader(int directory, const BigTransaction &transaction);
  ~BigTransactionReader();
  BigTransactionReader(const BigTransactionReader &) = delete;
  BigTransactionReader &operator=(const BigTransactionReader &) = delete;
  bool Next(std::string_view &event);

private:
  bool Fill(size_t wanted);
  const uint64_t size_;
  int file_ = -1;
  uint64_t offset_ = 0;
  size_t at_ = 0;
  std::string buffer_;
};

struct XaTransaction
{
  enum Phase { None, Prepare, Complete };
  Phase phase = None;
  std::string file;
};
XaTransaction ReadXa(std::string_view identifier);
std::string QueryText(std::string_view event, bool checksum);
std::string PreparedTransaction(int directory, const std::string &format, const std::string &identifier, const std::string &file,
                                const std::string &source_file, uint64_t position);

std::optional<BigTransaction> FindBigTransaction(const std::string &payload);
void RemoveBigTransactions(int directory, const std::set<std::string> &kept, const std::string &source_file, uint64_t position,
                           bool prepared = false);
uint64_t BigTransactionBytes(int directory);
void RemoveBigTransaction(int directory, const std::string &file);

}
