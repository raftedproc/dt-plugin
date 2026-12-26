#pragma once

#include <functional>
#include <string>
#include <string_view>

namespace myduck::cdc
{

std::function<std::string(std::string_view)> Utf8Converter(const std::string &charset);
std::string Uncompressed(std::string_view value);
std::string FoldServerName(const std::string &name);
void ReleaseStatementMemory(void *local_connection);
bool InitServerThread();
void EndServerThread();

}
