#include "reader.h"
#include "crc32.h"
#include "names.h"

#include <mysql.h>
#include <mariadb_rpl.h>
#include <errmsg.h>

#include <sys/socket.h>

#include <atomic>
#include <cerrno>
#include <chrono>
#include <condition_variable>
#include <limits>
#include <map>
#include <mutex>
#include <set>
#include <stdexcept>
#include <thread>
#include <utility>

namespace myduck {
namespace cdc {
namespace {

struct Connector {
  decltype(&mysql_init) init = &mysql_init;
  decltype(&mysql_close) close = &mysql_close;
  decltype(&mysql_options) options = &mysql_options;
  decltype(&mysql_real_connect) connect = &mysql_real_connect;
  decltype(&mysql_errno) error_number = &mysql_errno;
  decltype(&mysql_error) error_text = &mysql_error;
  decltype(&mysql_get_ssl_cipher) ssl_cipher = &mysql_get_ssl_cipher;
  decltype(&mysql_query) query = &mysql_query;
  decltype(&mysql_store_result) store_result = &mysql_store_result;
  decltype(&mysql_fetch_row) fetch_row = &mysql_fetch_row;
  decltype(&mysql_free_result) free_result = &mysql_free_result;
  decltype(&mysql_num_fields) num_fields = &mysql_num_fields;
  decltype(&mysql_get_socket) get_socket = &mysql_get_socket;
  decltype(&mysql_set_character_set) set_charset = &mysql_set_character_set;
  decltype(&mariadb_rpl_init_ex) rpl_init = &mariadb_rpl_init_ex;
  decltype(&mariadb_rpl_optionsv) rpl_options = &mariadb_rpl_optionsv;
  decltype(&mariadb_rpl_open) rpl_open = &mariadb_rpl_open;
  decltype(&mariadb_rpl_close) rpl_close = &mariadb_rpl_close;
  decltype(&mariadb_rpl_fetch) rpl_fetch = &mariadb_rpl_fetch;
  decltype(&mariadb_rpl_errno) rpl_errno = &mariadb_rpl_errno;
  decltype(&mariadb_rpl_error) rpl_error = &mariadb_rpl_error;
  decltype(&mariadb_free_rpl_event) free_event = &mariadb_free_rpl_event;

  Connector() {
    if (mysql_server_init(0, nullptr, nullptr)) {
      throw std::runtime_error("CDC reader: Connector/C initialization failed");
    }
  }

  ~Connector() { mysql_server_end(); }

