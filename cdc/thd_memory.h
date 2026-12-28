#pragma once

#include <string>

namespace myduck::cdc
{

void ReleaseStatementMemory(void *local_connection);
bool InitServerThread();
void EndServerThread();
std::string FoldServerName(const std::string &name);

}
