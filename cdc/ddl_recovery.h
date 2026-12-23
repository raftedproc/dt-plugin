#pragma once

#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

#include <cerrno>
#include <cstdint>
#include <cstring>
#include <initializer_list>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

namespace myduck::cdc
{

enum class DdlRecoveryAction { Execute, Confirm, Finish, Compare };

constexpr const char *kDdlMarkerName = "ddl-done";

[[noreturn]] inline void AmbiguousDdl()
{
  throw std::runtime_error("CDC applier: ambiguous DDL recovery; manual catalog reconciliation required");
}

inline DdlRecoveryAction RecoveryAction(const std::string &operation, bool done,
    const std::string &before, const std::string &before_new,
    const std::string &after, const std::string &after_new,
    const std::string &current, const std::string &current_new, bool ran = false)
{
  if (done && current == after && current_new == after_new)
    return DdlRecoveryAction::Confirm;
  if (!done)
  {
    if (operation == "DROP" && current.empty() && current_new.empty())
      return DdlRecoveryAction::Confirm;
    if (operation == "RENAME" && current.empty() && !before.empty() &&
        before_new.empty() && current_new == before)
      return DdlRecoveryAction::Confirm;
    if (current == before && current_new == before_new)
      return DdlRecoveryAction::Execute;
    if (ran)
      return DdlRecoveryAction::Finish;
    if ((operation == "CREATE" && before.empty()) || 
        (operation == "ALTER" && !before.empty() && current.empty() != current_new.empty()))
      return DdlRecoveryAction::Compare;
  }
  AmbiguousDdl();
}

inline std::vector<std::string> SwappedTables(std::vector<std::string> tables,
    const std::vector<std::pair<size_t, size_t>> &moves)
{
  for (const auto &move : moves)
  {
    if (tables.at(move.first).empty())
      throw std::runtime_error("CDC applier: DDL target table is missing");
    if (!tables.at(move.second).empty())
      throw std::runtime_error("CDC applier: DDL destination already exists");
    tables[move.second] = std::move(tables[move.first]);
    tables[move.first].clear();
  }
  return tables;
}

inline std::string JoinTables(const std::vector<std::string> &tables)
{
  std::string out;
  for (const auto &table : tables) out += std::to_string(table.size()) + ":" + table;
  return out;
}

inline DdlRecoveryAction SwapRecoveryAction(bool pending, bool finished,
    const std::string &before, const std::string &after, const std::string &current)
{
  if (pending && !finished && current == before) return DdlRecoveryAction::Execute;
  if (finished && !pending && current == after) return DdlRecoveryAction::Finish;
  AmbiguousDdl();
}

inline std::vector<std::string> SplitCells(const std::string &text)
{
  std::vector<std::string> cells;
  for (size_t offset = 0; offset < text.size();)
  {
    const size_t colon = text.find(':', offset);
    const std::string length = text.substr(offset, colon == std::string::npos ? 0 : colon - offset);
    if (length.empty() || length.size() > 9 || length.find_first_not_of("0123456789") != std::string::npos ||
        std::stoul(length) > text.size() - colon - 1)
      throw std::runtime_error("CDC applier: damaged table description in the DDL journal");
    cells.push_back(text.substr(colon + 1, std::stoul(length)));
    offset = colon + 1 + cells.back().size();
  }
  return cells;
}

inline std::string LastCell(const std::string &text)
{
  const auto cells = SplitCells(text);
  return cells.empty() ? std::string() : cells.back();
}

inline std::string NeutralSequences(const std::string &text)
{
  auto cells = SplitCells(text);
  for (auto &cell : cells)
    if (cell.rfind("Vnextval(", 0) == 0) cell = "Vnextval";
  return JoinTables(cells);
}

inline bool SameColumns(const std::vector<std::string> &a, const std::vector<std::string> &b)
{
  constexpr size_t fields = 4, column_default = 3;
  if (a.size() != b.size() || a.size() % fields != 1 || a.back() != b.back()) return false;
  for (size_t i = 0; i + 1 < a.size(); ++i)
    if (i % fields != column_default && a[i] != b[i]) return false;
  return true;
}

inline bool AlterApplied(const std::string &before, const std::string &copy, const std::string &altered_copy,
                         const std::string &current)
{
  constexpr size_t fields = 4, column_default = 3;
  const auto old = SplitCells(NeutralSequences(before)), wanted = SplitCells(NeutralSequences(altered_copy)),
             found = SplitCells(NeutralSequences(current));
  if (!SameColumns(old, SplitCells(copy)) || !SameColumns(wanted, found)) return false;
  for (size_t i = 0; i + 1 < found.size(); i += fields)
  {
    bool same = found[i + column_default] == wanted[i + column_default];
    for (size_t j = 0; j + 1 < old.size(); j += fields)
      same |= old[j] == found[i] && old[j + column_default] == found[i + column_default];
    if (!same) return false;
  }
  return true;
}

inline std::string DdlMarkerText(const std::string &identity, const std::string &stream,
    uint64_t sequence, const std::string &file, uint64_t position, const std::string &ddl,
    const std::string &before, const std::string &before_new)
{
  std::string out = "DDLDONE1";
  for (const std::string &cell : {identity, stream, std::to_string(sequence), file,
                                  std::to_string(position), ddl, before, before_new})
    out += std::to_string(cell.size()) + ":" + cell;
  return out;
}

struct DdlMarkerDirectory
{
  int fd = -1;
  std::string path;
};

inline std::string DdlMarkerPath(const std::string &directory)
{
  return directory + "/" + kDdlMarkerName;
}

inline bool SafeMarkerDirectory(int fd)
{
  struct stat st{};
  if (fstat(fd, &st) != 0) return false;
  if (S_ISDIR(st.st_mode) && st.st_uid == geteuid() && !(st.st_mode & 0022)) return true;
  errno = EPERM;
  return false;
}

inline bool SafeMarkerFile(int fd)
{
  struct stat st{};
  return fstat(fd, &st) == 0 && S_ISREG(st.st_mode) && st.st_uid == geteuid() &&
         (st.st_mode & 07777) == 0600 && st.st_nlink == 1;
}

inline bool WriteDdlMarker(const DdlMarkerDirectory &directory, const std::string &text)
{
  if (!SafeMarkerDirectory(directory.fd)) return false;
  int fd = openat(directory.fd, kDdlMarkerName, O_WRONLY | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0600);
  if (fd < 0) return false;
  size_t written = 0;
  bool ok = SafeMarkerFile(fd) && ftruncate(fd, 0) == 0;
  while (ok && written < text.size())
  {
    ssize_t n = write(fd, text.data() + written, text.size() - written);
    if (n < 0 && errno == EINTR) continue;
    if (n <= 0) break;
    written += static_cast<size_t>(n);
  }
  ok = ok && written == text.size() && fsync(fd) == 0;
  ok = close(fd) == 0 && ok;
  return ok && fsync(directory.fd) == 0;
}

inline bool DdlMarkerMatches(const DdlMarkerDirectory &directory, const std::string &text)
{
  if (!SafeMarkerDirectory(directory.fd)) return false;
  int fd = openat(directory.fd, kDdlMarkerName, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
  if (fd < 0) return false;
  std::string found(text.size() + 1, '\0');
  size_t got = 0;
  const bool safe = SafeMarkerFile(fd);
  while (safe && got < found.size())
  {
    ssize_t n = read(fd, &found[got], found.size() - got);
    if (n < 0 && errno == EINTR) continue;
    if (n <= 0) break;
    got += static_cast<size_t>(n);
  }
  close(fd);
  return safe && got == text.size() && found.compare(0, got, text) == 0;
}

inline std::string ClearDdlMarker(const DdlMarkerDirectory &directory)
{
  if (!SafeMarkerDirectory(directory.fd))
    return "cannot use " + directory.path + ": " + std::strerror(errno);
  if (unlinkat(directory.fd, kDdlMarkerName, 0) != 0)
  {
    if (errno == ENOENT) return {};
    return "cannot remove " + DdlMarkerPath(directory.path) + ": " + std::strerror(errno);
  }
  if (fsync(directory.fd) != 0)
    return "cannot sync " + directory.path + ": " + std::strerror(errno);
  return {};
}

inline std::string SchemaDefinition(const std::string &sql, const std::string &table)
{
  std::string quoted= "`";
  for (char c : table) { quoted+= c; if (c == '`') quoted+= c; }
  quoted+= '`';
  const std::string prefix= "CREATE TABLE " + quoted;
  if (sql.compare(0, prefix.size(), prefix) != 0)
    throw std::runtime_error("CDC applier: unexpected SHOW CREATE format");
  std::string out;
  unsigned depth= 0;
  char quote= 0;
  for (size_t i= prefix.size(); i < sql.size(); ++i)
  {
    char c= sql[i];
    if (c == '\\' && !quote)
      throw std::runtime_error("CDC applier: ambiguous schema quoting");
    if (quote)
    {
      out+= c;
      if (c == quote)
      {
        if (i + 1 < sql.size() && sql[i + 1] == quote) out+= sql[++i];
        else quote= 0;
      }
      continue;
    }
    if (c == '\'' || c == '`' || c == '"') quote= c;
    if (c == '(') ++depth;
    if (c == ')' && depth) --depth;
    if (!quote && !depth && sql.compare(i, 16, " AUTO_INCREMENT=") == 0)
    {
      i+= 16;
      size_t first= i;
      while (i < sql.size() && sql[i] >= '0' && sql[i] <= '9') ++i;
      if (i == first) throw std::runtime_error("CDC applier: invalid AUTO_INCREMENT metadata");
      --i;
      continue;
    }
    out+= c;
  }
  if (quote || depth)
    throw std::runtime_error("CDC applier: malformed schema definition");
  return out;
}

}