  Connector(const Connector &) = delete;
  Connector &operator=(const Connector &) = delete;
};

Connector &GetConnector() {
  static Connector connector;
  return connector;
}

bool BrokenConnection(const std::string &text) {
  for (const char *reason : {"temporarily unavailable", "eset by peer", "unexpected eof", "unexpected EOF", "roken pipe", "timed out"}) {
    if (text.find(reason) != std::string::npos) {
      return true;
    }
  }
  return false;
}

void Fail(const std::string &operation, unsigned error, const std::string &text = {}) {
  const bool cut = error == CR_SSL_CONNECTION_ERROR && BrokenConnection(text);
  const bool retryable = error == 2002 || error == 2003 || error == 2006 ||
                         error == 2013 || error == 2055 || error == 1040 ||
                         error == 1203 || error == 1226 || cut;
  throw ReaderError(std::string("CDC reader: ") + operation +
                        " (error " + std::to_string(error) + (error == CR_SSL_CONNECTION_ERROR ? ", " + text : "") + ")",
                    error, retryable);
}

uint64_t LittleEndian(const unsigned char *data, unsigned length) {
  uint64_t result = 0;
  for (unsigned i = 0; i < length; ++i) {
    result |= uint64_t(data[i]) << (8 * i);
  }
  return result;
}

bool ValidFile(const std::string &file) {
  return !file.empty() && file.size() <= 512 &&
         file.find('\0') == std::string::npos;
}

bool ShortRows(const MYSQL &mysql, bool checksum, MARIADB_RPL_EVENT &event) {
  constexpr size_t header = 19, status = 1, trailer = 4;
  const unsigned char *packet = mysql.net.read_pos, *end = mysql.net.buff_end;
  if (!packet || packet < mysql.net.buff || end < packet || size_t(end - packet) < status + header) {
    return false;
  }
  const unsigned char *data = packet + status;
  const size_t length = LittleEndian(data + 9, 4);
  const unsigned type = data[4];
  if (packet[0] || type < WRITE_ROWS_EVENT_V1 || type > DELETE_ROWS_EVENT_V1 || !checksum || length < header + trailer ||
      length > size_t(end - data) || Crc32({reinterpret_cast<const char *>(data), length - trailer}) != LittleEndian(data + length - trailer, trailer)) {
    return false;
  }
  event = {};
  event.raw_data = const_cast<unsigned char *>(packet);
  event.raw_data_ofs = status;
  event.raw_data_size = status + length;
  event.event_type = static_cast<mariadb_rpl_event>(type);
  event.event_length = static_cast<unsigned>(length);
  event.next_event_pos = static_cast<unsigned>(LittleEndian(data + 13, 4));
  event.flags = static_cast<unsigned short>(LittleEndian(data + 17, 2));
  return true;
}

RawEvent DecodeEvent(const MARIADB_RPL_EVENT &event,
                     const std::string &file, uint64_t position, bool checksum = false) {
  if (!event.raw_data || event.raw_data_ofs > event.raw_data_size ||
      event.raw_data_size - event.raw_data_ofs < 19) {
    throw std::runtime_error("CDC reader: invalid raw event bounds");
  }
  const auto *data = event.raw_data + event.raw_data_ofs;
  const auto length = event.raw_data_size - event.raw_data_ofs;
  if (LittleEndian(data + 9, 4) != length || event.event_length != length ||
      data[4] != static_cast<unsigned>(event.event_type) ||
      LittleEndian(data + 13, 4) != event.next_event_pos ||
      LittleEndian(data + 17, 2) != event.flags) {
    throw std::runtime_error("CDC reader: inconsistent raw event header");
  }
  if (event.event_type == QUERY_COMPRESSED_EVENT ||
      (event.event_type >= WRITE_ROWS_COMPRESSED_EVENT_V1 &&
       event.event_type <= DELETE_ROWS_COMPRESSED_EVENT)) {
    throw std::runtime_error("DT reader: the source compressed a part of its log, which cannot be read; set log_bin_compress=OFF "
                             "there and take a new snapshot");
  }
  if (event.event_type == UNKNOWN_EVENT ||
      event.event_type == START_ENCRYPTION_EVENT) {
    throw std::runtime_error("CDC reader: unsupported binlog event format");
  }

  RawEvent result;
  result.bytes.assign(reinterpret_cast<const char *>(data), length);
  result.file = file;
  result.next_position = position;
  const bool synthetic = (event.flags & LOG_EVENT_ARTIFICIAL_F) ||
      (event.event_type != ROTATE_EVENT && event.next_event_pos == 0) ||
      (event.event_type == ROTATE_EVENT && LittleEndian(data, 4) == 0);
  if (event.event_type == HEARTBEAT_LOG_EVENT ||
      (synthetic && event.event_type != ROTATE_EVENT)) {
    return result;
  }
  if (event.event_type == ROTATE_EVENT) {
    size_t trailer = checksum ? 4 : 0;
    if (length <= 27 + trailer) {
      throw std::runtime_error("CDC reader: truncated rotate event");
    }
    auto next = LittleEndian(data + 19, 8);
    if (next < 4 || next > std::numeric_limits<uint32_t>::max()) {
      throw std::runtime_error("CDC reader: invalid rotate position");
    }
    std::string next_file(reinterpret_cast<const char *>(data + 27), length - 27 - trailer);
    if (!ValidFile(next_file)) {
      throw std::runtime_error("CDC reader: invalid rotate filename");
    }
    if (synthetic && next_file == file) {
      return result;
    }
    if (next_file == file && next < position) {
      throw std::runtime_error("CDC reader: binlog position reset");
    }
    result.file = std::move(next_file);
    result.next_position = next;
  } else {
    if (event.next_event_pos <= position) {
      throw std::runtime_error("CDC reader: nonadvancing binlog position");
    }
    result.next_position = event.next_event_pos;
  }
  return result;
}

}

struct Reader::Impl {
  explicit Impl(const ReaderConfig &value) : config(value) {}

  ReaderConfig config;
  Connector *connector = nullptr;
  MYSQL *mysql = nullptr;
  MARIADB_RPL *rpl = nullptr;
  std::string file;
  uint64_t position = 0;

  void Option(enum mysql_option option, const void *value) {
    if (connector->options(mysql, option, value)) {
      Fail("connection option failed", connector->error_number(mysql));
    }
  }

  void Connect(unsigned io_timeout);

