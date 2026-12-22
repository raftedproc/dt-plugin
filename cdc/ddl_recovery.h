#pragma once

#include <fcntl.h>
#include <unistd.h>

#include <cerrno>
#include <cstdint>
#include <cstring>
#include <initializer_list>
#include <stdexcept>
#include <string>

namespace myduck::cdc
{

enum class DdlRecoveryAction { Execute, Confirm, Finish };

constexpr const char *kDdlMarkerName = "ddl-done";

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
  }
  throw std::runtime_error("CDC applier: ambiguous DDL recovery; manual catalog reconciliation required");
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

inline std::string DdlMarkerPath(const std::string &directory)
{
  return directory + "/" + kDdlMarkerName;
}

inline bool SyncDirectory(const std::string &directory)
{
  int fd = open(directory.c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC);
  if (fd < 0) return false;
  bool ok = fsync(fd) == 0;
  return close(fd) == 0 && ok;
}

inline bool WriteDdlMarker(const std::string &directory, const std::string &text)
{
  int fd = open(DdlMarkerPath(directory).c_str(),
                O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC | O_NOFOLLOW, 0600);
  if (fd < 0) return false;
  size_t written = 0;
  while (written < text.size())
  {
    ssize_t n = write(fd, text.data() + written, text.size() - written);
    if (n < 0 && errno == EINTR) continue;
    if (n <= 0) break;
    written += static_cast<size_t>(n);
  }
  bool ok = written == text.size() && fsync(fd) == 0;
  ok = close(fd) == 0 && ok;
  return ok && SyncDirectory(directory);
}

inline bool DdlMarkerMatches(const std::string &directory, const std::string &text)
{
  int fd = open(DdlMarkerPath(directory).c_str(), O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
  if (fd < 0) return false;
  std::string found(text.size() + 1, '\0');
  size_t got = 0;
  while (got < found.size())
  {
    ssize_t n = read(fd, &found[got], found.size() - got);
    if (n < 0 && errno == EINTR) continue;
    if (n <= 0) break;
    got += static_cast<size_t>(n);
  }
  close(fd);
  return got == text.size() && found.compare(0, got, text) == 0;
}

inline std::string ClearDdlMarker(const std::string &directory)
{
  if (unlink(DdlMarkerPath(directory).c_str()) != 0)
  {
    if (errno == ENOENT) return {};
    return "cannot remove " + DdlMarkerPath(directory) + ": " + std::strerror(errno);
  }
  if (!SyncDirectory(directory))
    return "cannot sync " + directory + ": " + std::strerror(errno);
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
    if (c == '\\')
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
