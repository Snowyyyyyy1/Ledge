#pragma once

#include "CommitProtocol.h"

namespace ledge::taskbarhook::loader {

constexpr int kHookType = WH_GETMESSAGE;

bool IsInstallMessage(const MSG& message) noexcept;

} // namespace ledge::taskbarhook::loader
