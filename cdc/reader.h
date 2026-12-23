#pragma once

#include "cascade.h"

#include <cstdint>
#include <functional>
#include <memory>
#include <stdexcept>
#include <string>
#include <vector>

namespace myduck {
namespace cdc {

class ReaderError : public std::runtime_error {
 public:
  ReaderError(const std::string &message, unsigned error_code, bool can_retry)
      : std::runtime_error(message), code(error_code), retryable(can_retry) {}
  bool Passes(bool connected_before) const;

  const unsigned code;
  const bool retryable;
};

struct ReaderConfig {
  std::string host;
  std::string user;
  std::string password;
  unsigned port = 3306;
  unsigned server_id = 0x4455434b;
  int expected_lower_case_table_names = -1;
  bool same_case = true;
  std::string tls_ca;
  std::string tls_capath;
  std::string tls_cert;
  std::string tls_key;
};

struct RawEvent {
  std::string bytes;
  std::string file;
  uint64_t next_position = 0;
};

std::vector<std::vector<std::string>> QuerySource(const ReaderConfig &config, const std::string &query,
                                                  unsigned fields);

SourceSchema ReadSourceSchema(const ReaderConfig &config, const std::string &file, uint64_t position,
                              const std::vector<TableKey> &transferred,
                              const std::function<bool(const TableKey &)> &selected,
                              const std::function<bool()> &active);

class Reader {
 public:
  explicit Reader(const ReaderConfig &config);
  ~Reader();
  Reader(const Reader &) = delete;
  Reader &operator=(const Reader &) = delete;

  void Open(const std::string &file, uint64_t pos);
  bool Next(RawEvent &event);
  void Close();

 private:
  friend std::vector<std::vector<std::string>> QuerySource(const ReaderConfig &, const std::string &, unsigned);
  friend SourceSchema ReadSourceSchema(const ReaderConfig &, const std::string &, uint64_t,
                                       const std::vector<TableKey> &,
                                       const std::function<bool(const TableKey &)> &,
                                       const std::function<bool()> &);
  friend SourceSchema ReadSourceSchemaOnce(const ReaderConfig &, const std::string &, uint64_t,
                                       const std::vector<TableKey> &,
                                       const std::function<bool(const TableKey &)> &,
                                       const std::function<bool()> &);
  struct Impl;
  std::unique_ptr<Impl> impl_;
};

}
}
