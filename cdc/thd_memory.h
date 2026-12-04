#pragma once

namespace myduck::cdc
{

void ReleaseStatementMemory(void *local_connection);
bool InitServerThread();
void EndServerThread();

}
