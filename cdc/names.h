#pragma once

#include <string>

namespace myduck::cdc
{

using FoldLetters = std::string (*)(const std::string &);

inline FoldLetters &FoldOtherLetters()
{
  static FoldLetters fold = nullptr;
  return fold;
}

inline std::string FoldName(std::string name)
{
  bool ascii = true;
  for (char &c : name)
  {
    if (c >= 'A' && c <= 'Z') c += 'a' - 'A';
    ascii &= static_cast<unsigned char>(c) < 128;
  }
  return ascii || !FoldOtherLetters() ? name : FoldOtherLetters()(name);
}

inline bool SameFolded(const std::string &a, const std::string &b) { return a == b || FoldName(a) == FoldName(b); }

inline size_t NameLength(const std::string &name, bool long_letters = false)
{
  size_t count = 0;
  for (size_t i = 0; i < name.size(); ++count)
  {
    const unsigned char c = name[i];
    const size_t length = c < 0x80 ? 1 : c >= 0xc2 && c < 0xe0 ? 2 : c >= 0xe0 && c < 0xf0 ? 3 : long_letters && c >= 0xf0 && c < 0xf5 ? 4 : 0;
    if (!length || length > name.size() - i) return 0;
    for (size_t k = 1; k < length; ++k) if ((static_cast<unsigned char>(name[i + k]) & 0xc0) != 0x80) return 0;
    const unsigned char next = length > 1 ? name[i + 1] : 0;
    if ((c == 0xe0 && next < 0xa0) || (c == 0xed && next >= 0xa0)) return 0;
    i += length;
  }
  return count;
}

}