  void Close() {
    if (rpl) {
      connector->rpl_close(rpl);
      rpl = nullptr;
    }
    if (mysql) {
      connector->close(mysql);
      mysql = nullptr;
    }
  }
};

void Reader::Impl::Connect(unsigned io_timeout) {
  auto &state = *this;
  state.connector = &GetConnector();
  auto &api = *state.connector;
  state.mysql = api.init(nullptr);
  if (!state.mysql) {
    throw std::runtime_error("CDC reader: connection allocation failed");
  }
  const unsigned connect_timeout = 10;
  const unsigned protocol = MYSQL_PROTOCOL_TCP;
  const my_bool yes = 1;
  const my_bool no = 0;
  state.Option(MYSQL_OPT_CONNECT_TIMEOUT, &connect_timeout);
  state.Option(MYSQL_OPT_READ_TIMEOUT, &io_timeout);
  state.Option(MYSQL_OPT_WRITE_TIMEOUT, &io_timeout);
  state.Option(MYSQL_OPT_PROTOCOL, &protocol);
  state.Option(MYSQL_OPT_RECONNECT, &no);
  const size_t packet_limit = 1024ULL * 1024 * 1024;
  state.Option(MYSQL_OPT_MAX_ALLOWED_PACKET, &packet_limit);
  const unsigned local_infile = 0;
  state.Option(MYSQL_OPT_LOCAL_INFILE, &local_infile);
  state.Option(MARIADB_OPT_RESTRICTED_AUTH, "mysql_native_password");
  state.Option(MYSQL_OPT_SSL_ENFORCE, &yes);
  state.Option(MYSQL_OPT_SSL_VERIFY_SERVER_CERT, &yes);
  const auto &config = state.config;
  if (!config.tls_ca.empty()) {
    state.Option(MYSQL_OPT_SSL_CA, config.tls_ca.c_str());
  }
  if (!config.tls_capath.empty()) {
    state.Option(MYSQL_OPT_SSL_CAPATH, config.tls_capath.c_str());
  }
  if (!config.tls_cert.empty()) {
    state.Option(MYSQL_OPT_SSL_CERT, config.tls_cert.c_str());
  }
  if (!config.tls_key.empty()) {
    state.Option(MYSQL_OPT_SSL_KEY, config.tls_key.c_str());
  }
  if (!api.connect(state.mysql, config.host.c_str(), config.user.c_str(),
                   config.password.c_str(), nullptr, config.port, nullptr, 0)) {
    Fail("upstream connection failed", api.error_number(state.mysql), api.error_text(state.mysql));
  }
  if (!api.ssl_cipher(state.mysql)) {
    throw std::runtime_error("CDC reader: upstream connection requires TLS");
  }
}

bool ReaderError::Passes(bool connected_before) const {
  return retryable || (connected_before && (code == CR_UNKNOWN_HOST || code == CR_SERVER_HANDSHAKE_ERR ||
                                            code == CR_SSL_CONNECTION_ERROR));
}

Reader::Reader(const ReaderConfig &config) : impl_(new Impl(config)) {
  if (config.host.empty() || config.user.empty() || !config.port ||
      config.port > 65535 || !config.server_id ||
      config.expected_lower_case_table_names < -1 || config.expected_lower_case_table_names > 2 ||
      config.host.find('\0') != std::string::npos ||
      config.user.find('\0') != std::string::npos ||
      config.password.find('\0') != std::string::npos ||
      config.tls_ca.find('\0') != std::string::npos ||
      config.tls_capath.find('\0') != std::string::npos ||
      config.tls_cert.find('\0') != std::string::npos ||
      config.tls_key.find('\0') != std::string::npos) {
    throw std::runtime_error("CDC reader: invalid source configuration");
  }
}

Reader::~Reader() { Close(); }

void Reader::Open(const std::string &file, uint64_t pos) {
  Close();
  if (!ValidFile(file) || pos < 4 ||
      pos > std::numeric_limits<uint32_t>::max()) {
    throw std::runtime_error("CDC reader: invalid binlog coordinates");
  }
  constexpr size_t shortest_name = 12;
  if (file.size() < shortest_name) {
    throw std::runtime_error("DT reader: the binary log file name " + file + " is shorter than 12 characters and "
                             "cannot be read; set a longer log_bin name on the source and take a new snapshot");
  }
  auto &state = *impl_;
  state.connector = &GetConnector();
  auto &api = *state.connector;
  try {
    const auto &config = state.config;
    state.Connect(5);
    if (api.query(state.mysql, "SELECT @@global.binlog_format,@@global.binlog_row_image,@@global.binlog_checksum,@@global.lower_case_table_names,@@global.log_bin_compress")) {
      Fail("source settings check failed", api.error_number(state.mysql));
    }
    {
      std::unique_ptr<MYSQL_RES, decltype(api.free_result)> settings(
          api.store_result(state.mysql), api.free_result);
      auto row = settings && api.num_fields(settings.get()) == 5 ? api.fetch_row(settings.get()) : nullptr;
      if (!row || !row[0] || !row[1] || !row[2] || std::string(row[0]) != "ROW" ||
          std::string(row[1]) != "FULL" || std::string(row[2]) != "CRC32") {
        throw std::runtime_error("CDC reader: source requires ROW, FULL and CRC32");
      }
      if (row[4] && std::string(row[4]) == "1") {
        throw std::runtime_error("DT reader: the source compresses its log, which cannot be read; set log_bin_compress=OFF "
                                 "there and take a new snapshot");
      }
      if (config.same_case && config.expected_lower_case_table_names >= 0 &&
          (!row[3] || std::string(row[3]) != std::to_string(config.expected_lower_case_table_names))) {
        throw std::runtime_error("CDC reader: source lower_case_table_names does not match target");
      }
    }
    if (api.query(state.mysql, "SET @mariadb_slave_capability=4")) {
      Fail("capability negotiation failed", api.error_number(state.mysql));
    }
    if (api.query(state.mysql, "SET @master_binlog_checksum=@@global.binlog_checksum")) {
      Fail("checksum negotiation failed", api.error_number(state.mysql));
    }
    if (api.query(state.mysql, "SET @master_heartbeat_period=100000000")) {
      Fail("heartbeat negotiation failed", api.error_number(state.mysql));
    }
    state.rpl = api.rpl_init(state.mysql, MARIADB_RPL_VERSION);
    if (!state.rpl) {
      throw std::runtime_error("CDC reader: replication allocation failed");
    }
    if (api.rpl_options(state.rpl, MARIADB_RPL_FILENAME,
                         const_cast<char *>(file.c_str()), file.size()) ||
        api.rpl_options(state.rpl, MARIADB_RPL_START, static_cast<unsigned long>(pos)) ||
        api.rpl_options(state.rpl, MARIADB_RPL_SERVER_ID, config.server_id) ||
        api.rpl_options(state.rpl, MARIADB_RPL_FLAGS, 0U) ||
        api.rpl_options(state.rpl, MARIADB_RPL_VERIFY_CHECKSUM, uint32_t(1)) ||
        api.rpl_options(state.rpl, MARIADB_RPL_UNCOMPRESS, uint32_t(0)) ||
        api.rpl_open(state.rpl)) {
      Fail("replication open failed", api.rpl_errno(state.rpl));
    }
    state.file = file;
    state.position = pos;
  } catch (...) {
    Close();
    throw;
  }
}

bool Reader::Next(RawEvent &event) {
  auto &state = *impl_;
  if (!state.rpl) {
    throw std::runtime_error("CDC reader: stream is not open");
  }
  auto &api = *state.connector;
  errno = 0;
  auto *raw = api.rpl_fetch(state.rpl, nullptr);
  const int fetch_errno = errno;
  MARIADB_RPL_EVENT short_rows;
  if (!raw && api.rpl_errno(state.rpl) == CR_BINLOG_ERROR && ShortRows(*state.mysql, state.rpl->use_checksum, short_rows)) {
    state.rpl->error_no = 0;
    event = DecodeEvent(short_rows, state.file, state.position, state.rpl->use_checksum || state.rpl->artificial_checksum);
    state.file = event.file;
    state.position = event.next_position;
    return true;
  }
  if (!raw) {
    const unsigned rpl_error = api.rpl_errno(state.rpl);
    const unsigned connection_error = api.error_number(state.mysql);
    const std::string message = connection_error ? api.error_text(state.mysql) : api.rpl_error(state.rpl);
    Close();
    if (!rpl_error && !connection_error) {
      return false;
    }
    if (!rpl_error && connection_error == CR_SERVER_LOST && fetch_errno == ETIMEDOUT) {
      Fail("replication read timed out", connection_error);
    }
    const unsigned error = rpl_error ? rpl_error : connection_error;
    if (error == CR_UNKNOWN_BINLOG_EVENT) {
      Fail("the source log has an event that the plugin cannot read, for example a report of lost changes; "
           "take a new snapshot", error);
    }
    if (error == 1236) {
      Fail("the source cannot send its log from this place; if the log was deleted or started anew (RESET MASTER), take a new snapshot: " + message, error);
    }
    Fail("replication read failed", error);
  }
  std::unique_ptr<MARIADB_RPL_EVENT, decltype(api.free_event)> owned(raw, api.free_event);
  try {
    auto decoded = DecodeEvent(*raw, state.file, state.position,
                               state.rpl->use_checksum || state.rpl->artificial_checksum);
    state.file = decoded.file;
    state.position = decoded.next_position;
    event = std::move(decoded);
    return true;
  } catch (...) {
    owned.reset();
    Close();
    throw;
  }
}

void Reader::Close() { impl_->Close(); }

std::vector<std::vector<std::string>> QuerySource(const ReaderConfig &config, const std::string &query,
                                                  unsigned fields) {
  Reader::Impl state(config);
  struct Closing {
    Reader::Impl &state;
    ~Closing() { state.Close(); }
  } closing{state};
  state.Connect(30);
  auto &api = *state.connector;
  if (api.set_charset(state.mysql, "utf8mb4") || api.query(state.mysql, query.c_str())) {
    Fail("reading table definitions failed", api.error_number(state.mysql));
  }
  std::unique_ptr<MYSQL_RES, decltype(api.free_result)> result(
      api.store_result(state.mysql), api.free_result);
  if (!result || api.num_fields(result.get()) != fields) {
    Fail("reading table definitions failed", api.error_number(state.mysql));
  }
  std::vector<std::vector<std::string>> out;
  while (auto row = api.fetch_row(result.get())) {
    std::vector<std::string> cells;
    for (unsigned i = 0; i < fields; ++i) {
      cells.push_back(row[i] ? row[i] : "");
    }
    out.push_back(std::move(cells));
  }
  return out;
}

SourceSchema ReadSourceSchemaOnce(Reader::Impl &state, const std::string &file, uint64_t position,
                              const std::vector<TableKey> &transferred,
                              const std::function<bool(const TableKey &)> &selected) {
  using Cells = std::vector<std::string>;
  const auto &config = state.config;
  auto &api = *state.connector;
  auto rows = [&](const std::string &query, unsigned fields) {
    if (api.query(state.mysql, query.c_str())) {
      Fail("reading foreign keys failed", api.error_number(state.mysql));
    }
    std::unique_ptr<MYSQL_RES, decltype(api.free_result)> result(
        api.store_result(state.mysql), api.free_result);
    if (!result) {
      Fail("reading foreign keys failed", api.error_number(state.mysql));
    }
    if (api.num_fields(result.get()) != fields) {
      throw std::runtime_error("DT reader: unexpected foreign key metadata");
    }
    std::vector<Cells> out;
    while (auto row = api.fetch_row(result.get())) {
      Cells cells;
      for (unsigned i = 0; i < fields; ++i) {
        cells.push_back(row[i] ? row[i] : "");
      }
      out.push_back(std::move(cells));
    }
    return out;
  };
  SourceSchema schema;
  const auto lower = [](const std::string &name) { return FoldName(name); };
  std::map<std::pair<std::string, std::string>, bool> visible;
  auto look = [&](const std::string &where) {
    for (auto &row : rows("SELECT TABLE_SCHEMA,TABLE_NAME,"
                          "MAX(PRIVILEGES LIKE '%references%' OR PRIVILEGES LIKE '%insert%' OR PRIVILEGES LIKE '%update%') "
                          "OR MAX(COLUMN_KEY)='' FROM information_schema.COLUMNS" + where +
                          " GROUP BY TABLE_SCHEMA,TABLE_NAME", 3)) {
      visible[{lower(row[0]), lower(row[1])}] |= row[2] == "1";
    }
  };
  const std::string user_tables = " WHERE TABLE_SCHEMA NOT IN ('information_schema','performance_schema','mysql','sys')";
  look(user_tables);
  for (auto &row : rows("SELECT DISTINCT TABLE_SCHEMA,TABLE_NAME FROM information_schema.TABLE_CONSTRAINTS" + user_tables, 2)) {
    visible[{lower(row[0]), lower(row[1])}] = true;
  }
  auto hex = [](const std::string &text) {
    std::string out = "X'";
    for (unsigned char c : text) {
      out += "0123456789ABCDEF"[c >> 4];
      out += "0123456789ABCDEF"[c & 15];
    }
    return out + "'";
  };
  auto unseen = [&](const TableKey &table) {
    const auto name = std::make_pair(lower(table.database), lower(table.table));
    if (!visible.count(name)) {
      const std::string where = " WHERE TABLE_SCHEMA=" + hex(table.database) + " AND TABLE_NAME=" + hex(table.table);
      look(where);
      if (!visible.count(name)) {
        if (rows("SELECT 1 FROM information_schema.TABLES" + where, 1).empty()) {
          visible[name] = true;
        } else {
          look(where);
        }
      }
    }
    return !visible[name];
  };
  std::set<std::string> databases;
  for (const auto &table : transferred) {
    databases.insert(table.database);
    const auto found = visible.find({lower(table.database), lower(table.table)});
    if (found != visible.end() && !found->second) {
      schema.denied.push_back(table);
    }
  }
  for (auto &row : rows("SELECT TABLE_SCHEMA,TABLE_NAME,ENGINE='InnoDB' FROM information_schema.TABLES "
                        "WHERE TABLE_TYPE IN ('BASE TABLE','SYSTEM VERSIONED') AND TABLE_SCHEMA<>'mysql'", 3)) {
    TableKey table{row[0], row[1]};
    if (!selected(table)) {
      continue;
    }
    databases.insert(table.database);
    if (row[2] == "1" && unseen(table)) {
      schema.denied.push_back(table);
    }
    schema.visible.push_back(std::move(table));
  }
  auto quoted = [](const std::string &name) {
    std::string out = "`";
    for (char c : name) {
      out += c;
      if (c == '`') {
        out += c;
      }
    }
    return out + "`";
  };
  auto hidden = [&](const std::string &database, const std::string &table) {
    const std::string probe = "SHOW CREATE TABLE " + quoted(database) + "." + quoted(table);
    if (!api.query(state.mysql, probe.c_str())) {
      std::unique_ptr<MYSQL_RES, decltype(api.free_result)> result(
          api.store_result(state.mysql), api.free_result);
      return true;
    }
    const unsigned error = api.error_number(state.mysql);
    if (error != 1142 && error != 1044 && error != 1146 && error != 1049) {
      Fail("reading foreign keys failed", error);
    }
    return error == 1142 || error == 1044;
  };
  for (const auto &database : databases) {
    if (hidden(database, "dt_privilege_probe")) {
      schema.denied.push_back({database, "*"});
    }
  }
  for (const auto &table : transferred) {
    if (!visible.count({lower(table.database), lower(table.table)}) && hidden(table.database, table.table)) {
      schema.denied.push_back(table);
    }
  }
  {
    std::map<std::pair<std::string, std::string>, size_t> wanted;
    std::set<std::pair<size_t, std::string>> period_ends;
    for (const auto *tables : {&transferred, static_cast<const std::vector<TableKey> *>(&schema.visible)}) {
      for (const auto &table : *tables) {
        if (wanted.emplace(std::make_pair(lower(table.database), lower(table.table)), schema.columns.size()).second) {
          schema.columns.push_back({table, {}, {}, {}, {}, {}});
        }
      }
    }
    const auto place = [&](const std::string &database, const std::string &table) {
      const auto found = wanted.find({lower(database), lower(table)});
      if (found == wanted.end() || config.expected_lower_case_table_names > 0) {
        return found;
      }
      const auto &name = schema.columns[found->second].name;
      return name.database == database && name.table == table ? found : wanted.end();
    };
    for (auto &row : rows("SELECT TABLE_SCHEMA,TABLE_NAME,COLUMN_NAME,"
                          "IF(DATA_TYPE IN ('enum','set'),'',IFNULL(CHARACTER_SET_NAME,'')),IFNULL(GENERATION_EXPRESSION,'') "
                          "FROM information_schema.COLUMNS "
                          "WHERE TABLE_SCHEMA NOT IN ('information_schema','performance_schema','mysql','sys') "
                          "ORDER BY TABLE_SCHEMA,TABLE_NAME,ORDINAL_POSITION", 5)) {
      const auto found = place(row[0], row[1]);
      if (found != wanted.end()) {
        if (row[4] == "ROW END") {
          period_ends.emplace(found->second, row[2]);
        }
        schema.columns[found->second].columns.push_back(std::move(row[2]));
        schema.columns[found->second].charsets.push_back(std::move(row[3]));
      }
    }
    std::map<std::pair<size_t, std::string>, std::pair<bool, std::vector<std::string>>> unique;
    for (auto &row : rows("SELECT TABLE_SCHEMA,TABLE_NAME,INDEX_NAME,COLUMN_NAME,IF(NULLABLE='YES','1','') FROM information_schema.STATISTICS "
                          "WHERE NON_UNIQUE=0 AND TABLE_SCHEMA NOT IN ('information_schema','performance_schema','mysql','sys') "
                          "ORDER BY TABLE_SCHEMA,TABLE_NAME,INDEX_NAME,SEQ_IN_INDEX", 5)) {
      const auto found = place(row[0], row[1]);
      if (found != wanted.end() && !period_ends.count({found->second, row[3]})) {
        auto &index = unique[{found->second, row[2]}];
        index.first |= !row[4].empty();
        index.second.push_back(std::move(row[3]));
      }
    }
    for (auto &index : unique) {
      if (!index.second.first) {
        schema.columns[index.first.first].uniques.push_back(std::move(index.second.second));
      }
    }
    for (const auto &row : rows("SELECT TABLE_SCHEMA,TABLE_NAME FROM information_schema.TABLES" + user_tables + " AND TABLE_TYPE='SEQUENCE'", 2)) {
      schema.sequences.push_back({row[0], row[1]});
    }
    for (const auto &row : rows("SELECT TABLE_SCHEMA,TABLE_NAME FROM information_schema.PARTITIONS" + user_tables + " AND PARTITION_NAME IS NOT NULL "
                                "UNION SELECT TABLE_SCHEMA,TABLE_NAME FROM information_schema.TABLES" + user_tables + " AND TABLE_TYPE='SYSTEM VERSIONED' "
                                "UNION SELECT TABLE_SCHEMA,TABLE_NAME FROM information_schema.COLUMNS" + user_tables + " AND COLUMN_TYPE LIKE '%COMPRESSED%'",
                                2)) {
      const auto found = place(row[0], row[1]);
      if (found != wanted.end()) {
        for (auto &created : rows("SHOW CREATE TABLE " + quoted(row[0]) + "." + quoted(row[1]), 2)) {
          auto &definition = schema.columns[found->second].definition;
          definition = std::move(created[1]);
          const std::string counter = " AUTO_INCREMENT=";
          const size_t options = definition.rfind("\n)"), at = options == std::string::npos ? options : definition.find(counter, options);
          if (at != std::string::npos) {
            definition.erase(at, definition.find_first_not_of("0123456789", at + counter.size()) - at);
          }
        }
      }
    }
    for (auto &row : rows("SELECT SCHEMA_NAME,DEFAULT_COLLATION_NAME FROM information_schema.SCHEMATA WHERE "
                          "SCHEMA_NAME NOT IN ('information_schema','performance_schema','mysql','sys')", 2)) {
      schema.databases.emplace_back(std::move(row[0]), std::move(row[1]));
    }
    for (auto &row : rows("SELECT TABLE_SCHEMA,TABLE_NAME,TABLE_COLLATION FROM information_schema.TABLES" + user_tables +
                          " AND TABLE_COLLATION IS NOT NULL AND TABLE_TYPE IN ('BASE TABLE','SYSTEM VERSIONED')", 3)) {
      const auto found = place(row[0], row[1]);
      if (found != wanted.end()) {
        schema.columns[found->second].collation = std::move(row[2]);
      }
    }
  }
  const auto changed = [] {
    throw ReaderError("DT reader: the source schema changed while foreign keys were read", 0, true);
  };
  std::map<Cells, size_t> index;
  for (auto &row : rows("SELECT CONSTRAINT_SCHEMA,TABLE_NAME,CONSTRAINT_NAME,DELETE_RULE,UPDATE_RULE "
                        "FROM information_schema.REFERENTIAL_CONSTRAINTS", 5)) {
    ForeignKey key;
    key.child = {row[0], row[1]};
    key.name = row[2];
    key.on_delete = row[3];
    key.on_update = row[4];
    index.emplace(Cells{row[0], row[1], row[2]}, schema.keys.size());
    schema.keys.push_back(std::move(key));
  }
  std::string name = "'";
  for (char c : file) {
    if (c == '\\' || c == '\'') {
      name += c;
    }
    name += c;
  }
  schema.start = rows("SELECT IFNULL(BINLOG_GTID_POS(" + name + "'," + std::to_string(position) + "),'" +
                      SourceTables::kUnknown + "')", 1).at(0).at(0);
  if (schema.keys.empty()) {
    schema.position = rows("SELECT @@global.gtid_binlog_pos", 1).at(0).at(0);
    return schema;
  }
  std::map<std::pair<std::string, std::string>, std::vector<ReferencedColumn>> columns;
  for (auto &row : rows("SELECT TABLE_SCHEMA,TABLE_NAME,COLUMN_NAME,COLUMN_TYPE," + kTextComparison +
                        " FROM information_schema.COLUMNS "
                        "WHERE TABLE_SCHEMA NOT IN ('information_schema','performance_schema','mysql','sys') "
                        "ORDER BY TABLE_SCHEMA,TABLE_NAME,ORDINAL_POSITION", 5)) {
    auto &table = columns[{row[0], row[1]}];
    table.push_back({row[2], row[3], row[4], table.size() + 1});
  }
  for (auto &row : rows("SELECT CONSTRAINT_SCHEMA,TABLE_NAME,CONSTRAINT_NAME,COLUMN_NAME,"
                        "REFERENCED_TABLE_SCHEMA,REFERENCED_TABLE_NAME,REFERENCED_COLUMN_NAME "
                        "FROM information_schema.KEY_COLUMN_USAGE WHERE REFERENCED_TABLE_NAME IS NOT NULL "
                        "ORDER BY CONSTRAINT_SCHEMA,TABLE_NAME,CONSTRAINT_NAME,ORDINAL_POSITION", 7)) {
    auto found = index.find(Cells{row[0], row[1], row[2]});
    if (found == index.end()) {
      if (unseen({row[0], row[1]})) {
        continue;
      }
      changed();
    }
    auto &key = schema.keys[found->second];
    key.parent = {row[4], row[5]};
    key.columns.push_back(row[3]);
    ReferencedColumn referenced;
    referenced.name = row[6];
    const auto parent = columns.find({row[4], row[5]});
    if (parent != columns.end()) {
      key.parent_columns = parent->second.size();
      for (const auto &column : parent->second) {
        if (lower(column.name) == lower(row[6])) {
          referenced = column;
        }
      }
    }
    key.referenced.push_back(std::move(referenced));
  }
  for (const auto &key : schema.keys) {
    if (key.columns.empty() &&
        rows("SELECT 1 FROM information_schema.REFERENTIAL_CONSTRAINTS WHERE CONSTRAINT_SCHEMA=" + hex(key.child.database) +
             " AND TABLE_NAME=" + hex(key.child.table) + " AND CONSTRAINT_NAME=" + hex(key.name), 1).empty()) {
      changed();
    }
  }
  const auto id = [&](const TableKey &table) {
    return std::make_pair(lower(table.database), lower(table.table));
  };
  std::set<std::pair<std::string, std::string>> reached;
  for (const auto &table : transferred) {
    reached.insert(id(table));
  }
  for (bool more = true; more;) {
    more = false;
    for (const auto &key : schema.keys) {
      if (key.on_delete != "CASCADE" && key.on_delete != "SET NULL" &&
          key.on_update != "CASCADE" && key.on_update != "SET NULL") {
        continue;
      }
      if (!reached.count(id(key.child)) || !reached.insert(id(key.parent)).second) {
        continue;
      }
      more = true;
      if (unseen(key.parent)) {
        schema.denied.push_back(key.parent);
      }
    }
  }
  schema.position = rows("SELECT @@global.gtid_binlog_pos", 1).at(0).at(0);
  return schema;
}

static std::string Fingerprint(const SourceSchema &schema) {
  std::string out;
  const auto put = [&](const std::string &value) { out += std::to_string(value.size()) + ":" + value; };
  for (const auto &key : schema.keys) {
    for (const auto *text : {&key.child.database, &key.child.table, &key.parent.database, &key.parent.table, &key.name,
                             &key.on_delete, &key.on_update}) {
      put(*text);
    }
    for (const auto &column : key.columns) {
      put(column);
    }
    for (const auto &column : key.referenced) {
      put(column.name + " " + column.type + " " + column.comparison + " " + std::to_string(column.ordinal));
    }
    put(std::to_string(key.parent_columns));
  }
  for (const auto *tables : {&schema.denied, &schema.visible, &schema.sequences}) {
    put(std::to_string(tables->size()));
    for (const auto &table : *tables) {
      put(table.database);
      put(table.table);
    }
  }
  for (const auto &table : schema.columns) {
    put(table.name.database);
    put(table.name.table);
    put(table.collation);
    put(table.definition);
    std::vector<const std::vector<std::string> *> lists{&table.columns, &table.charsets};
    for (const auto &index : table.uniques) {
      lists.push_back(&index);
    }
    for (const auto *names : lists) {
      put(std::to_string(names->size()));
      for (const auto &name : *names) {
        put(name);
      }
    }
  }
  for (const auto &database : schema.databases) {
    put(database.first);
    put(database.second);
  }
  return out;
}

SourceSchema ReadSourceSchema(const ReaderConfig &config, const std::string &file, uint64_t position,
                              const std::vector<TableKey> &transferred,
                              const std::function<bool(const TableKey &)> &selected,
                              const std::function<bool()> &active) {
  Reader::Impl state(config);
  struct Closing {
    Reader::Impl &state;
    ~Closing() { state.Close(); }
  } closing{state};
  state.Connect(120);
  auto &api = *state.connector;
  struct Watcher {
    std::mutex mutex;
    std::condition_variable wake;
    bool done = false;
    std::thread thread;
    ~Watcher() {
      {
        std::lock_guard<std::mutex> guard(mutex);
        done = true;
      }
      wake.notify_all();
      if (thread.joinable()) {
        thread.join();
      }
    }
  } watcher;
  const auto socket = api.get_socket(state.mysql);
  watcher.thread = std::thread([&watcher, &active, socket] {
    std::unique_lock<std::mutex> guard(watcher.mutex);
    while (!watcher.done && active()) {
      watcher.wake.wait_for(guard, std::chrono::milliseconds(50));
    }
    if (!watcher.done) {
      shutdown(socket, SHUT_RDWR);
    }
  });
  if (api.set_charset(state.mysql, "utf8mb4")) {
    Fail("reading foreign keys failed", api.error_number(state.mysql));
  }
  if (api.query(state.mysql, "SET SESSION sql_mode=''")) {
    Fail("reading foreign keys failed", api.error_number(state.mysql));
  }
  auto schema = ReadSourceSchemaOnce(state, file, position, transferred, selected);
  const auto again = ReadSourceSchemaOnce(state, file, position, transferred, selected);
  if (Fingerprint(schema) != Fingerprint(again)) {
    throw ReaderError("DT reader: the source schema changed while it was read", 0, true);
  }
  return schema;
}

}
}
