#pragma once

#include <bitset>
#include <functional>
#include <string>
#include <string_view>

namespace myduck::cdc
{

void ReleaseStatementMemory(void *local_connection);
bool InitServerThread();
void EndServerThread();
std::string FoldServerName(const std::string &name);
std::function<std::string(std::string_view)> Utf8Converter(const std::string &charset, std::bitset<128> &plain);
std::string CharsetName(unsigned collation);

}
